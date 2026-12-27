#if canImport(SwiftUI)
  import SwiftUI

  extension View {
    /// Records `screen_viewed` each time this appears.
    public func dataPlotScreen(_ name: String, _ properties: [String: Any] = [:]) -> some View {
      onAppear { DataPlot.screen(name, properties) }
    }
  }
#endif
