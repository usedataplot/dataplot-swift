import Foundation
import os

extension DataPlot {
  /// Options for ``DataPlot/initialize(apiKey:host:configure:)``.
  public struct Options: Sendable {
    /// A project's write key, `dp_…`. It is public: it can only send events.
    public var apiKey: String
    /// The address events are sent to. The setup page in DataPlot shows yours.
    public var host: String
    /// What may be collected. It can only make the policy chosen in DataPlot stricter.
    public var policy = Policy()
    /// Whether to ask DataPlot for the project's policy when starting. When off, only `policy`
    /// decides what is collected here. DataPlot still removes what the project does not allow.
    public var remotePolicy = true
    /// Called once if this person has to be asked first. Show your question here.
    public var onConsentNeeded: (@MainActor @Sendable () -> Void)?
    /// Where the anonymous ID, the person's choice and unsent events are kept.
    public var storage = Storage.device()
    /// Send as soon as this many events are waiting. At most 500.
    public var flushAt = 20 { didSet { flushAt = min(max(flushAt, 1), Limits.batchEvents) } }
    /// Send waiting events after this many seconds.
    public var flushInterval: TimeInterval = 5 {
      didSet { flushInterval = seconds(flushInterval, instead: oldValue) }
    }
    /// Most events kept while they cannot be sent; the oldest go first.
    public var maxQueueSize = 1000 { didSet { maxQueueSize = min(max(maxQueueSize, 1), 100_000) } }
    /// Give up on a request after this many seconds and retry it.
    public var timeout: TimeInterval = 10 {
      didSet { timeout = seconds(timeout, instead: oldValue) }
    }
    /// Log what the SDK does.
    public var debug = false
    /// Sent with every event, such as `["store": "copenhagen"]`.
    public var context: [String: Any] {
      get { values.mapValues { $0 as Any } }
      set { values = JSON.object(newValue) }
    }

    var values: [String: JSON] = [:]
    var url: URL? {
      guard let url = URL(string: host.trimmingCharacters(in: .whitespaces)), url.host != nil else {
        return nil
      }
      return url
    }

    init(apiKey: String, host: String) {
      self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      self.host = host
    }
  }

  public enum Storage: Sendable {
    /// On the device. Give clients of different projects in one app a name each.
    case device(name: String = "default")
    /// Nowhere: everybody is new each time the app starts.
    case memory
  }

  /// Whether the person has to be asked, and what they answered.
  public enum Consent: String, Sendable {
    case granted
    case denied
    /// Nothing is stored or sent until ``DataPlot/grantConsent()``.
    case needed
    /// The policy does not ask for it.
    case notNeeded = "not_needed"
    /// The policy is still on its way.
    case unknown
  }

  /// A client of your own, for when one per app is not enough. Most apps only need
  /// ``DataPlot/initialize(apiKey:host:configure:)``.
  ///
  /// Every method returns at once, from any thread, and none throws: analytics must never break or
  /// slow down the app that uses it.
  public final class Client: Sendable {
    private enum Message: Sendable {
      case start
      case call(Core.Call)
      case consent(Bool)
      case optedOut(Bool)
      case configure(Options)
      case refresh
      case flush(CheckedContinuation<Void, Never>)
      case shutdown(CheckedContinuation<Void, Never>)
    }

    private let options: Locked<Options>
    private let choice: Locked<Choice>
    private let outside: Surroundings
    /// Keeps what is asked for in order on its way to the core.
    private let mailbox: AsyncStream<Message>.Continuation
    private let lifecycle = Locked<Lifecycle?>(nil)

    public convenience init(
      apiKey: String, host: String, configure: (inout Options) -> Void = { _ in }
    ) {
      var options = Options(apiKey: apiKey, host: host)
      configure(&options)
      let store: any Store =
        switch options.storage {
        case .device(let name): FileStore(name: name) ?? MemoryStore()
        case .memory: MemoryStore()
        }
      self.init(options, store: store, outside: .live)
      lifecycle.withLock { lifecycle in
        lifecycle = Lifecycle(
          onLeave: { [weak self] in await self?.flush() },
          onReturn: { [weak self] in self?.post(.refresh) })
      }
    }

    init(_ options: Options, store: any Store, outside: Surroundings) {
      let choice = Locked(
        Choice(consent: store.value(.consent), hasOptedOut: store.value(.optOut) ?? false))
      let core = Core(options: options, store: store, choice: choice, outside: outside)
      let (messages, mailbox) = AsyncStream.makeStream(of: Message.self)
      self.options = Locked(options)
      self.choice = choice
      self.outside = outside
      self.mailbox = mailbox
      Task.detached(priority: .utility) {
        for await message in messages {
          switch message {
          case .start: await core.start()
          case .call(let call): await core.submit(call)
          case .consent(let isGranted): await core.setConsent(isGranted)
          case .optedOut(let isOut): await core.setOptedOut(isOut)
          case .configure(let options): await core.configure(options)
          case .refresh: await core.refreshFacts()
          // Not waited for: a slow network must not hold up what comes after.
          case .flush(let done):
            Task {
              await core.flush()
              done.resume()
            }
          case .shutdown(let done):
            Task {
              await core.shutdown()
              done.resume()
            }
          }
        }
      }
      post(.start)
    }

    deinit { mailbox.finish() }

    private func post(_ message: Message) { mailbox.yield(message) }

    /// Record that something happened.
    ///
    /// ```swift
    /// track("checkout_completed", ["total": 49])
    /// ```
    ///
    /// Values can be text, numbers, `Bool`, `Date`, `URL`, `UUID`, enums with a raw value, and
    /// lists and dictionaries of them. They are copied now.
    public func track(_ event: String, _ properties: [String: Any]? = nil) {
      track(event, properties, context: [:])
    }

    /// Record an event with a name and a description for your team.
    ///
    /// The ID is what stays the same when you rename it. Without one it is made from the name:
    /// `Checkout completed` becomes `checkout_completed`.
    public func track(
      name: String, id: String? = nil, description: String? = nil,
      properties: [String: Any]? = nil
    ) {
      let name = words(name, atMost: Limits.nameLength)
      let description = words(description, atMost: Limits.descriptionLength)
      // In the context, as they describe the event and are not among what happened.
      var context: [String: JSON] = [:]
      context["event_name"] = name.map(JSON.string)
      context["event_description"] = description.map(JSON.string)
      track(id ?? eventID(from: name ?? ""), properties, context: context)
    }

    /// Record that somebody opened a screen.
    public func screen(_ name: String, _ properties: [String: Any] = [:]) {
      track(
        name: "Screen viewed", id: "screen_viewed",
        properties: properties.merging(["screen": name]) { $1 })
    }

    /// Say who the person is, when they sign in. Their earlier anonymous events become theirs.
    public func identify(_ userID: String, _ traits: [String: Any]? = nil) {
      guard isValidName(userID) else { return log("ignored identify with an invalid user ID") }
      post(.call(.identify(userID, draft("$identify", traits))))
    }

    /// Put the person in a group, such as a company. Later events carry it.
    public func group(_ groupID: String, _ traits: [String: Any]? = nil) {
      guard !groupID.isEmpty else { return log("ignored group without a group ID") }
      var draft = draft("$group", traits)
      draft.properties = (draft.properties ?? [:]).merging(["group_id": .string(groupID)]) { $1 }
      post(.call(.group(groupID, draft)))
    }

    /// Forget the person and start over. Call it when they sign out.
    public func reset() { post(.call(.reset)) }

    /// The person said yes: collect from now on, and send what waited for it. Remembered.
    public func grantConsent() {
      choice.withLock { $0.consent = true }
      post(.consent(true))
    }

    /// The person said no, or changed their mind: stop, and forget who they are. Remembered.
    public func denyConsent() {
      choice.withLock { $0.consent = false }
      post(.consent(false))
    }

    /// Whether the person has to be asked, and what they answered.
    public var consent: Consent {
      let choice = choice.withLock { $0 }
      if let isGranted = choice.consent { return isGranted ? .granted : .denied }
      return choice.mustAsk.map { $0 ? .needed : .notNeeded } ?? .unknown
    }

    /// Stop collecting on this device, and drop anything not yet sent. Remembered.
    public func optOut() {
      choice.withLock { $0.hasOptedOut = true }
      post(.optedOut(true))
    }

    /// Collect again after ``optOut()``.
    public func optIn() {
      choice.withLock { $0.hasOptedOut = false }
      post(.optedOut(false))
    }

    public var hasOptedOut: Bool { choice.withLock { $0.hasOptedOut } }

    /// Send every waiting event now. Returns when done. The SDK does this by itself.
    public func flush() async { await withCheckedContinuation { post(.flush($0)) } }

    /// Send what is left and stop.
    public func shutdown() async { await withCheckedContinuation { post(.shutdown($0)) } }

    /// Change options after the start. The policy and the storage stay as they were.
    public func configure(_ change: (inout Options) -> Void) {
      // Inside the lock, so two changes at once are sent on in the order they were made.
      options.withLock {
        change(&$0)
        post(.configure($0))
      }
    }

    /// Log what the SDK does.
    public func debug(_ isOn: Bool = true) { configure { $0.debug = isOn } }

    private func track(_ id: String, _ properties: [String: Any]?, context: [String: JSON]) {
      guard isValidName(id) else { return log("dropped an event with an invalid name: \(id)") }
      var draft = draft(id, properties)
      draft.context = context
      post(.call(.track(draft)))
    }

    private func draft(_ name: String, _ properties: [String: Any]?) -> Draft {
      let copy = properties.map {
        JSON.object($0) { log("left out \($0) of \(name): it cannot be sent as JSON") }
      }
      return Draft(name: name, properties: copy, date: outside.now())
    }

    private func log(_ message: @autoclosure () -> String) {
      if options.withLock({ $0.debug }) { outside.log(false, message()) }
    }
  }
}

private func seconds(_ value: TimeInterval, instead: TimeInterval) -> TimeInterval {
  value.isFinite && value > 0 ? min(value, 86_400) : instead
}

extension Surroundings {
  static var live: Surroundings {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    let session = URLSession(configuration: configuration)
    let logger = Logger(subsystem: "DataPlot", category: "analytics")
    return Surroundings(
      send: { request in
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
          throw URLError(.badServerResponse)
        }
        return (data, response)
      },
      log: { isWarning, message in
        if isWarning {
          logger.warning("\(message, privacy: .public)")
        } else {
          logger.debug("\(message, privacy: .public)")
        }
      })
  }
}
