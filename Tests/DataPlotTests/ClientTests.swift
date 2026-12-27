import Foundation
import Testing

@testable import DataPlot

private typealias Answer = World.Answer
private struct Offline: Error {}

@Suite("Sending")
struct SendingTests {
  @Test func postsABatchWithTheKey() async throws {
    let world = World()
    let client = world.client { $0.host = "http://localhost:4200/" }
    client.track("page_viewed", ["path": "/"])
    await client.flush()
    #expect(world.requests.map(\.url) == ["http://localhost:4200/v1/events"])
    #expect(world.requests[0].key == "Bearer dp_test")
    #expect(world.events[0]["properties"] == .object(["path": "/"]))
    #expect(world.events[0]["context"]?["platform"] == "ios")
  }

  @Test func saysSoWithoutAHost() async throws {
    let world = World()
    let client = world.client { $0.host = "" }
    client.track("a")
    await client.flush()
    #expect(world.requests.isEmpty && world.asked == 0)
    #expect(world.warnings.count == 1)
  }

  @Test func sendsOnceEnoughAreWaiting() async throws {
    let world = World()
    let client = world.client { $0.flushAt = 3 }
    for name in ["a", "b", "c"] { client.track(name) }
    try await until { world.requests.count == 1 }
    #expect(world.names == ["a", "b", "c"])
  }

  @Test func sendsAfterTheInterval() async throws {
    let world = World()
    let client = world.client()
    client.track("a")
    #expect(try await world.nextSleep() == 5)
    #expect(world.requests.isEmpty)
    try await world.wake()
    try await until { world.names == ["a"] }
    withExtendedLifetime(client) {}
  }

  @Test func putsAtMost500InOneRequest() async throws {
    let world = World()
    let client = world.client {
      $0.flushAt = 500
      $0.maxQueueSize = 2000
    }
    for _ in 0..<1100 { client.track("a") }
    await client.flush()
    #expect(world.events.count == 1100)
    #expect(world.requests.allSatisfy { $0.events.count <= 500 })
  }

  @Test func backsOffAndKeepsTheEventID() async throws {
    let world = World(answer: { attempt, _ in Answer(status: attempt <= 3 ? 503 : 202) })
    let client = world.client()
    client.track("a")
    await client.flush()
    // Without jitter, the waits are half of 1 s, 2 s and 4 s.
    for (count, delay) in [(1, 0.5), (2, 1), (3, 2)] {
      try await until { world.requests.count == count }
      #expect(try await world.nextSleep() == delay)
      try await world.wake()
    }
    try await until { world.requests.count == 4 }
    #expect(Set(world.events.map { $0["event_id"]!.string }).count == 1)
    #expect(Set(world.events.map { $0["sent_at"]!.string }).count == 4)
    await client.flush()
    #expect(world.requests.count == 4)
  }

  @Test func honoursRetryAfter() async throws {
    let world = World(answer: { attempt, _ in
      attempt == 1 ? Answer(status: 429, headers: ["Retry-After": "7"]) : Answer()
    })
    let client = world.client()
    client.track("a")
    await client.flush()
    #expect(try await world.nextSleep() == 7)
  }

  @Test func splitsWhatIsTooLarge() async throws {
    let world = World(answer: { _, events in Answer(status: events > 2 ? 413 : 202) })
    let client = world.client()
    for name in ["a", "b", "c", "d", "e"] { client.track(name) }
    await client.flush()
    let delivered = world.requests.filter { $0.events.count <= 2 }.flatMap(\.events)
    #expect(delivered.map { $0["event"]?.string } == ["a", "b", "c", "d", "e"])
  }

  @Test func dropsOneThatIsStillTooLarge() async throws {
    let world = World(answer: { _, _ in Answer(status: 413) })
    let client = world.client()
    client.track("a")
    await client.flush()
    await client.flush()
    #expect(world.requests.count == 1)
  }

  @Test func stopsAfter401UntilTheKeyChanges() async throws {
    let world = World(answer: { attempt, _ in Answer(status: attempt == 1 ? 401 : 202) })
    let client = world.client()
    client.track("a")
    await client.flush()
    client.track("b")
    await client.flush()
    #expect(world.requests.count == 1 && world.warnings.count == 1)
    client.configure { $0.apiKey = "dp_new" }
    await client.flush()
    #expect(world.requests[1].key == "Bearer dp_new")
    #expect(world.requests[1].events.map { $0["event"]?.string } == ["a", "b"])
  }

  @Test func pausesAfter402() async throws {
    let world = World(answer: { attempt, _ in Answer(status: attempt == 1 ? 402 : 202) })
    let client = world.client()
    client.track("a")
    await client.flush()
    client.track("b")
    await client.flush()
    #expect(world.requests.count == 1)
    #expect(try await world.nextSleep() == 300)
    try await world.wake()
    try await until { world.requests.count == 2 }
    #expect(world.requests[1].events.map { $0["event"]?.string } == ["b"])
  }

  @Test func dropsWhatIsMalformed() async throws {
    let world = World(answer: { _, _ in Answer(status: 400) })
    let client = world.client()
    client.track("a")
    await client.flush()
    await client.flush()
    #expect(world.requests.count == 1)
  }

  @Test func saysWhatWasRejected() async throws {
    let world = World(answer: { _, _ in
      Answer(
        body: #"{"accepted":0,"rejected":[{"index":0,"code":"invalid_event","message":"no"}]}"#)
    })
    let client = world.client { $0.debug = true }
    client.track("a")
    await client.flush()
    #expect(world.log.contains("invalid_event"))
  }

  @Test func sendsWhatIsLeftAndStops() async throws {
    let world = World()
    let client = world.client()
    client.track("a")
    await client.shutdown()
    client.track("b")
    await client.flush()
    #expect(world.names == ["a"])
  }
}

@Suite("What is kept")
struct StorageTests {
  let store: any Store
  init() {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dataplot-tests/\(UUID().uuidString)")
    store = FileStore(folder: folder)
  }

  @Test func sendsUnsentEventsNextTime() async throws {
    let offline = World(store: store, answer: { _, _ in throw Offline() })
    let first = offline.client()
    first.track("a")
    first.track("b", ["note": "line\nbreak / æøå"])
    await first.shutdown()

    let world = World(store: store)
    await world.client().flush()
    #expect(world.names == ["a", "b"])
    #expect(world.events[1]["properties"]?["note"] == "line\nbreak / æøå")
    #expect(
      world.events.map { $0["event_id"] } == offline.requests[0].events.map { $0["event_id"] })
    #expect(store.read(.queue) == nil)
  }

  @Test func survivesABrokenFile() async throws {
    store.write(.queue, Data("{\"event_id\":\"1\",\"eve".utf8))
    store.write(.identity, Data("?".utf8))
    let world = World(store: store)
    let client = world.client()
    client.track("a")
    await client.flush()
    #expect(world.names == ["a"])
  }

  @Test func dropsTheOldestWhenFull() async throws {
    let world = World(store: store, answer: { _, _ in throw Offline() })
    let client = world.client {
      $0.maxQueueSize = 3
      $0.flushAt = 100
    }
    for index in 0..<20 { client.track("event_\(index)") }
    await client.shutdown()
    let next = World(store: store)
    await next.client { $0.maxQueueSize = 3 }.flush()
    #expect(next.names == ["event_17", "event_18", "event_19"])
  }

  @Test func keepsTheAnonymousIDUntilReset() async throws {
    let world = World(store: store)
    let first = world.client()
    first.track("a")
    await first.shutdown()
    let second = world.client()
    second.track("b")
    second.reset()
    second.track("c")
    await second.flush()
    let ids = world.events.map { $0["anonymous_id"]!.string }
    #expect(ids[0] == ids[1] && ids[1] != ids[2])
  }

  @Test func remembersAnOptOut() async throws {
    let world = World(store: store)
    let first = world.client()
    first.track("a")
    first.optOut()
    #expect(first.hasOptedOut)
    await first.shutdown()
    #expect(store.read(.identity) == nil && store.read(.queue) == nil)

    let second = world.client()
    #expect(second.hasOptedOut)
    second.track("b")
    await second.flush()
    #expect(world.events.isEmpty)
    second.optIn()
    second.track("c")
    await second.flush()
    #expect(world.names == ["c"])
  }

  @Test func aVisitEndsAfterHalfAnHour() async throws {
    let world = World(store: store)
    let client = world.client()
    client.track("a")
    world.pass(29 * 60)
    client.track("b")
    world.pass(31 * 60)
    client.track("c")
    await client.flush()
    let visits = world.events.map { $0["context"]!["session_id"]!.string }
    #expect(visits[0] == visits[1] && visits[1] != visits[2])
  }
}

@Suite("The data policy")
struct PolicyTests {
  private static let facts: [String: JSON] = [
    "language": "da", "os_name": "iOS", "os_version": "27.3", "cpu_cores": 6,
  ]
  private static func policy(_ json: String) -> @Sendable (Int) throws -> World.Answer {
    { _ in World.Answer(status: 200, body: "{\"policy\":\(json)}") }
  }

  @Test func keepsWhatTheProjectAllows() async throws {
    let world = World(
      facts: Self.facts, policy: Self.policy(#"{"device":"basic","blocked":["email"]}"#))
    let client = world.client { $0.context = ["store": "cph"] }
    client.track("a", ["email": "x", "plan": "pro"])
    await client.flush()
    let context = try #require(world.events[0]["context"]?.fields)
    #expect(context["os_name"] == "iOS" && context["language"] == "da" && context["store"] == "cph")
    #expect(context["os_version"] == nil && context["cpu_cores"] == nil)
    #expect(world.events[0]["properties"] == .object(["plan": "pro"]))
  }

  @Test func codeOnlyMakesItStricter() async throws {
    let world = World(
      facts: Self.facts, policy: Self.policy(#"{"locale":false,"technical":false}"#))
    let client = world.client {
      $0.policy = DataPlot.Policy(
        device: DataPlot.Policy.Device.none, locale: true, technical: true)
    }
    client.track("a")
    await client.flush()
    let context = try #require(world.events[0]["context"]?.fields)
    for name in Self.facts.keys { #expect(context[name] == nil) }
  }

  @Test func waitsForConsent() async throws {
    let store = MemoryStore()
    let world = World(store: store, facts: Self.facts, policy: Self.policy(#"{"consent":true}"#))
    let wasAsked = Locked(0)
    let client = world.client { $0.onConsentNeeded = { wasAsked.withLock { $0 += 1 } } }
    #expect(client.consent == .unknown)
    client.track("a")
    await client.flush()
    try await until { wasAsked.withLock { $0 } == 1 }
    #expect(client.consent == .needed)
    #expect(world.requests.isEmpty)
    #expect(
      store.read(.identity) == nil && store.read(.session) == nil && store.read(.queue) == nil)

    client.grantConsent()
    #expect(client.consent == .granted)
    await client.flush()
    #expect(world.names == ["a"])
    #expect(world.client().consent == .granted)
  }

  @Test func forgetsWhoSaysNo() async throws {
    let store = MemoryStore()
    let world = World(store: store, policy: Self.policy(#"{"consent":true}"#))
    let client = world.client { $0.onConsentNeeded = {} }
    client.track("a")
    client.denyConsent()
    client.track("b")
    await client.flush()
    #expect(world.requests.isEmpty && client.consent == .denied)
    #expect(store.read(.identity) == nil)
    // Changing their mind starts from there: what happened before stays forgotten.
    client.grantConsent()
    client.track("c")
    await client.flush()
    #expect(world.names == ["c"])
  }

  @Test func holdsEverythingUntilThePolicyIsKnown() async throws {
    let world = World(policy: { attempt in
      if attempt < 3 { throw Offline() }
      return Answer(status: 200, body: "{}")
    })
    let client = world.client()
    client.track("a")
    try await until { world.asked == 1 }
    #expect(try await world.nextSleep() == 0.5)
    #expect(client.consent == .unknown && world.requests.isEmpty)
    try await world.wake()
    try await until { world.asked == 2 }
    try await world.wake()
    try await until { world.asked == 3 }
    await client.flush()
    #expect(world.names == ["a"] && client.consent == .notNeeded)
  }

  @Test func worksWithAnOlderServer() async throws {
    let world = World(policy: { _ in Answer(status: 404) })
    let client = world.client()
    client.track("a")
    await client.flush()
    #expect(world.names == ["a"])
  }

  @Test func canDecideAlone() async throws {
    let world = World()
    let client = world.client {
      $0.remotePolicy = false
      $0.policy = .eu
      $0.onConsentNeeded = {}
    }
    client.track("a")
    await client.flush()
    #expect(client.consent == .needed && world.asked == 0 && world.requests.isEmpty)
  }

  @Test func anUnknownLevelIsTheStrictest() throws {
    let policy = try JSONDecoder().decode(
      DataPlot.Policy.self, from: Data(#"{"location":"street"}"#.utf8))
    #expect(policy.location == DataPlot.Policy.Location.none)
  }
}

@Suite("Events")
struct EventTests {
  private enum Plan: String { case pro }

  @Test func readsWhatSwiftHas() throws {
    let missing: Int? = nil
    let present: Int? = 3
    let values: [String: Any] = [
      "text": "a", "whole": 1, "half": 0.5, "one": 1.0, "yes": true, "zero": 0,
      "large": Int64(9_007_199_254_740_993), "huge": UInt64.max, "money": Decimal(string: "9.95")!,
      "nan": Double.nan, "null": NSNull(), "missing": missing as Any, "present": present as Any,
      "date": Date(timeIntervalSince1970: 0), "url": URL(string: "https://x.test/a")!,
      "plan": Plan.pro, "list": [1, "b", [true]] as [Any], "view": Offline(),
    ]
    var dropped: [String] = []
    let read = JSON.object(values) { dropped.append($0) }
    let expected: [String: JSON] = [
      "text": "a", "whole": 1, "half": .double(0.5), "one": .double(1), "yes": true, "zero": 0,
      "large": 9_007_199_254_740_993, "huge": .double(Double(UInt64.max)), "money": .double(9.95),
      "nan": .null, "null": .null, "present": 3, "date": "1970-01-01T00:00:00.000Z",
      "url": "https://x.test/a", "plan": "pro", "list": .array([1, "b", .array([true])]),
    ]
    for (name, value) in expected { #expect(read[name] == value, "\(name)") }
    #expect(dropped.sorted() == ["missing", "view"])
  }

  @Test func makesTheIDFromTheName() async throws {
    let world = World()
    let client = world.client()
    client.track(name: "Checkout completed!", description: "Paid", properties: ["total": 49])
    client.track(name: "Checkout completed", id: "paid")
    client.track(name: "Købt på ny")
    client.track(name: "  ")
    client.track("")
    client.track(String(repeating: "x", count: 201))
    client.screen("Pricing")
    await client.flush()
    #expect(world.names == ["checkout_completed", "paid", "købt_på_ny", "screen_viewed"])
    #expect(world.events[0]["context"]?["event_name"] == "Checkout completed!")
    #expect(world.events[0]["context"]?["event_description"] == "Paid")
    #expect(world.events[3]["properties"] == .object(["screen": "Pricing"]))
  }

  @Test func dropsWhatIsTooLarge() async throws {
    let world = World()
    let client = world.client()
    client.track("a", ["text": String(repeating: "x", count: 33_000)])
    client.track("b")
    await client.flush()
    #expect(world.names == ["b"])
  }

  @Test func keepsTheOrderFromManyThreads() async throws {
    let world = World()
    let client = world.client { $0.maxQueueSize = 5000 }
    await withTaskGroup(of: Void.self) { group in
      for thread in 0..<8 {
        group.addTask { for index in 0..<200 { client.track("t\(thread)", ["index": index]) } }
      }
    }
    await client.flush()
    #expect(world.events.count == 1600)
    for thread in 0..<8 {
      let own = world.events.filter { $0["event"] == .string("t\(thread)") }
      #expect(own.map { $0["properties"]?["index"] } == (0..<200).map { .int($0) })
    }
  }

  @Test @MainActor func theDeviceKnowsItself() {
    let facts = Device.facts()
    for name in ["device_type", "os_name", "os_version", "timezone", "language", "cpu_cores"] {
      #expect(facts[name] != nil, "\(name)")
    }
    // Everything it says is something a policy decides over, or about the app.
    for name in facts.keys where !name.hasPrefix("app_") {
      #expect(Rules().allows(name) != nil, "\(name)")
    }
  }

  @Test func aClientNobodyHoldsIsGone() async throws {
    let world = World()
    weak var gone: DataPlot.Client?
    do {
      let client = world.client()
      client.track("a")
      gone = client
    }
    #expect(gone == nil)
  }
}
