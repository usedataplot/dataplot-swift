import Foundation
import os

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
