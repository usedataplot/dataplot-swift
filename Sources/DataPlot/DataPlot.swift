import os

/// The one client most apps need, behind plain functions.
///
/// ```swift
/// DataPlot.initialize(apiKey: "dp_…", host: "https://…")
/// DataPlot.track("upgrade_clicked", ["plan": "pro"])
/// ```
public enum DataPlot {
  static let library = "dataplot-swift"
  /// Kept equal to the tag it is released as.
  public static let version = "0.1.0"

  private static let shared = Locked<Client?>(nil)

  private static func client(_ method: StaticString = #function) -> Client? {
    let client = shared.withLock { $0 }
    if client == nil {
      Logger(subsystem: "DataPlot", category: "analytics")
        .warning("call DataPlot.initialize before \(method, privacy: .public)")
    }
    return client
  }

  /// Starts the shared client. Do it once, as the app starts. Calling it again only changes options
  /// such as `apiKey` and `flushAt`.
  ///
  /// ```swift
  /// DataPlot.initialize(apiKey: "dp_…", host: "https://…") {
  ///   $0.policy = .eu
  ///   $0.onConsentNeeded = { showBanner() }
  /// }
  /// ```
  @discardableResult
  public static func initialize(
    apiKey: String, host: String, configure: (inout Options) -> Void = { _ in }
  ) -> Client {
    // Inside the lock, so two at once do not make two clients that share their files.
    shared.withLock { shared in
      if let shared {
        shared.configure {
          $0.apiKey = apiKey
          $0.host = host
          configure(&$0)
        }
        return shared
      }
      let client = Client(apiKey: apiKey, host: host, configure: configure)
      shared = client
      return client
    }
  }

  /// Record that something happened: `track("checkout_completed", ["total": 49])`.
  public static func track(_ event: String, _ properties: [String: Any]? = nil) {
    client()?.track(event, properties)
  }

  /// Record an event with a name and a description for your team. Without an ID, it is made from the
  /// name: `Checkout completed` becomes `checkout_completed`.
  public static func track(
    name: String, id: String? = nil, description: String? = nil, properties: [String: Any]? = nil
  ) {
    client()?.track(name: name, id: id, description: description, properties: properties)
  }

  /// Record that somebody opened a screen. In SwiftUI, use the `dataPlotScreen` modifier.
  public static func screen(_ name: String, _ properties: [String: Any] = [:]) {
    client()?.screen(name, properties)
  }

  /// Say who the person is, when they sign in. Their earlier anonymous events become theirs.
  public static func identify(_ userID: String, _ traits: [String: Any]? = nil) {
    client()?.identify(userID, traits)
  }

  /// Put the person in a group, such as a company. Later events carry it.
  public static func group(_ groupID: String, _ traits: [String: Any]? = nil) {
    client()?.group(groupID, traits)
  }

  /// Forget the person and start over. Call it when they sign out.
  public static func reset() { client()?.reset() }

  /// The person said yes: collect from now on, and send what waited for it. Remembered.
  public static func grantConsent() { client()?.grantConsent() }

  /// The person said no, or changed their mind: stop, and forget who they are. Remembered.
  public static func denyConsent() { client()?.denyConsent() }

  /// Whether the person has to be asked, and what they answered.
  public static var consent: Consent { client()?.consent ?? .unknown }

  /// Stop collecting on this device, and drop anything not yet sent. Remembered.
  public static func optOut() { client()?.optOut() }

  /// Collect again after ``optOut()``.
  public static func optIn() { client()?.optIn() }

  public static var hasOptedOut: Bool { client()?.hasOptedOut ?? false }

  /// Send every waiting event now. The SDK does this by itself, also when the app is left.
  public static func flush() async { await client()?.flush() }

  /// Send what is left and stop.
  public static func shutdown() async { await client()?.shutdown() }

  /// Change options after the start: `configure { $0.flushAt = 50 }`.
  public static func configure(_ change: (inout Options) -> Void) { client()?.configure(change) }

  /// Log what the SDK does.
  public static func debug(_ isOn: Bool = true) { client()?.debug(isOn) }
}
