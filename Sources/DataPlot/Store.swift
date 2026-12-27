import Foundation

/// Where the anonymous ID, the person's choice and unsent events are kept. It never throws:
/// storage that fails behaves like empty storage.
protocol Store: Sendable {
  func read(_ key: StoreKey) -> Data?
  func write(_ key: StoreKey, _ data: Data)
  func append(_ key: StoreKey, _ data: Data)
  func remove(_ key: StoreKey)
}

enum StoreKey: String {
  case identity, session, consent, optOut = "opt_out", queue
}

extension Store {
  func value<Value: Decodable>(_ key: StoreKey) -> Value? {
    read(key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
  }
  func set(_ key: StoreKey, to value: some Encodable) {
    if let data = try? JSONEncoder().encode(value) { write(key, data) }
  }
}

final class MemoryStore: Store {
  private let items = Locked<[StoreKey: Data]>([:])

  func read(_ key: StoreKey) -> Data? { items.withLock { $0[key] } }
  func write(_ key: StoreKey, _ data: Data) { items.withLock { $0[key] = data } }
  func append(_ key: StoreKey, _ data: Data) {
    items.withLock { $0[key, default: Data()].append(data) }
  }
  func remove(_ key: StoreKey) { items.withLock { $0[key] = nil } }
}

/// A folder of small files. Not in `UserDefaults`, which is read whole when an app starts.
struct FileStore: Store {
  let folder: URL

  /// Nil if there is nowhere to keep anything.
  init?(name: String) {
    #if os(tvOS)
      // An Apple TV only lets apps write to the caches.
      let place = FileManager.SearchPathDirectory.cachesDirectory
    #else
      let place = FileManager.SearchPathDirectory.applicationSupportDirectory
    #endif
    guard var folder = FileManager.default.urls(for: place, in: .userDomainMask).first else {
      return nil
    }
    #if os(macOS)
      // Apps without a sandbox all share this place.
      let app = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
      folder.appendPathComponent(app, isDirectory: true)
    #endif
    let safe = name.map { $0.isLetter || $0.isNumber ? $0 : "-" }
    folder.appendPathComponent("DataPlot/\(String(safe))", isDirectory: true)
    self.init(folder: folder)
  }

  init(folder: URL) { self.folder = folder }

  func read(_ key: StoreKey) -> Data? { try? Data(contentsOf: file(key)) }

  func write(_ key: StoreKey, _ data: Data) {
    makeFolder()
    try? data.write(to: file(key), options: Self.options)
  }

  func append(_ key: StoreKey, _ data: Data) {
    guard let handle = try? FileHandle(forWritingTo: file(key)) else { return write(key, data) }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data)
  }

  func remove(_ key: StoreKey) { try? FileManager.default.removeItem(at: file(key)) }

  #if os(macOS)
    private static let options: Data.WritingOptions = .atomic
  #else
    // Readable in the background while the device is locked.
    private static let options: Data.WritingOptions = [
      .atomic, .completeFileProtectionUntilFirstUserAuthentication,
    ]
  #endif

  private func file(_ key: StoreKey) -> URL { folder.appendingPathComponent(key.rawValue) }

  private func makeFolder() {
    guard !FileManager.default.fileExists(atPath: folder.path) else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // An anonymous ID is for one device: it must not follow a backup to the next.
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var folder = folder
    try? folder.setResourceValues(values)
  }
}

/// A value that several threads may use. `Mutex` needs iOS 18.
final class Locked<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) { self.value = value }

  func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }
}
