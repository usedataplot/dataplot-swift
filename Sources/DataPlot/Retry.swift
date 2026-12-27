import Foundation

/// How long to wait before trying again.
enum Retry {
  /// The first retry comes after about a second. Each one after it waits twice as long.
  private static let firstDelay: TimeInterval = 1
  private static let longestDelay: TimeInterval = 60
  /// The longest `Retry-After` we honour, so a bad header cannot stop sending for good.
  private static let longestRetryAfter: TimeInterval = 10 * 60
  /// After a `402`, unless the server says.
  static let pause: TimeInterval = 5 * 60

  /// After this many failures in a row. `random` is from 0 to 1, so many devices do not retry at
  /// the same moment.
  static func backoff(_ failures: Int, random: Double) -> TimeInterval {
    let ceiling = min(longestDelay, firstDelay * pow(2, Double(failures - 1)))
    return ceiling / 2 + random * ceiling / 2
  }

  /// What a `Retry-After` header asks for, in seconds from now. It holds seconds or a date.
  static func after(_ response: HTTPURLResponse, now: Date) -> TimeInterval? {
    guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
    let delay = TimeInterval(header) ?? httpDate(header)?.timeIntervalSince(now)
    guard let delay, delay.isFinite else { return nil }
    return min(max(delay, 0), longestRetryAfter)
  }

  private static func httpDate(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text)
  }
}
