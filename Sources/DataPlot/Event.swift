import Foundation

/// What one event and one request may hold. The ingestion service has the same numbers.
enum Limits {
  static let eventBytes = 32 * 1024
  static let bodyBytes = 1024 * 1024
  static let batchEvents = 500
  static let nameLength = 200
  static let descriptionLength = 500
  /// Room for `sent_at` and the comma between events.
  static let overheadBytes = 64
}

/// What a method was called with, as things were at that moment.
struct Draft: Sendable {
  let name: String
  var properties: [String: JSON]?
  var context: [String: JSON] = [:]
  let date: Date
  /// What `Options.context` was then.
  var shared: [String: JSON] = [:]
}

/// An event as it waits to be sent. `sent_at` is added on each attempt.
struct QueuedEvent: Sendable {
  let id: String
  let name: String
  let json: Data

  private struct Fields: Codable {
    let event_id: String
    let event: String
    var anonymous_id: String?
    var user_id: String?
    var timestamp: String?
    var properties: [String: JSON]?
    var context: [String: JSON]?
  }

  init(
    name: String, identity: Identity, date: Date, properties: [String: JSON]?,
    context: [String: JSON]
  ) throws {
    id = UUID().uuidString.lowercased()
    self.name = name
    json = try JSONEncoder.compact.encode(
      Fields(
        event_id: id, event: name, anonymous_id: identity.anonymousID, user_id: identity.userID,
        timestamp: date.timestamp, properties: properties, context: context))
  }

  /// One that was kept. Nil if it was cut off, such as when the app was stopped while writing.
  init?(json: Data) {
    guard let fields = try? JSONDecoder().decode(Fields.self, from: json) else { return nil }
    id = fields.event_id
    name = fields.event
    self.json = json
  }

  static func body(_ events: some Collection<QueuedEvent>, sentAt: Date) -> Data {
    let stamp = Data(#","sent_at":"\#(sentAt.timestamp)"}"#.utf8)
    var body = Data(#"{"events":["#.utf8)
    for (index, event) in events.enumerated() {
      if index > 0 { body.append(UInt8(ascii: ",")) }
      body.append(event.json.dropLast())  // its closing brace
      body.append(stamp)
    }
    body.append(Data("]}".utf8))
    return body
  }
}

struct Identity: Codable, Sendable {
  var anonymousID = UUID().uuidString.lowercased()
  var userID: String?
  var groupID: String?
}

/// A visit, which ends after half an hour without an event.
struct Session: Codable, Sendable {
  static let length: TimeInterval = 30 * 60

  var id = UUID().uuidString.lowercased()
  var last: Date
  var campaign: [String: JSON] = [:]
}

/// `Checkout completed!` → `checkout_completed`. Letters of any language stay.
func eventID(from name: String) -> String {
  name.lowercased().unicodeScalars
    .split { scalar in
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
        .decimalNumber, .letterNumber, .otherNumber:
        false
      default: true
      }
    }
    .map(String.init)
    .joined(separator: "_")
}

/// Trimmed and cut to length, or nil if there is nothing in it.
func words(_ text: String?, atMost length: Int) -> String? {
  let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  return trimmed.isEmpty ? nil : String(trimmed.prefix(length))
}

/// Counted the way the server does.
func isValidName(_ name: String) -> Bool {
  words(name, atMost: 1) != nil && name.utf16.count <= Limits.nameLength
}

extension JSONEncoder {
  static var compact: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return encoder
  }
}
