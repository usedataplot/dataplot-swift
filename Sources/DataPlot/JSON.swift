import Foundation

/// What can be sent. Properties become this when they are given, so later changes are not sent.
enum JSON: Sendable, Equatable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([JSON])
  case object([String: JSON])

  /// Nil for what has no meaning as JSON, such as a view, and for a missing optional.
  init?(_ value: Any) {
    if let optional = value as? any OptionalValue, optional.isMissing { return nil }
    switch value {
    case let value as JSON: self = value
    case is NSNull: self = .null
    case let value as String: self = .string(value)
    case let value as NSNumber: self = JSON(number: value)
    case let value as Date: self = .string(value.timestamp)
    case let value as URL: self = .string(value.absoluteString)
    case let value as UUID: self = .string(value.uuidString.lowercased())
    case let value as [String: Any]: self = .object(JSON.object(value))
    case let value as [Any]: self = .array(value.compactMap(JSON.init(_:)))
    case let value as any RawRepresentable:
      guard let raw = JSON(value.rawValue) else { return nil }
      self = raw
    default: return nil
    }
  }

  /// Every number and truth value of Swift becomes an `NSNumber`, which knows which it was.
  private init(number: NSNumber) {
    if CFGetTypeID(number) == CFBooleanGetTypeID() {
      self = .bool(number.boolValue)
    } else if CFNumberIsFloatType(number) || number is NSDecimalNumber
      || (number.int64Value < 0 && number.doubleValue > 0)
    {
      self = number.doubleValue.isFinite ? .double(number.doubleValue) : .null
    } else {
      self = .int(number.int64Value)
    }
  }

  static func object(_ values: [String: Any], onDrop: (String) -> Void = { _ in }) -> [String: JSON]
  {
    var object: [String: JSON] = [:]
    for (name, value) in values {
      if let json = JSON(value) { object[name] = json } else { onDrop(name) }
    }
    return object
  }

  var string: String? {
    if case .string(let value) = self { value } else { nil }
  }
}

private protocol OptionalValue { var isMissing: Bool { get } }
extension Optional: OptionalValue {
  var isMissing: Bool { self == nil }
}

extension JSON: Codable {
  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .int(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSON].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSON].self))
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral
{
  init(stringLiteral value: String) { self = .string(value) }
  init(integerLiteral value: Int64) { self = .int(value) }
  init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension Date {
  /// RFC 3339 in UTC, with milliseconds.
  var timestamp: String { formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
}
