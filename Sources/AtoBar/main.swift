#if os(macOS)
import AppKit

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AtoBarAppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#else
print("AtoBar UI requires macOS.")
#endif
