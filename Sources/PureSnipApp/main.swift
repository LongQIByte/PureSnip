import AppKit

// Explicit AppKit entrypoint (LSUIElement menu bar app, zero SwiftUI/Storyboard overhead).
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    withExtendedLifetime(delegate) {
        app.delegate = delegate
        app.run()
    }
}
