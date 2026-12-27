import Foundation

/// The events that wait to be sent, oldest first, and the file that keeps them.
struct Outbox {
  private(set) var events: [QueuedEvent] = []
  /// Undefined until it may be used.
  private var store: (any Store)?
  /// Lines in the file. More than there are events once some were dropped.
  private var lines = 0

  /// From now on unsent events survive a restart. Takes over those of the last run.
  mutating func open(_ store: any Store, atMost limit: Int) {
    self.store = store
    let kept = store.read(.queue)?.split(separator: UInt8(ascii: "\n")) ?? []
    lines = kept.count
    events = (kept.compactMap { QueuedEvent(json: Data($0)) } + events).suffix(limit)
    if lines != events.count { save() }
  }

  /// Returns how many old ones had to go to make room.
  mutating func add(_ event: QueuedEvent, atMost limit: Int) -> Int {
    events.append(event)
    let overflow = max(0, events.count - limit)
    events.removeFirst(overflow)
    store?.append(.queue, event.json + [UInt8(ascii: "\n")])
    lines += 1
    // While offline for long, dropping one must not mean writing all the others again.
    if lines > 2 * limit { save() }
    return overflow
  }

  mutating func remove(_ sent: some Collection<QueuedEvent>) {
    let ids = Set(sent.map(\.id))
    events.removeAll { ids.contains($0.id) }
    save()
  }

  /// Forgets everything, here and in the file.
  mutating func clear() {
    events = []
    save()
    store = nil
  }

  /// The oldest events that fit in one request.
  func nextBatch() -> ArraySlice<QueuedEvent> {
    var bytes = 32
    var count = 0
    for event in events.prefix(Limits.batchEvents) {
      bytes += event.json.count + Limits.overheadBytes
      if count > 0 && bytes > Limits.bodyBytes { break }
      count += 1
    }
    return events.prefix(count)
  }

  private mutating func save() {
    lines = events.count
    guard !events.isEmpty else {
      store?.remove(.queue)
      return
    }
    store?.write(.queue, Data(events.flatMap { $0.json + [UInt8(ascii: "\n")] }))
  }
}
