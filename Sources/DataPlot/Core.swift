import Foundation

/// What the person has chosen. Known right away, so asking for it never waits.
struct Choice: Sendable {
  var consent: Bool?
  var hasOptedOut = false
  /// Whether the policy asks for consent. Nil until the policy is known.
  var mustAsk: Bool?
}

/// Everything that happens, in the order it was asked for and off the main thread.
///
/// It asks for the policy first. Until it is known, and until the person has agreed if they have
/// to, calls only wait in memory: nothing is read from the device, stored or sent.
actor Core {
  enum Call: Sendable {
    case track(Draft)
    case identify(String, Draft)
    case group(String, Draft)
    case reset
  }

  let outside: Surroundings
  private let store: any Store
  private let choice: Locked<Choice>
  // What `choice` was when the call being handled was made: it may have changed since.
  private var consent: Bool?
  private var hasOptedOut: Bool
  private(set) var options: DataPlot.Options

  // Starting and collecting.
  private var waiting: [Call] = []
  /// Nil until known.
  private var rules: Rules?
  private var asking: Task<Void, Never>?
  private var askTimer: Task<Void, Never>?
  private var askFailures = 0
  private var facts: [String: JSON]?
  private var readingFacts: Task<Void, Never>?
  private var saidConsentNeeded = false
  /// Set while collecting.
  private var identity: Identity?
  private(set) var isClosed = false

  // Sending, in Core+Sending.swift.
  var outbox = Outbox()
  /// Sends run one after another, so a batch is never sent twice at once.
  var sending: Task<Void, Never>?
  var flushTimer: Task<Void, Never>?
  var retryTimer: Task<Void, Never>?
  /// Failed attempts in a row.
  var failures = 0
  /// Set by a `401`: the key is wrong, so nothing is sent until there is another.
  var isRefused = false
  var pausedUntil = Date.distantPast

  init(
    options: DataPlot.Options, store: any Store, choice: Locked<Choice>, outside: Surroundings
  ) {
    self.options = options
    self.store = store
    self.choice = choice
    (consent, hasOptedOut) = choice.withLock { ($0.consent, $0.hasOptedOut) }
    self.outside = outside
  }

  // MARK: What the client asks for

  func start() {
    if options.url == nil || options.apiKey.isEmpty {
      warn("initialize needs an apiKey and a host: nothing will be sent")
    }
    if !options.remotePolicy { settle(Rules().narrowed(by: options.policy)) }
    Task { await ask() }
  }

  func submit(_ call: Call) {
    guard !hasRefused else { return }
    guard !isClosed else { return log("dropped a call: the client was shut down") }
    let call = call.withContext(options.values)
    if let rules, identity != nil { return perform(call, rules) }
    waiting.append(call)
    if waiting.count > options.maxQueueSize { waiting.removeFirst() }
  }

  func setConsent(_ isGranted: Bool) {
    consent = isGranted
    if !isGranted { forget() }
    store.set(.consent, to: isGranted)
    advance()
  }

  func setOptedOut(_ isOut: Bool) {
    hasOptedOut = isOut
    if isOut {
      forget()
      store.set(.optOut, to: true)
    } else {
      store.remove(.optOut)
      advance()
    }
  }

  func configure(_ next: DataPlot.Options) {
    if next.apiKey != options.apiKey { isRefused = false }
    options = next
    if rules == nil { Task { await ask() } }
  }

  /// The language, the time zone or the window may have changed while the app was away.
  func refreshFacts() async {
    guard facts != nil else { return }
    facts = await outside.facts()
  }

  /// Sends every waiting event now.
  func flush() async {
    await ask()
    await readingFacts?.value
    await send()
  }

  func shutdown() async {
    isClosed = true
    await flush()
    cancelTimers()
    askTimer?.cancel()
  }

  // MARK: Starting

  private var hasRefused: Bool { hasOptedOut || consent == false }

  /// Asks for the project's policy, and again later if there is no answer.
  private func ask() async {
    guard rules == nil, !isRefused, isReady else { return }
    let task = asking ?? Task { await askOnce() }
    asking = task
    await task.value
    asking = nil
  }

  private func askOnce() async {
    do {
      let (data, response) = try await request("/v1/config")
      switch response.statusCode {
      case 200..<300:
        let config = try JSONDecoder().decode(RemoteConfig.self, from: data)
        settle((config.policy.map(Rules.init) ?? Rules()).narrowed(by: options.policy))
      case 401: refuse()
      // An ingestion service from before policies has no such page. Then the default applies.
      case 404: settle(Rules().narrowed(by: options.policy))
      default: throw URLError(.badServerResponse)
      }
    } catch {
      askFailures += 1
      let delay = backoff(askFailures)
      log("could not get the data policy, will retry in \(delay) s: \(error.localizedDescription)")
      guard !isClosed else { return }
      askTimer?.cancel()
      askTimer = after(delay) { await $0.ask() }
    }
  }

  private func settle(_ rules: Rules) {
    self.rules = rules
    choice.withLock { $0.mustAsk = rules.consent }
    log("data policy: \(rules)")
    advance()
  }

  /// Starts collecting, if everything that has to be settled first is.
  private func advance() {
    guard let rules, identity == nil else { return }
    guard !hasRefused else {
      waiting = []
      return
    }
    if rules.consent, consent != true { return sayConsentNeeded() }
    guard facts != nil else {
      guard readingFacts == nil else { return }
      readingFacts = Task {
        facts = await outside.facts()
        readingFacts = nil
        advance()
      }
      return
    }
    setIdentity(store.value(.identity) ?? Identity())
    outbox.open(store, atMost: options.maxQueueSize)
    if !outbox.events.isEmpty { scheduleFlush() }
    let calls = waiting
    waiting = []
    for call in calls { perform(call, rules) }
  }

  private func sayConsentNeeded() {
    guard !saidConsentNeeded else { return }
    saidConsentNeeded = true
    if let ask = options.onConsentNeeded {
      Task { await ask() }
    } else {
      warn(
        "nothing is collected until this person agrees: call grantConsent() or denyConsent()")
    }
  }

  // MARK: Collecting

  private func perform(_ call: Call, _ rules: Rules) {
    guard var identity else { return }
    switch call {
    case .track(let draft): collect(draft, rules)
    case .identify(let userID, let draft):
      // An anonymous ID belongs to one person: a different user on this device starts over.
      if let known = identity.userID, known != userID { identity = Identity() }
      identity.userID = userID
      setIdentity(identity)
      collect(draft, rules)
    case .group(let groupID, let draft):
      identity.groupID = groupID
      setIdentity(identity)
      collect(draft, rules)
    case .reset:
      setIdentity(Identity())
      store.remove(.session)
    }
  }

  private func collect(_ draft: Draft, _ rules: Rules) {
    guard let identity else { return }
    var known = (facts ?? [:]).merging(draft.shared) { $1 }
    known.merge(session(known, at: draft.date, rules)) { $1 }
    var context = rules.filter(context: known)
    context["library"] = .string(outside.library)
    context["library_version"] = .string(outside.version)
    context["platform"] = .string(outside.platform)
    context["group_id"] = identity.groupID.map(JSON.string)
    context.merge(draft.context) { $1 }
    do {
      let event = try QueuedEvent(
        name: draft.name, identity: identity, date: draft.date,
        properties: draft.properties.map(rules.filter(properties:)), context: context)
      guard event.json.count + Limits.overheadBytes <= Limits.eventBytes else {
        return log("dropped \(draft.name): it is larger than \(Limits.eventBytes) bytes")
      }
      add(event)
    } catch {
      log("dropped \(draft.name): \(error)")
    }
  }

  /// The visit an event belongs to, and the campaign that started it.
  private func session(_ known: [String: JSON], at date: Date, _ rules: Rules) -> [String: JSON] {
    guard rules.session else { return [:] }
    var session: Session = store.value(.session) ?? Session(last: .distantPast)
    if date.timeIntervalSince(session.last) > Session.length { session = Session(last: date) }
    session.last = max(date, session.last)
    let campaign = known.filter { $0.key.hasPrefix("utm_") }
    if !campaign.isEmpty, rules.campaign { session.campaign = campaign }
    store.set(.session, to: session)
    return session.campaign.merging(["session_id": .string(session.id)]) { $1 }
  }

  private func setIdentity(_ next: Identity) {
    identity = next
    store.set(.identity, to: next)
  }

  /// Leaves nothing on the device but the choice itself.
  private func forget() {
    waiting = []
    identity = nil
    outbox.clear()
    // Also when nothing was opened in this run.
    store.remove(.queue)
    store.remove(.identity)
    store.remove(.session)
    cancelTimers()
  }

  // MARK: Saying what happens

  func log(_ message: @autoclosure () -> String) {
    if options.debug { outside.log(false, message()) }
  }

  func warn(_ message: String) { outside.log(true, message) }
}

extension Core.Call {
  /// With what is sent with every event, as it was when this was called.
  fileprivate func withContext(_ shared: [String: JSON]) -> Core.Call {
    func with(_ draft: Draft) -> Draft {
      var draft = draft
      draft.shared = shared
      return draft
    }
    return switch self {
    case .track(let draft): .track(with(draft))
    case .identify(let id, let draft): .identify(id, with(draft))
    case .group(let id, let draft): .group(id, with(draft))
    case .reset: .reset
    }
  }
}
