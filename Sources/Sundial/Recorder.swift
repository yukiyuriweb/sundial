import AppKit

enum BundleID {
    static let ghostty = "com.mitchellh.ghostty"
    static let fount = "local.fount"
    static let rejoin = "local.rejoin"
    static let markdownPreview = "doc.md-preview"
}

/// Every few seconds, notes which app is in front and what it shows, unless the screen is locked or asleep,
/// recording is paused, or there has been no keyboard or mouse input for a while.
@MainActor
final class Recorder: ObservableObject {
    static let interval: TimeInterval = 5
    /// Seconds without input after which you count as away
    static let idleLimit: TimeInterval = 180
    /// Longer for apps you mostly read in, where minutes can pass without input
    static let readingIdleLimit: TimeInterval = 600
    static let readingApps: Set<String> = [BundleID.fount, BundleID.rejoin, BundleID.markdownPreview]

    @Published var paused = UserDefaults.standard.bool(forKey: "paused") {
        didSet { UserDefaults.standard.set(paused, forKey: "paused") }
    }
    @Published var trackedApps: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "trackedApps") ?? []) {
        didSet { UserDefaults.standard.set(Array(trackedApps).sorted(), forKey: "trackedApps") }
    }
    var onTick: (() -> Void)?

    private let store: Store
    private var timer: Timer?
    private var locked = false
    private var screensAsleep = false
    private var sessionInactive = false
    private var scripts: [String: NSAppleScript] = [:]
    private var projectCache: [String: String?] = [:]

    init(store: Store) {
        self.store = store
        let center = NSWorkspace.shared.notificationCenter
        observe(center, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        observe(center, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        observe(center, NSWorkspace.willSleepNotification) { $0.screensAsleep = true }
        observe(center, NSWorkspace.didWakeNotification) { $0.screensAsleep = false }
        observe(center, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        observe(center, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }

        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = 1
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (Recorder) -> Void) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { change(self) } }
        }
    }

    private func tick() {
        defer { onTick?() }
        guard !paused, !locked, !screensAsleep, !sessionInactive,
              let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier else { return }
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        guard idle < (Self.readingApps.contains(bundle) ? Self.readingIdleLimit : Self.idleLimit) else { return }
        let activity = activity(of: app, bundle: bundle)
        let trackApp = activity.project == nil && trackedApps.contains(bundle)
        store.record(activity, at: Date(), interval: Self.interval, trackApp: trackApp)
    }

    // MARK: What the front app shows

    private func activity(of app: NSRunningApplication, bundle: String) -> Activity {
        let name = app.localizedName ?? bundle
        switch bundle {
        case Bundle.main.bundleIdentifier:
            return Activity(bundle: bundle, app: name, project: nil, detail: nil)
        case BundleID.ghostty:
            let script = """
                tell application id "\(BundleID.ghostty)"
                    with timeout of 2 seconds
                        return working directory of focused terminal of selected tab of front window
                    end timeout
                end tell
                """
            if let cwd = runScript(script), !cwd.isEmpty {
                return Activity(bundle: bundle, app: name, project: project(forPath: cwd), detail: abbreviated(cwd))
            }
        default:
            break
        }
        return Activity(bundle: bundle, app: name, project: nil, detail: nil)
    }

    private func runScript(_ source: String) -> String? {
        let script = scripts[source] ?? NSAppleScript(source: source)
        scripts[source] = script
        var error: NSDictionary?
        return script?.executeAndReturnError(&error).stringValue
    }

    // MARK: Projects

    /// Cached by directory, so files in the same folder share one lookup
    private func project(forPath path: String) -> String? {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        let dir = isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent
        if let cached = projectCache[dir] { return cached }
        let result = gitProject(forPath: dir)
        projectCache[dir] = result
        return result
    }
}
