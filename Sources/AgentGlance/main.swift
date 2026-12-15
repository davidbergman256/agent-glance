import AgentGlanceCore
import AppKit

// Another copy already runs (it owns the hook socket): leave it be. A copy that is still
// quitting (a relaunch after an update) gets a few seconds to let go first.
var claimed = SingleInstance.claim()
for _ in 0..<30 where !claimed {
    usleep(100_000)
    claimed = SingleInstance.claim()
}
guard claimed else {
    // Tell the running copy, so it shows its panel (and says so if this copy is another build)
    // instead of the open appearing to do nothing.
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(SecondLaunch.notificationName), object: Bundle.main.bundlePath,
        userInfo: [SecondLaunch.versionKey: version], deliverImmediately: true)
    exit(0)
}

MainActor.assumeIsolated {
    // Preferences from an older version are brought up to date before anything reads them.
    AppSettings.migrate()
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)  // menu bar only: no Dock icon, no app switcher
    app.run()
}
