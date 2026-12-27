import Foundation

#if canImport(UIKit)
  import UIKit
#endif
#if canImport(AppKit)
  import AppKit
#endif
#if canImport(WatchKit)
  import WatchKit
#endif

/// What an Apple device can tell without asking for permission. Only read once the policy is known
/// and the person has agreed if they have to, and then only kept as far as the policy allows.
enum Device {
  static let platform = {
    #if os(iOS)
      "ios"
    #elseif os(macOS)
      "macos"
    #elseif os(tvOS)
      "tvos"
    #elseif os(watchOS)
      "watchos"
    #elseif os(visionOS)
      "visionos"
    #else
      "apple"
    #endif
  }()

  @MainActor static func facts() -> [String: JSON] {
    let process = ProcessInfo.processInfo
    let version = process.operatingSystemVersion
    let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
    var facts: [String: JSON] = [
      "device_brand": "Apple",
      "os_version": .string("\(version.majorVersion).\(version.minorVersion)\(patch)"),
      "timezone": .string(TimeZone.current.identifier),
      "cpu_cores": .int(Int64(process.processorCount)),
      "memory_gb": .int(Int64((Double(process.physicalMemory) / 1_073_741_824).rounded())),
    ]
    facts["device_model"] = model.map(JSON.string)
    facts["language"] = Locale.preferredLanguages.first.map(JSON.string)
    // About the app and not the person, so no policy has to allow it.
    let app = Bundle.main.infoDictionary
    facts["app_version"] = (app?["CFBundleShortVersionString"] as? String).map(JSON.string)
    facts["app_build"] = (app?["CFBundleVersion"] as? String).map(JSON.string)
    facts.merge(system) { $1 }
    return facts
  }

  @MainActor private static var system: [String: JSON] {
    #if os(macOS)
      var facts: [String: JSON] = ["device_type": "desktop", "os_name": "macOS", "touch": false]
      if let screen = NSScreen.main {
        facts.merge(size(screen.frame.size, scale: screen.backingScaleFactor)) { $1 }
      }
      let isDark =
        NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      facts["color_scheme"] = isDark ? "dark" : "light"
      return facts
    #elseif os(watchOS)
      let device = WKInterfaceDevice.current()
      return size(device.screenBounds.size, scale: device.screenScale)
        .merging(["device_type": "watch", "os_name": "watchOS", "touch": true]) { $1 }
    #elseif os(visionOS)
      return ["device_type": "headset", "os_name": "visionOS", "touch": false]
    #else
      let screen = UIScreen.main
      var facts = size(screen.bounds.size, scale: screen.scale)
      facts["color_scheme"] = screen.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
      #if os(tvOS)
        facts.merge(["device_type": "tv", "os_name": "tvOS", "touch": false]) { $1 }
      #else
        let process = ProcessInfo.processInfo
        if process.isiOSAppOnMac || process.isMacCatalystApp {
          facts.merge(["device_type": "desktop", "os_name": "macOS", "touch": false]) { $1 }
        } else if UIDevice.current.userInterfaceIdiom == .pad {
          facts.merge(["device_type": "tablet", "os_name": "iPadOS", "touch": true]) { $1 }
        } else {
          facts.merge(["device_type": "phone", "os_name": "iOS", "touch": true]) { $1 }
        }
      #endif
      return facts
    #endif
  }

  private static func size(_ size: CGSize, scale: CGFloat) -> [String: JSON] {
    [
      "screen_width": .int(Int64(size.width.rounded())),
      "screen_height": .int(Int64(size.height.rounded())),
      "pixel_ratio": .double(Double(scale)),
    ]
  }

  /// Such as `iPhone18,1`: Apple gives apps no nicer name.
  private static let model: String? = {
    #if targetEnvironment(simulator)
      return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
    #else
      #if os(macOS)
        let name = "hw.model"
      #else
        let name = "hw.machine"
      #endif
      var length = 0
      guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 1 else { return nil }
      var bytes = [UInt8](repeating: 0, count: length)
      guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return nil }
      return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    #endif
  }()
}

/// Sends what is waiting when the app goes away: the system may stop it at any moment after that.
final class Lifecycle: Sendable {
  private let observers: Locked<[any NSObjectProtocol]>

  init(onLeave: @escaping @Sendable () async -> Void, onReturn: @escaping @Sendable () -> Void) {
    #if os(macOS)
      let leave = NSApplication.didResignActiveNotification
      let comeBack = NSApplication.didBecomeActiveNotification
    #elseif os(watchOS)
      let leave = WKApplication.didEnterBackgroundNotification
      let comeBack = WKApplication.didBecomeActiveNotification
    #else
      let leave = UIApplication.didEnterBackgroundNotification
      let comeBack = UIApplication.didBecomeActiveNotification
    #endif
    let center = NotificationCenter.default
    observers = Locked([
      center.addObserver(forName: leave, object: nil, queue: nil) { _ in Self.finish(onLeave) },
      center.addObserver(forName: comeBack, object: nil, queue: nil) { _ in onReturn() },
    ])
  }

  deinit {
    observers.withLock { $0.forEach(NotificationCenter.default.removeObserver) }
  }

  /// Asks the system for the time it takes.
  private static func finish(_ work: @escaping @Sendable () async -> Void) {
    #if os(macOS)
      Task { await work() }
    #else
      // Unlike `beginBackgroundTask`, this may be used in app extensions.
      let isDone = DispatchSemaphore(value: 0)
      ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending analytics") {
        isExpired in
        // The second time, to say that the time is up: the first must let go.
        guard !isExpired else {
          isDone.signal()
          return
        }
        Task {
          await work()
          isDone.signal()
        }
        isDone.wait()
      }
    #endif
  }
}
