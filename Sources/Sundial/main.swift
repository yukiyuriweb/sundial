import AppKit
import ServiceManagement
import SwiftUI

/// Owns the store and the recorder for the life of the app, and keeps today's total for the menu bar
@MainActor
final class AppModel: ObservableObject {
    let store = Store()
    let recorder: Recorder
    @Published private(set) var today = ""
    @Published private(set) var claudeUsage: UsageSnapshot?
    @Published private(set) var antigravityUsage: AntigravityUsageSnapshot?
    @Published private(set) var isRefreshingUsageLimits = false
    @Published private(set) var aiUsage: [String: UsageSummaryCache.Entry] = [:]
    @Published var isRefreshingAIUsage = false
    private var claudeAskedAt: Date?
    /// Views reload only while the panel is open
    var panelOpen = false {
        didSet {
            if panelOpen {
                store.noteChanges()
                if !oldValue { reloadUsageLimits(onOpen: true) }
            }
        }
    }

    init() {
        recorder = Recorder(store: store)
        recorder.onTick = { [weak self] in
            guard let self else { return }
            if panelOpen {
                store.noteChangesIfAny()
                showClaudeUsage()
            }
            showToday()
        }
        showToday()
        claudeUsage = ClaudeUsage.load()
        aiUsage = UsageSummaryCache.load()
        registerAtLoginOnce()
    }

    func storeUsage(_ summary: UsageSummary, for period: Period) {
        let entry = UsageSummaryCache.Entry(summary: summary, updatedAt: .now)
        aiUsage[period.rawValue] = entry
        UsageSummaryCache.save(aiUsage)
    }

    /// On opening the panel, Claude Code is asked at most every five minutes, since the server refuses
    /// frequent requests; the Refresh button always asks
    func reloadUsageLimits(onOpen: Bool = false) {
        showClaudeUsage()
        guard !isRefreshingUsageLimits else { return }
        isRefreshingUsageLimits = true
        let askClaude = !onOpen || claudeAskedAt.map { Date.now.timeIntervalSince($0) >= 300 } ?? true
        if askClaude { claudeAskedAt = .now }
        Task {
            // Each shows as soon as it arrives, so a slow tool doesn't hold up the other
            async let claude: Void = refreshClaudeUsage(asking: askClaude)
            async let antigravity: Void = refreshAntigravityUsage()
            _ = await (claude, antigravity)
            isRefreshingUsageLimits = false
        }
    }

    private func refreshClaudeUsage(asking: Bool) async {
        guard asking, let snapshot = await Task.detached(priority: .utility, operation: { ClaudeUsage.fetch() }).value else { return }
        try? ClaudeUsage.save(snapshot)
        claudeUsage = snapshot
    }

    private func refreshAntigravityUsage() async {
        guard let snapshot = await Task.detached(priority: .utility, operation: { AntigravityUsage.load() }).value else { return }
        antigravityUsage = snapshot
    }

    /// Shows what the status line last recorded, in another process
    private func showClaudeUsage() {
        let snapshot = ClaudeUsage.load()
        // Assigned only on change, since every assignment redraws the panel
        if let snapshot, snapshot.receivedAt != claudeUsage?.receivedAt { claudeUsage = snapshot }
    }

    /// Today's total as hours and minutes
    private func showToday() {
        let seconds = Int(store.totalSeconds(in: Period.today.range()))
        let text = String(format: "%d:%02d", seconds / 3600, seconds / 60 % 60)
        // Assigned only on change, since every assignment redraws the menu bar label and the panel
        if text != today { today = text }
    }

    /// Registers once; after that the panel's Open at Login toggle is the user's choice.
    private func registerAtLoginOnce() {
        let key = "registeredOpenAtLogin"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            NSLog("Sundial couldn't register to open at login: %@", error.localizedDescription)
        }
    }
}

/// Sundial lives in the menu bar only: its item shows an icon, and today's total if you choose, and clicking it opens a panel with the
/// overview, as MemoryLens does. A panel needs no activation, so it always opens in front.
struct SundialApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.recorder)
        } label: {
            MenuBarLabel(model: model, recorder: model.recorder)
        }
        .menuBarExtraStyle(.window)
    }
}

/// With no Dock icon or menus, the menu bar item is the only way in. Where it can't be seen (no room beside the
/// notch, or turned off in System Settings), opening Sundial again from the Finder or Spotlight says where it
/// is and offers to quit.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Sundial is running in the menu bar")
        alert.informativeText = String(localized: "Click its icon in the menu bar to see the overview. If you can't see it, the menu bar may have no room for it, or it may be turned off in System Settings › Menu Bar.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Quit Sundial"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { NSApp.terminate(nil) }
        return false
    }
}

/// Whether the menu bar item shows today's total beside its icon
let showTodayInMenuBarKey = "showTodayInMenuBar"

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var recorder: Recorder
    /// Off by default: the icon alone keeps a crowded menu bar short
    @AppStorage(showTodayInMenuBarKey) private var showToday = false

    var body: some View {
        Image(systemName: recorder.paused ? "pause.circle" : "sun.max")
        if showToday {
            Text(model.today)
        }
    }
}

// CLI modes: never start the app from here.
if CommandLine.arguments.dropFirst().first == "--record-claude-usage" {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    try? ClaudeUsage.record(input)
    if CommandLine.arguments.dropFirst(2).first == "--passthrough" {
        try? FileHandle.standardOutput.write(contentsOf: input)
    }
    exit(0)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "agent" {
    if CommandLine.arguments.count >= 3 {
        runAgentHook(tool: CommandLine.arguments[2])
    } else {
        print("{}")
    }
    exit(0)
}

SundialApp.main()
