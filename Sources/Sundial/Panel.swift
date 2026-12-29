import ServiceManagement
import SwiftUI

/// The menu bar panel: the overview for the last 7 or 30 days in glass cards, as in MemoryLens, laid out as a
/// grid so it fits without scrolling: figures across the top, project shares beside the trends, and the day
/// timeline across the bottom. It is no wider than half a small screen: the panel hangs from the menu bar item
/// and, where it doesn't fit to the right, grows to the left, and the system doesn't pull it back on screen. Clicking a project switches the panel to its breakdown by agent, app and file.
struct PanelView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var recorder: Recorder
    @AppStorage("overviewPeriod") private var periodRaw = Period.week.rawValue
    @AppStorage(showTodayInMenuBarKey) private var showTodayInMenuBar = false
    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var data: OverviewData?
    @State private var summaries: [ProjectSummary] = []
    @State private var appShares: [Share] = []
    @State private var rows: [DayRow] = []
    @State private var rowsDayRange: Range<Date>?
    private var usageEntry: UsageSummaryCache.Entry? { model.aiUsage[period.rawValue] }
    private var usage: UsageSummary? { usageEntry?.summary }
    @State private var usageKey: (period: Period, start: Date, revision: Int)?
    @State private var usageTask: Task<Void, Never>?
    @State private var switches: SwitchStats?
    /// Over the seven days before the shown one: half hours past this many switches are busier than usual
    @State private var usualHalfHour: Double?
    /// The median of those days' switches per hour
    @State private var usualRate: Double?
    @State private var palette: [String: Color] = [:]
    /// What the panel has opened, last on top: a project's id, or
    /// otherProjectsID for the list of projects the overview leaves out
    @State private var path: [String] = []
    private var selected: String? { path.last }

    /// Projects with no row of their own in the Projects card: past the first eight, and those only agents
    /// worked on, which have none of your own time
    private var otherProjects: [ProjectSummary] {
        let shown = Set(data?.shares.filter { !$0.muted }.map(\.id) ?? [])
        return summaries.filter { !shown.contains($0.id) }
    }
    @State private var contentHeight: CGFloat = 400
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    private var period: Period { Period(rawValue: periodRaw) == .month ? .month : .week }
    private var dayRange: Range<Date> { day..<Calendar.current.date(byAdding: .day, value: 1, to: day)! }
    /// Tall enough for everything, but never past the screen
    private var maxScrollHeight: CGFloat { (screenHeight ?? NSScreen.main?.visibleFrame.height ?? 800) - 120 }
    /// Wide enough to lay cards out comfortably without exceeding the screen
    private var panelWidth: CGFloat { min(920, max(700, (screenWidth ?? NSScreen.main?.visibleFrame.width ?? 1440) - 80)) }
    /// The size of the screen the panel opened on, which may not be the main one
    @State private var screenWidth: CGFloat?
    @State private var screenHeight: CGFloat?
    @State private var wasVisible = false

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                ScrollView {
                    VStack(spacing: 10) {
                        if selected == otherProjectsID {
                            OtherProjectsCard(projects: otherProjects, period: period) { path.append($0) } back: { path.removeLast() }
                        } else if selected == trackedAppsID {
                            TrackedAppsCard(recorder: recorder) { path.removeLast() }
                        } else if let selected, let project = summaries.first(where: { $0.id == selected }) {
                            ProjectCard(project: project, usage: usage?.byProject[project.id], period: period) { path.removeLast() }
                        } else {
                            if let usage, !usage.total.isEmpty {
                                HStack(alignment: .top, spacing: 10) {
                                    headerCard(compact: true)
                                    usageCard(usage)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            } else {
                                headerCard(compact: false)
                            }
                            UsageLimitsCard()
                            // With none of your own time, projects only agents worked on still open from here
                            if let data, data.shares.isEmpty, otherProjects.isEmpty {
                                if appShares.isEmpty {
                                    ContentUnavailableView("No Activity", systemImage: "sun.max",
                                                           description: Text(recorder.paused ? "Recording is paused." : "Time you spend on projects shows up here."))
                                        .card()
                                } else {
                                    appsCard(appShares)
                                }
                            } else if let data {
                                // Three columns side by side, stretched to the tallest one
                                HStack(alignment: .top, spacing: 10) {
                                    sharesCard(data)
                                    if !data.trends.isEmpty { trendsCard(data) }
                                    if !appShares.isEmpty { appsCard(appShares) }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            dayCard
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                // Scrolls only on a screen too short for the grid, and never shows a scroller over the cards
                .scrollIndicators(.never)
                .frame(height: min(contentHeight, maxScrollHeight))
                footer
            }
        }
        .padding(12)
        .frame(width: panelWidth)
        // onAppear and onDisappear don't come every time a menu bar panel opens and closes, so the panel
        // window's own visibility tells.
        .background(WindowVisibility { visible, width, height in
            model.panelOpen = visible
            // Only when the panel opens, not when it is seen again (after the display wakes, say): start from
            // today's overview
            if visible, !wasVisible {
                screenWidth = width
                screenHeight = height
                day = Calendar.current.startOfDay(for: Date())
                path = []
                openAtLogin = SMAppService.mainApp.status == .enabled
            }
            wasVisible = visible
        })
        .task(id: store.revision) { reload() }
        .onChange(of: periodRaw) { reload() }
        .onChange(of: day) { reload() }
        .onChange(of: recorder.trackedApps) { reload() }
    }

    private func reload() {
        let now = Date()
        let range = period.range(now: now)
        let spans = store.spans(in: range)
        data = overview(spans, period: period, now: now)
        summaries = summarize(spans, agents: store.agentSpans(in: range), in: range)
        appShares = store.appShares(in: range, bundles: recorder.trackedApps)
        let dayRange = self.dayRange
        let daySpans = store.spans(in: dayRange)
        rows = dayRows(daySpans, day: dayRange)
        rowsDayRange = dayRange
        let nextUsageKey = (period: period, start: range.lowerBound, revision: store.revision)
        if usageKey?.period != nextUsageKey.period || usageKey?.start != nextUsageKey.start || usageKey?.revision != nextUsageKey.revision {
            usageKey = nextUsageKey
            usageTask?.cancel()
            model.isRefreshingAIUsage = true
            let targetPeriod = period
            usageTask = Task {
                let result = await UsageAggregator.shared.summarize(in: range)
                if !Task.isCancelled {
                    model.storeUsage(result, for: targetPeriod)
                    model.isRefreshingAIUsage = false
                }
            }
        }
        let calendar = Calendar.current
        let previousDays = (1...7).map { n in
            calendar.date(byAdding: .day, value: -n, to: day)!..<calendar.date(byAdding: .day, value: 1 - n, to: day)!
        }
        let previous = store.spans(in: previousDays.last!.lowerBound..<day)
        switches = switching(daySpans, in: dayRange)
        usualHalfHour = usualSwitchesPerHalfHour(previous, days: previousDays)
        let rates = previousDays.compactMap { switching(previous, in: $0).perHour }.sorted()
        usualRate = rates.isEmpty ? nil : rates[rates.count / 2]
        // The period's projects first, by time, then any only the shown day has
        let keys = (data?.shares.filter { !$0.muted }.map(\.id) ?? []) + rows.map(\.id)
        var seen = Set<String>()
        palette = ProjectPalette.colors(for: keys.filter { seen.insert($0).inserted })
        // Drop what the new period doesn't have
        path = path.filter { id in
            if id == trackedAppsID { return true }
            return id == otherProjectsID ? !otherProjects.isEmpty : summaries.contains { $0.id == id }
        }
    }

    // MARK: Header

    private func headerCard(compact: Bool) -> some View {
        Group {
            if let data {
                if compact {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: 2), alignment: .leading, spacing: 10) {
                        figure("Total", formatDuration(data.total))
                        figure("Today", formatDuration(data.today))
                        figure("Daily Average", formatDuration(data.dailyAverage))
                        figure("Most Active Day",
                               data.busiest.map { $0.day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) } ?? "–",
                               detail: data.busiest.map { formatDuration($0.seconds) })
                    }
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        figure("Total", formatDuration(data.total))
                        figure("Today", formatDuration(data.today))
                        figure("Daily Average", formatDuration(data.dailyAverage))
                        figure("Most Active Day",
                               data.busiest.map { $0.day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) } ?? "–",
                               detail: data.busiest.map { formatDuration($0.seconds) })
                    }
                }
            }
        }
        .card(fill: compact)
    }

    private func figure(_ label: LocalizedStringKey, _ value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Projects

    /// Ranked horizontal bars on one baseline, largest first; a click opens the project
    private func sharesCard(_ data: OverviewData) -> some View {
        let longest = data.shares.map(\.seconds).max() ?? 1
        return VStack(alignment: .leading, spacing: 6) {
            Text("Projects").font(.headline)
            ForEach(data.shares) { share in
                // "Other Projects" opens the list of the projects in it
                HoverRow(enabled: true) { path.append(share.id) } content: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(share.name)
                                .foregroundStyle(share.muted ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(verbatim: "\(formatDuration(share.seconds)) · \(Int((share.seconds / max(data.total, 1) * 100).rounded()))%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        GeometryReader { geo in
                            UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3)
                                .fill(share.muted ? mutedColor : palette[share.id] ?? mutedColor)
                                .frame(width: max(2, geo.size.width * share.seconds / longest))
                                .frame(maxHeight: .infinity, alignment: .center)
                        }
                        .frame(height: 6)
                    }
                }
            }
            // Projects only agents worked on have no time of their own to fold into a row
            if !data.shares.contains(where: { $0.id == otherProjectsID }), !otherProjects.isEmpty {
                HoverRow(enabled: true) { path.append(otherProjectsID) } content: {
                    HStack(spacing: 6) {
                        Text("Other Projects")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text("^[\(otherProjects.count) project](inflect: true)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout)
        .card(fill: true)
    }

    // MARK: Trends

    /// One small chart per project on a shared scale, so they compare with each other as well as over time
    private func trendsCard(_ data: OverviewData) -> some View {
        let peak = data.trends.flatMap(\.daily).map(\.seconds).max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Text("Trends").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), alignment: .leading, spacing: 10) {
                ForEach(data.trends) { trend in
                    TrendCell(trend: trend, color: palette[trend.id] ?? mutedColor, peakHours: max(peak / 3600, 0.25), period: period)
                }
            }
        }
        .card(fill: true)
    }

    // MARK: Day

    private var dayCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { move(-1) } label: { Image(systemName: "chevron.left") }
                    .help("Previous Day")
                Text(day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())).font(.headline)
                Button { move(1) } label: { Image(systemName: "chevron.right") }
                    .help("Next Day")
                    .disabled(day >= Calendar.current.startOfDay(for: Date()))
                Spacer()
                if !rows.isEmpty {
                    Text(formatDuration(rows.reduce(0) { $0 + $1.seconds })).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .buttonStyle(.borderless)
            if let switches, !switches.visits.isEmpty {
                switchFigures(switches)
            }
            if rows.isEmpty {
                ContentUnavailableView("No activity on this day.", systemImage: "sun.horizon")
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                let shownDay = rowsDayRange ?? dayRange
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                    if let switches, !switches.switches.isEmpty {
                        let range = timelineRange(rows, day: shownDay)
                        GridRow {
                            Text("Switches")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(maxWidth: 130, alignment: .trailing)
                                .gridColumnAlignment(.trailing)
                            Text(switches.switches.count, format: .number)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                            SwitchStrip(bins: switchBins(switches.switches, in: range), range: range, usual: usualHalfHour)
                                .frame(height: 14)
                        }
                    }
                    ForEach(rows) { row in
                        GridRow {
                            Text(row.name)
                                .lineLimit(1)
                                // A long name mustn't squeeze the strips to nothing
                                .frame(maxWidth: 130, alignment: .trailing)
                                .gridColumnAlignment(.trailing)
                            Text(formatDuration(row.seconds))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                            DayStrip(blocks: row.blocks, day: timelineRange(rows, day: shownDay), color: palette[row.id] ?? mutedColor)
                                .frame(height: 14)
                        }
                    }
                    GridRow {
                        Color.clear.frame(width: 0, height: 0)
                        Color.clear.frame(width: 0, height: 0)
                        HourAxis(day: timelineRange(rows, day: shownDay))
                    }
                }
                .font(.callout)
            }
        }
        .card()
    }

    /// The day's switching: how often, how long each stay lasted, and how much was going straight back
    private func switchFigures(_ stats: SwitchStats) -> some View {
        HStack(alignment: .top, spacing: 20) {
            switchFigure("Switches", stats.perHour.map { String(localized: "\($0.formatted(.number.precision(.fractionLength(1)))) / hour") } ?? "–",
                         usual: usualRate.map { String(localized: "usually \($0.formatted(.number.precision(.fractionLength(1)))))") })
            switchFigure("Median Stay", stats.medianVisit.map {
                Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            } ?? "–")
            switchFigure("Back and Forth", stats.backAndForthShare.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–")
            Spacer()
        }
        .help("Switches between projects, with time outside any project left out. Frequent, short back-and-forth wears on attention.")
    }

    private func usageCard(_ usage: UsageSummary) -> some View {
        let total = usage.total
        let tools = usage.byTool.sorted { $0.value.totalTokens > $1.value.totalTokens }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("AI Usage").font(.headline)
                Spacer()
                if model.isRefreshingAIUsage {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing AI Usage")
                }
                if let updatedAt = usageEntry?.updatedAt {
                    Text("Received \(shortUsageTime(updatedAt, now: .now))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(Text("Received \(updatedAt.formatted(date: .abbreviated, time: .standard))"))
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: 3), alignment: .leading, spacing: 8) {
                figure("Tokens", formatTokens(total.totalTokens))
                figure("Input", formatTokens(total.inputTokens))
                figure("Cached", formatTokens(total.cachedTokens))
                figure("Output", formatTokens(total.outputTokens))
                figure("Prompts", total.prompts.formatted(.number))
                if total.prompts > 0 {
                    figure("Avg Length", total.avgPromptLength.formatted(.number))
                }
            }
            if !tools.isEmpty {
                HStack(spacing: 12) {
                    ForEach(tools, id: \.key) { tool, t in
                        Text("\(agentName(tool)): \(formatTokens(t.totalTokens)) (\(t.prompts.formatted(.number)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .card(fill: true)
    }

    private func appsCard(_ shares: [Share]) -> some View {
        let total = shares.reduce(0) { $0 + $1.seconds }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Apps").font(.headline)
                Spacer()
                Text(formatDuration(total)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            VStack(spacing: 6) {
                ForEach(shares) { app in
                    ShareRow(share: app, total: total) {
                        Image(nsImage: appIcon(app.bundle)).resizable().frame(width: 18, height: 18)
                    }
                }
            }
        }
        .card(fill: true)
    }

    private func switchFigure(_ label: LocalizedStringKey, _ value: String, usual: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value).font(.callout.weight(.semibold)).monospacedDigit()
                if let usual { Text(usual).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
        }
    }

    private func move(_ days: Int) {
        day = Calendar.current.date(byAdding: .day, value: days, to: day)!
    }

    // MARK: Footer

    /// The rarely used commands sit in one menu
    private var footer: some View {
        HStack {
            Picker("Period", selection: $periodRaw) {
                Text("7 Days").tag(Period.week.rawValue)
                Text("30 Days").tag(Period.month.rawValue)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if recorder.paused {
                Label("Recording Paused", systemImage: "pause.circle").foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button(recorder.paused ? "Resume Recording" : "Pause Recording") { recorder.paused.toggle() }
                Button("Tracked Apps…") {
                    if path.last != trackedAppsID { path.append(trackedAppsID) }
                }
                Toggle("Show Today's Total in Menu Bar", isOn: $showTodayInMenuBar)
                Toggle("Open at Login", isOn: Binding(
                    get: { openAtLogin },
                    set: { on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            NSAlert(error: error).runModal()
                        }
                        openAtLogin = SMAppService.mainApp.status == .enabled
                    }))
                Divider()
                Button("Quit Sundial") { NSApp.terminate(nil) }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .font(.callout)
        .buttonStyle(.glass)
    }
}

/// The projects without a row of their own in the overview, with your time and the agents' time on each
struct OtherProjectsCard: View {
    let projects: [ProjectSummary]
    let period: Period
    let open: (String) -> Void
    let back: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Back")
                Text("Other Projects").font(.headline)
                Spacer()
                Text(period.title).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(projects) { project in
                HoverRow(enabled: true) { open(project.id) } content: {
                    HStack {
                        Text(project.name).lineLimit(1)
                        Spacer()
                        if project.seconds > 0 {
                            Text(formatDuration(project.seconds)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        if project.agentSeconds > 0 {
                            Label(formatDuration(project.agentSeconds), systemImage: "sparkles")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .help("Time agents spent working")
                        }
                    }
                }
            }
        }
        .font(.callout)
        .card()
    }
}

private let trackedAppsID = "\u{0}trackedApps"

struct InstalledApp: Identifiable {
    let id: String
    let name: String
}

/// Lists installed apps so the user can choose which ones are tracked by app time, separate from projects.
struct TrackedAppsCard: View {
    @ObservedObject var recorder: Recorder
    let back: () -> Void
    @State private var apps: [InstalledApp] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Back")
                Text("Tracked Apps").font(.headline)
                Spacer()
            }
            Text("Selected apps are counted as app time, separately from projects.")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(spacing: 2) {
                ForEach(apps) { app in
                    Toggle(isOn: Binding(
                        get: { recorder.trackedApps.contains(app.id) },
                        set: { on in
                            if on { recorder.trackedApps.insert(app.id) } else { recorder.trackedApps.remove(app.id) }
                        })) {
                        HStack(spacing: 8) {
                            Image(nsImage: appIcon(app.id)).resizable().frame(width: 18, height: 18)
                            Text(app.name).lineLimit(1)
                            Spacer()
                        }
                    }
                    .toggleStyle(.checkbox)
                    .padding(.vertical, 2)
                }
            }
        }
        .font(.callout)
        .card()
        .onAppear { apps = loadApps() }
    }

    private func loadApps() -> [InstalledApp] {
        let fm = FileManager.default
        // Intentionally excludes /System/Applications to keep the list focused on user-installed apps.
        let dirs = [
            URL(fileURLWithPath: "/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
        var found: [String: String] = [:]
        let selfID = Bundle.main.bundleIdentifier
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { continue }
            for url in items where url.pathExtension == "app" {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != selfID else { continue }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                found[id] = name
            }
        }
        // Keep already-selected IDs visible even if the app was moved
        for id in recorder.trackedApps where found[id] == nil {
            found[id] = id
        }
        let selected = recorder.trackedApps
        return found.map { InstalledApp(id: $0.key, name: $0.value) }
            .sorted { (selected.contains($0.id) ? 0 : 1, $0.name.lowercased()) < (selected.contains($1.id) ? 0 : 1, $1.name.lowercased()) }
    }
}

/// The project's breakdown for the period in two columns, agents and apps beside files, folders and pages,
/// so it fits the panel without scrolling: glass cards scroll poorly.
struct ProjectCard: View {
    let project: ProjectSummary
    let usage: UsageTotals?
    let period: Period
    let back: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Back")
                Text(project.name).font(.headline)
                Spacer()
                Text(period.title).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    if !project.agents.isEmpty {
                        section("Agents", note: "From your prompt until the agent stops. Agents running side by side each count in full.") {
                            ForEach(project.agents) { agent in
                                ShareRow(share: agent, total: project.agentSeconds) {
                                    Image(systemName: "sparkles").frame(width: 18, height: 18)
                                }
                            }
                        }
                    }
                    if let usage, !usage.isEmpty {
                        section("AI Usage") {
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Tokens").font(.caption).foregroundStyle(.secondary)
                                    Text(formatTokens(usage.totalTokens)).font(.subheadline.weight(.semibold)).monospacedDigit()
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Input").font(.caption).foregroundStyle(.secondary)
                                    Text(formatTokens(usage.inputTokens)).font(.subheadline).monospacedDigit()
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Cached").font(.caption).foregroundStyle(.secondary)
                                    Text(formatTokens(usage.cachedTokens)).font(.subheadline).monospacedDigit()
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Output").font(.caption).foregroundStyle(.secondary)
                                    Text(formatTokens(usage.outputTokens)).font(.subheadline).monospacedDigit()
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Prompts").font(.caption).foregroundStyle(.secondary)
                                    Text(usage.prompts.formatted(.number)).font(.subheadline).monospacedDigit()
                                }
                            }
                        }
                    }
                    if !project.apps.isEmpty {
                        section("Apps") {
                            // Past eight, apps take only moments
                            ForEach(project.apps.prefix(8)) { app in
                                ShareRow(share: app, total: project.seconds) {
                                    Image(nsImage: appIcon(app.bundle)).resizable().frame(width: 18, height: 18)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                if !project.details.isEmpty {
                    section("Files, Folders and Pages") {
                        // The top ten tell where most of the time went; a panel is for a glance
                        ForEach(project.details.prefix(10)) { detail in
                            ShareRow(share: detail, total: project.seconds) {
                                Image(nsImage: appIcon(detail.bundle)).resizable().frame(width: 16, height: 16)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
        .font(.callout)
        .card()
    }

    private func section<Content: View>(_ title: LocalizedStringKey, note: LocalizedStringKey? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content()
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A row that highlights under the pointer and acts on a click, as the app rows in MemoryLens do
struct HoverRow<Content: View>: View {
    let enabled: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(enabled && hovering ? 0.08 : 0)))
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .onTapGesture { if enabled { action() } }
    }
}

extension View {
    /// A glass card, as in MemoryLens. `fill` stretches it to the height it is offered, so cards side by side
    /// end at the same height; elsewhere it stays off, since in the scroll view it would shrink a long card
    /// to the visible height and leave nothing to scroll.
    func card(fill: Bool = false) -> some View {
        padding(14)
            .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}

/// Reports whether the window holding it is on screen, from the window's occlusion state
struct WindowVisibility: NSViewRepresentable {
    /// Whether the window is visible, and the visible size of its screen
    let onChange: @MainActor (Bool, CGFloat?, CGFloat?) -> Void

    func makeNSView(context: Context) -> Tracker { Tracker(onChange: onChange) }
    func updateNSView(_ view: Tracker, context: Context) { view.onChange = onChange }

    final class Tracker: NSView {
        var onChange: @MainActor (Bool, CGFloat?, CGFloat?) -> Void
        private var observer: NSObjectProtocol?

        init(onChange: @escaping @MainActor (Bool, CGFloat?, CGFloat?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            // Taken out of its window counts as closed
            guard let window else { return report() }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                              object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            report()
        }

        /// Deferred, since this view joins its window in the middle of a SwiftUI update, when changing state
        /// isn't allowed
        private func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Use window.isVisible rather than occlusionState alone, so dismissing a Menu inside the panel
                // doesn't briefly report the panel as closed and reset navigation back to the overview.
                onChange(window?.isVisible == true, window?.screen?.visibleFrame.width, window?.screen?.visibleFrame.height)
            }
        }
    }
}
