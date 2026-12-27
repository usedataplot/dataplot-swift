import Foundation

// What may be collected. Every SDK and the ingestion service have the same rules: the tests compare
// these with the shared ones in Tests/DataPlotTests/Protocol.

extension DataPlot {
  /// What may be collected about the people who use your app. It can only make the policy chosen
  /// in DataPlot stricter: of the two, the stricter always applies, setting by setting.
  ///
  /// ```swift
  /// $0.policy = .eu
  /// $0.policy = DataPlot.Policy(location: .country, technical: false, blocked: ["email"])
  /// ```
  public struct Policy: Sendable, Equatable {
    // Each from least to most: the order is what "stricter" means.
    public enum IPAddress: String, Sendable, CaseIterable { case none, shortened, full }
    public enum Location: String, Sendable, CaseIterable { case none, country, region, city }
    public enum Page: String, Sendable, CaseIterable { case none, path, full }
    public enum Device: String, Sendable, CaseIterable { case none, basic, detailed }

    /// Keep nothing and send nothing until the person has said yes.
    public var consent: Bool?
    public var ip: IPAddress?
    public var location: Location?
    public var page: Page?
    /// `basic`: phone or computer, and system. `detailed`: also version and model.
    public var device: Device?
    public var screen: Bool?
    /// Language and time zone.
    public var locale: Bool?
    public var campaign: Bool?
    /// Which events belong to one visit.
    public var session: Bool?
    /// Processor, memory and color scheme. Together they can recognize a device.
    public var technical: Bool?
    /// Properties with these names are removed, at any depth and however they are capitalized.
    public var blocked: [String]

    /// Settings you leave out follow the policy chosen in DataPlot.
    public init(
      consent: Bool? = nil, ip: IPAddress? = nil, location: Location? = nil, page: Page? = nil,
      device: Device? = nil, screen: Bool? = nil, locale: Bool? = nil, campaign: Bool? = nil,
      session: Bool? = nil, technical: Bool? = nil, blocked: [String] = []
    ) {
      self.consent = consent
      self.ip = ip
      self.location = location
      self.page = page
      self.device = device
      self.screen = screen
      self.locale = locale
      self.campaign = campaign
      self.session = session
      self.technical = technical
      self.blocked = blocked
    }

    /// Made for the GDPR and the ePrivacy rules: ask first, then collect little.
    public static let eu = Policy(
      consent: true, ip: IPAddress.none, location: .country, page: .path, device: .basic,
      screen: true, locale: true, campaign: true, session: true, technical: false)
    public static let balanced = Policy(
      consent: false, ip: IPAddress.none, location: .region, page: .path, device: .detailed,
      screen: true, locale: true, campaign: true, session: true, technical: false)
    public static let everything = Policy(
      consent: false, ip: .full, location: .city, page: .full, device: .detailed,
      screen: true, locale: true, campaign: true, session: true, technical: true)
  }
}

/// A policy with every setting decided: what applies to this person.
struct Rules: Sendable, Equatable {
  typealias Policy = DataPlot.Policy

  var consent = false
  var ip = Policy.IPAddress.none
  var location = Policy.Location.region
  var page = Policy.Page.path
  var device = Policy.Device.detailed
  var screen = true
  var locale = true
  var campaign = true
  var session = true
  var technical = false
  var blocked: [String] = []

  /// The balanced preset: what applies when a project has not said otherwise.
  init() {}

  /// What `policy` says, and the default for what it leaves out.
  init(_ policy: Policy) {
    consent = policy.consent ?? consent
    ip = policy.ip ?? ip
    location = policy.location ?? location
    page = policy.page ?? page
    device = policy.device ?? device
    screen = policy.screen ?? screen
    locale = policy.locale ?? locale
    campaign = policy.campaign ?? campaign
    session = policy.session ?? session
    technical = policy.technical ?? technical
    blocked = policy.blocked
  }

  /// The stricter of the two, setting by setting.
  func narrowed(by code: Policy) -> Rules {
    var rules = self
    rules.consent = consent || code.consent == true
    rules.ip = least(ip, code.ip)
    rules.location = least(location, code.location)
    rules.page = least(page, code.page)
    rules.device = least(device, code.device)
    rules.screen = screen && code.screen != false
    rules.locale = locale && code.locale != false
    rules.campaign = campaign && code.campaign != false
    rules.session = session && code.session != false
    rules.technical = technical && code.technical != false
    rules.blocked = blocked + code.blocked
    return rules
  }

  /// Whether this fact may be kept. Nil: it is not one of ours, but the customer's own.
  func allows(_ field: String) -> Bool? {
    switch field {
    case "country": reaches(location, .country)
    case "region": reaches(location, .region)
    case "city": reaches(location, .city)
    case "device_type", "os_name", "browser_name": reaches(device, .basic)
    case "os_version", "browser_version", "device_brand", "device_model":
      reaches(device, .detailed)
    case "screen_width", "screen_height", "viewport_width", "viewport_height", "pixel_ratio":
      screen
    case "language", "timezone": locale
    case "page_host", "page_path", "referrer_host": reaches(page, .path)
    case "page_url", "page_title", "referrer": reaches(page, .full)
    case "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content": campaign
    case "session_id": session
    case "ip": reaches(ip, .shortened)
    case "user_agent", "cpu_cores", "memory_gb", "connection_type", "color_scheme", "touch":
      technical
    default: nil
    }
  }

  func filter(context: [String: JSON]) -> [String: JSON] {
    context.filter { allows($0.key) ?? true }
  }

  func filter(properties: [String: JSON]) -> [String: JSON] {
    let names = Set(blocked.map { $0.lowercased() })
    func clean(_ value: JSON) -> JSON {
      switch value {
      case .array(let items): .array(items.map(clean))
      case .object(let object): .object(clean(object))
      default: value
      }
    }
    func clean(_ object: [String: JSON]) -> [String: JSON] {
      object.filter { !names.contains($0.key.lowercased()) }.mapValues(clean)
    }
    return names.isEmpty ? properties : clean(properties)
  }
}

private func rank<Level: CaseIterable & Equatable>(_ level: Level) -> Int {
  Array(Level.allCases).firstIndex(of: level) ?? 0
}
private func least<Level: CaseIterable & Equatable>(_ a: Level, _ b: Level?) -> Level {
  guard let b else { return a }
  return rank(a) <= rank(b) ? a : b
}
private func reaches<Level: CaseIterable & Equatable>(_ level: Level, _ needed: Level) -> Bool {
  rank(level) >= rank(needed)
}

/// Answers `GET /v1/config`.
struct RemoteConfig: Decodable {
  let policy: DataPlot.Policy?
}

extension DataPlot.Policy: Decodable {
  private enum Key: String, CodingKey {
    case consent, ip, location, page, device, screen, locale, campaign, session, technical, blocked
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: Key.self)
    func flag(_ key: Key) throws -> Bool? { try values.decodeIfPresent(Bool.self, forKey: key) }
    /// A level from a newer server than this SDK must not mean "collect more".
    func level<Level: RawRepresentable<String> & CaseIterable>(_ key: Key) throws -> Level? {
      guard let name = try values.decodeIfPresent(String.self, forKey: key) else { return nil }
      return Level(rawValue: name) ?? Level.allCases.first
    }
    self.init(
      consent: try flag(.consent), ip: try level(.ip), location: try level(.location),
      page: try level(.page), device: try level(.device), screen: try flag(.screen),
      locale: try flag(.locale), campaign: try flag(.campaign), session: try flag(.session),
      technical: try flag(.technical),
      blocked: try values.decodeIfPresent([String].self, forKey: .blocked) ?? [])
  }
}
