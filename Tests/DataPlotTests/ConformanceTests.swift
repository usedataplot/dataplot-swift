import Foundation
import Testing

@testable import DataPlot

@Suite("The fixtures every SDK shares")
struct ConformanceTests {
  @Test("sends what every SDK sends", arguments: try fixture("sdk")["scenarios"]!.list)
  func scenario(_ scenario: JSON) async throws {
    let world = World()
    let client = world.client()
    for call in scenario["calls"]!.list {
      let args = call["args"]!.list
      var properties = args.count > 1 ? args[1].plain as? [String: Any] : nil
      switch call["method"]!.string {
      case "track": client.track(args[0].string!, properties)
      case "identify": client.identify(args[0].string!, properties)
      case "group": client.group(args[0].string!, properties)
      case "reset": client.reset()
      case "optOut": client.optOut()
      case "optIn": client.optIn()
      case let other: Issue.record("the test does not know \(other ?? "?")")
      }
      for (name, value) in call["mutate"]?.fields ?? [:] { properties?[name] = value.plain }
    }
    await client.flush()

    let expected = scenario["expect"]!.list
    try #require(world.names == expected.map { $0["event"]!.string! })
    var ids: [String: JSON] = [:]
    for (event, expected) in zip(world.events, expected) {
      expect(.object(event), has: expected, &ids)
      #expect(UUID(uuidString: event["event_id"]?.string ?? "") != nil)
      let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
      #expect(throws: Never.self) { try format.parse(event["timestamp"]?.string ?? "") }
      #expect(throws: Never.self) { try format.parse(event["sent_at"]?.string ?? "") }
      #expect(event["context"]?["library"] == "dataplot-swift")
      #expect(event["context"]?["library_version"] == .string(DataPlot.version))
    }
    #expect(Set(world.events.map { $0["event_id"]?.string }).count == expected.count)
  }

  private func expect(_ actual: JSON?, has expected: JSON, _ ids: inout [String: JSON]) {
    switch expected {
    case "$absent": #expect(actual == nil || actual == .null)
    case .string(let name) where name.hasPrefix("$anonymous_id"):
      if let known = ids[name] {
        #expect(actual == known)
      } else {
        #expect(actual?.string != nil && !ids.values.contains(actual!))
        ids[name] = actual
      }
    case .object(let fields):
      for (name, value) in fields { expect(actual?[name], has: value, &ids) }
    default: #expect(actual == expected)
    }
  }

  @Test("keeps what the policy allows", arguments: try fixture("policy")["cases"]!.list)
  func policy(_ example: JSON) throws {
    func read(_ json: JSON) throws -> DataPlot.Policy {
      try JSONDecoder().decode(DataPlot.Policy.self, from: JSONEncoder().encode(json))
    }
    let presets: [String: DataPlot.Policy] = [
      "eu": .eu, "balanced": .balanced, "everything": .everything,
    ]
    var chosen = try #require(presets[example["preset"]!.string!])
    if let change = try example["change"].map(read) {
      chosen.screen = change.screen ?? chosen.screen
      chosen.locale = change.locale ?? chosen.locale
      chosen.session = change.session ?? chosen.session
      chosen.campaign = change.campaign ?? chosen.campaign
      chosen.blocked += change.blocked
    }
    let rules = Rules(chosen).narrowed(by: try example["code"].map(read) ?? DataPlot.Policy())
    #expect(
      rules.filter(context: example["context"]!.fields!) == example["expect"]!["context"]!.fields)
    #expect(
      rules.filter(properties: example["properties"]!.fields!)
        == example["expect"]!["properties"]!.fields)
  }

  @Test("knows every fact and preset in policy.ts")
  func policyInStep() throws {
    let file = sharedProtocol.appendingPathComponent("src/policy.ts")
    let source = try String(contentsOf: file, encoding: .utf8)
    let table = try #require(
      source.components(separatedBy: "CONTEXT_FIELDS = {").last?
        .components(separatedBy: "} as const").first)
    let rows = table.matches(of: /(\w+): \['(\w+)'(?:, '(\w+)')?\]/)
    #expect(rows.count > 30)
    let none = Rules(
      DataPlot.Policy(
        ip: DataPlot.Policy.IPAddress.none, location: DataPlot.Policy.Location.none,
        page: DataPlot.Policy.Page.none, device: DataPlot.Policy.Device.none, screen: false,
        locale: false, campaign: false, session: false, technical: false))
    for row in rows {
      let (_, field, setting, level) = row.output
      let value = level.map { "\"\($0)\"" } ?? "true"
      let only = try JSONDecoder().decode(
        DataPlot.Policy.self, from: Data("{\"\(setting)\":\(value)}".utf8))
      var rules = none
      if let ip = only.ip { rules.ip = ip }
      if let location = only.location { rules.location = location }
      if let page = only.page { rules.page = page }
      if let device = only.device { rules.device = device }
      rules.screen = only.screen ?? false
      rules.locale = only.locale ?? false
      rules.campaign = only.campaign ?? false
      rules.session = only.session ?? false
      rules.technical = only.technical ?? false
      #expect(none.allows(String(field)) == false, "\(field) is not known")
      #expect(rules.allows(String(field)) == true, "\(field) needs something else")
    }
    #expect(Rules() == Rules(.balanced))
  }
}
