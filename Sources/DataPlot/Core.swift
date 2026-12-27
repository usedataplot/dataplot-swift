import Foundation

/// What the SDK needs from the outside, so tests can stand in for all of it.
struct Surroundings: Sendable {
  var library = DataPlot.library
  var version = DataPlot.version
  var platform = Device.platform
  /// What can be known right now, whether or not the policy allows it.
  var facts: @MainActor @Sendable () -> [String: JSON] = { Device.facts() }
  var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
  var now: @Sendable () -> Date = { Date() }
  var sleep: @Sendable (TimeInterval) async throws -> Void = {
    try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
  }
  /// From 0 to 1, for the jitter.
  var random: @Sendable () -> Double = { .random(in: 0...1) }
  var log: @Sendable (_ isWarning: Bool, _ message: String) -> Void
}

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

  private let outside: Surroundings
  private let store: any Store
  private let choice: Locked<Choice>
  // What `choice` was when the call being handled was made: it may have changed since.
  private var consent: Bool?
  private var hasOptedOut: Bool
  private var options: DataPlot.Options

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
  private var isClosed = false

  private var outbox = Outbox()
  /// Sends run one after another, so a batch is never sent twice at once.
  private var sending: Task<Void, Never>?
  private var flushTimer: Task<Void, Never>?
  private var retryTimer: Task<Void, Never>?
  /// Failed attempts in a row, for the backoff.
  private var failures = 0
  /// Set by a `401`: the key is wrong, so nothing is sent until there is another.
  private var isRefused = false
  private var pausedUntil = Date.distantPast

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

  // MARK: Sending

  private func add(_ event: QueuedEvent) {
    let dropped = outbox.add(event, atMost: options.maxQueueSize)
    if dropped > 0 { log("dropped the \(dropped) oldest unsent events: the queue is full") }
    log("queued \(event.name)")
    if outbox.events.count >= options.flushAt, retryTimer == nil {
      Task { await send() }
    } else {
      scheduleFlush()
    }
  }

  private var isReady: Bool { !options.apiKey.isEmpty && options.url != nil }

  private func send() async {
    let previous = sending
    let task = Task {
      await previous?.value
      await drain()
    }
    sending = task
    await task.value
  }

  private func drain() async {
    cancelTimers()
    while !outbox.events.isEmpty, !isRefused, isReady {
      let pause = pausedUntil.timeIntervalSince(outside.now())
      // Flushing early does not end a pause: wake up when it does.
      if pause > 0 { return scheduleRetry(pause) }
      switch await deliver(outbox.nextBatch()) {
      case .done: failures = 0
      case .retry(let delay):
        failures += 1
        return scheduleRetry(delay ?? backoff(failures))
      case .pause(let delay): pausedUntil = outside.now().addingTimeInterval(delay)
      case .stop: return
      }
    }
  }

  private enum Outcome {
    case done, stop
    case retry(after: TimeInterval?)
    case pause(TimeInterval)
  }

  /// Sends one batch and removes from the queue whatever must not be sent again.
  private func deliver(_ batch: ArraySlice<QueuedEvent>) async -> Outcome {
    let data: Data
    let response: HTTPURLResponse
    do {
      (data, response) = try await request(
        "/v1/events", body: QueuedEvent.body(batch, sentAt: outside.now()))
    } catch {
      log("could not reach \(options.host), will retry: \(error.localizedDescription)")
      return .retry(after: nil)
    }
    let status = response.statusCode
    switch status {
    case 200..<300:
      outbox.remove(batch)
      log("sent \(batch.count) events\(rejections(data))")
      return .done
    case 401:
      refuse()
      return .stop
    case 402:
      outbox.remove(batch)
      log("dropped \(batch.count) events: the allowance is used up (402), pausing")
      return .pause(retryAfter(response) ?? Delays.pause)
    case 413 where batch.count > 1:
      log("batch too large (413): splitting \(batch.count) events in two")
      let half = (batch.count + 1) / 2
      for part in [batch.prefix(half), batch.dropFirst(half)] {
        let outcome = await deliver(part)
        guard case .done = outcome else { return outcome }
      }
      return .done
    case 408, 429, 500...:
      log("the server answered \(status), will retry")
      return .retry(after: status == 429 ? retryAfter(response) : nil)
    default:
      // Sending the same request again cannot help.
      outbox.remove(batch)
      log("dropped \(batch.count) events: the server answered \(status)")
      return .done
    }
  }

  private func request(_ path: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
    guard let url = options.url else { throw URLError(.badURL) }
    var request = URLRequest(
      url: url.appendingPathComponent(path), timeoutInterval: options.timeout)
    request.setValue("Bearer \(options.apiKey)", forHTTPHeaderField: "Authorization")
    if let body {
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return try await outside.send(request)
  }

  private func refuse() {
    isRefused = true
    warn("the API key was refused (401): stopped sending")
  }

  private func rejections(_ data: Data) -> String {
    struct Answer: Decodable {
      struct Rejection: Decodable { let code, message: String }
      let rejected: [Rejection]
    }
    guard options.debug, let answer = try? JSONDecoder().decode(Answer.self, from: data),
      !answer.rejected.isEmpty
    else { return "" }
    return ", rejected: "
      + answer.rejected.map { "\($0.code), \($0.message)" }.joined(separator: "; ")
  }

  // MARK: Waiting

  private enum Delays {
    static let backoff: TimeInterval = 1
    static let longestBackoff: TimeInterval = 60
    /// The longest `Retry-After` we honour, so a bad header cannot stop sending for good.
    static let longestRetryAfter: TimeInterval = 10 * 60
    /// After a `402`.
    static let pause: TimeInterval = 5 * 60
  }

  /// Exponential, with jitter so many devices do not retry at the same moment.
  private func backoff(_ failures: Int) -> TimeInterval {
    let ceiling = min(Delays.longestBackoff, Delays.backoff * pow(2, Double(failures - 1)))
    return ceiling / 2 + outside.random() * ceiling / 2
  }

  /// Seconds or an HTTP date, in seconds from now.
  private func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
    guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard
      let delay = TimeInterval(header)
        ?? formatter.date(from: header)?.timeIntervalSince(outside.now()), delay.isFinite
    else { return nil }
    return min(max(delay, 0), Delays.longestRetryAfter)
  }

  private func after(
    _ delay: TimeInterval, _ action: @escaping @Sendable (isolated Core) async -> Void
  ) -> Task<Void, Never> {
    let sleep = outside.sleep
    // Weak: a client nobody holds any more must not live on for its timer.
    return Task { [weak self] in
      guard (try? await sleep(delay)) != nil, !Task.isCancelled, let self else { return }
      await action(self)
    }
  }

  private func scheduleFlush() {
    guard flushTimer == nil, retryTimer == nil, !isClosed else { return }
    flushTimer = after(options.flushInterval) {
      $0.flushTimer = nil
      await $0.send()
    }
  }

  private func scheduleRetry(_ delay: TimeInterval) {
    cancelTimers()
    guard !isClosed else { return }
    log("next attempt in \(delay) s")
    retryTimer = after(delay) {
      $0.retryTimer = nil
      await $0.send()
    }
  }

  private func cancelTimers() {
    flushTimer?.cancel()
    retryTimer?.cancel()
    flushTimer = nil
    retryTimer = nil
  }

  private func log(_ message: @autoclosure () -> String) {
    if options.debug { outside.log(false, message()) }
  }
  private func warn(_ message: String) { outside.log(true, message) }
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
