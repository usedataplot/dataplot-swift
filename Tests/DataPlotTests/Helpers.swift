import Foundation

@testable import DataPlot

/// A stand-in for the ingestion API, the clock and the device.
final class World: Sendable {
  struct Request {
    let url: String
    let key: String?
    let body: [String: JSON]
    var events: [[String: JSON]] { body["events"]?.list.compactMap(\.fields) ?? [] }
  }
  struct Answer {
    var status = 202
    var headers: [String: String] = [:]
    var body = #"{"accepted":0,"rejected":[]}"#
  }
  private struct State {
    var requests: [Request] = []
    var asked = 0
    var now = Date()
    var sleepers: [UUID: (delay: TimeInterval, wake: CheckedContinuation<Void, any Error>)] = [:]
    var log: [String] = []
    var warnings: [String] = []
  }
  private let state = Locked(State())
  let store: any Store
  let answer: @Sendable (_ attempt: Int, _ events: Int) throws -> Answer
  let policy: @Sendable (_ attempt: Int) throws -> Answer
  let facts: [String: JSON]

  init(
    store: any Store = MemoryStore(), facts: [String: JSON] = [:],
    policy: @escaping @Sendable (Int) throws -> Answer = { _ in Answer(status: 200, body: "{}") },
    answer: @escaping @Sendable (Int, Int) throws -> Answer = { _, _ in Answer() }
  ) {
    self.store = store
    self.facts = facts
    self.policy = policy
    self.answer = answer
  }

  func client(_ configure: (inout DataPlot.Options) -> Void = { _ in }) -> DataPlot.Client {
    var options = DataPlot.Options(apiKey: "dp_test", host: "http://ingest.test")
    configure(&options)
    return DataPlot.Client(options, store: store, outside: surroundings)
  }

  private var surroundings: Surroundings {
    Surroundings(
      platform: "ios",
      facts: { [facts] in facts },
      send: { [self] in try respond(to: $0) },
      now: { [self] in state.withLock { $0.now } },
      sleep: { [self] in try await sleep($0) },
      random: { 0 },
      log: { [self] isWarning, message in
        state.withLock {
          if isWarning { $0.warnings.append(message) } else { $0.log.append(message) }
        }
      })
  }

  private func respond(to request: URLRequest) throws -> (Data, HTTPURLResponse) {
    let answer: Answer
    if request.url?.path == "/v1/config" {
      answer = try policy(
        state.withLock {
          $0.asked += 1
          return $0.asked
        })
    } else {
      let body = try JSONDecoder().decode([String: JSON].self, from: request.httpBody ?? Data())
      let made = Request(
        url: request.url?.absoluteString ?? "",
        key: request.value(forHTTPHeaderField: "Authorization"), body: body)
      let attempt = state.withLock {
        $0.requests.append(made)
        return $0.requests.count
      }
      answer = try self.answer(attempt, made.events.count)
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
    return (Data(answer.body.utf8), response)
  }

  private func sleep(_ delay: TimeInterval) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (wake: CheckedContinuation<Void, any Error>) in
        // Looked at inside the lock, so a cancellation is seen here or by the handler below.
        let isCancelled = state.withLock { state -> Bool in
          if Task.isCancelled { return true }
          state.sleepers[id] = (delay, wake)
          return false
        }
        if isCancelled { wake.resume(throwing: CancellationError()) }
      }
    } onCancel: {
      let sleeper = state.withLock { $0.sleepers.removeValue(forKey: id) }
      sleeper?.wake.resume(throwing: CancellationError())
    }
  }

  /// How long the SDK sleeps now, once it does.
  func nextSleep() async throws -> TimeInterval {
    try await until { state.withLock { $0.sleepers.values.first?.delay } }
  }

  /// Lets the time pass that it sleeps for.
  func wake() async throws {
    let delay = try await nextSleep()
    let sleepers = state.withLock { state in
      state.now += delay
      // Named, as older versions of Swift do not know `$0` inside `defer`.
      defer { state.sleepers = [:] }
      return state.sleepers.values
    }
    sleepers.forEach { $0.wake.resume() }
  }

  func pass(_ time: TimeInterval) { state.withLock { $0.now += time } }

  var requests: [Request] { state.withLock { $0.requests } }
  var asked: Int { state.withLock { $0.asked } }
  var log: String { state.withLock { $0.log.joined(separator: "\n") } }
  var warnings: [String] { state.withLock { $0.warnings } }
  var events: [[String: JSON]] { requests.flatMap(\.events) }
  var names: [String] { events.compactMap { $0["event"]?.string } }
}

struct TookTooLong: Error {}

/// Waits for something that happens by itself.
func until<Value>(_ value: () -> Value?) async throws -> Value {
  for _ in 0..<2000 {
    if let value = value() { return value }
    try await Task.sleep(nanoseconds: 1_000_000)
  }
  throw TookTooLong()
}
func until(_ isTrue: () -> Bool) async throws {
  _ = try await until { isTrue() ? true : nil }
}

extension JSON {
  var fields: [String: JSON]? { if case .object(let fields) = self { fields } else { nil } }
  var list: [JSON] { if case .array(let list) = self { list } else { [] } }
  subscript(_ name: String) -> JSON? { fields?[name] }

  /// As somebody would pass it to `track`.
  var plain: Any {
    switch self {
    case .null: NSNull()
    case .bool(let value): value
    case .int(let value): value
    case .double(let value): value
    case .string(let value): value
    case .array(let items): items.map(\.plain)
    case .object(let fields): fields.mapValues(\.plain)
    }
  }
}

/// The rules and fixtures every SDK shares.
let sharedProtocol = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().appendingPathComponent("Protocol")

func fixture(_ name: String) throws -> JSON {
  let file = sharedProtocol.appendingPathComponent("fixtures/\(name).json")
  return try JSONDecoder().decode(JSON.self, from: Data(contentsOf: file))
}
