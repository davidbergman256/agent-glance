import AgentGlanceCore
import AppKit

// Another copy already runs (it owns the hook socket): leave it be. A copy that is still
// quitting (a relaunch after an update) gets a few seconds to let go first.
var claimed = SingleInstance.claim()
for _ in 0..<30 where !claimed {
    usleep(100_000)
    claimed = SingleInstance.claim()
}
guard claimed else { exit(0) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)  // menu bar only: no Dock icon, no app switcher
    app.run()
}
