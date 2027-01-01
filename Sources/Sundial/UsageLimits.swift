import AppKit
import Darwin
import Foundation
import SwiftUI

struct UsageWindow: Codable, Sendable {
    let remainingPercent: Double
    let resetsAt: Date?

    init?(usedPercent: Double?, resetEpoch: Double?) {
        guard let usedPercent, usedPercent.isFinite, (0...100).contains(usedPercent) else { return nil }
        remainingPercent = 100 - usedPercent
        resetsAt = resetEpoch.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }

    init?(remainingFraction: Double?, resetsAt: Date?) {
        guard let remainingFraction, remainingFraction.isFinite, (0...1).contains(remainingFraction) else { return nil }
        remainingPercent = remainingFraction * 100
        self.resetsAt = resetsAt.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }

    func isCurrent(at date: Date) -> Bool {
        resetsAt.map { $0 > date } ?? true
    }
}

struct UsageSnapshot: Codable, Sendable {
    let fiveHour: UsageWindow?
    let weekly: UsageWindow?
    let receivedAt: Date

    init?(fiveHour: UsageWindow?, weekly: UsageWindow?, receivedAt: Date = .now) {
        guard fiveHour != nil || weekly != nil else { return nil }
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.receivedAt = receivedAt
    }
}

enum ClaudeUsage {
    private struct StatusLine: Decodable {
        struct Limits: Decodable {
            struct Window: Decodable {
                let used_percentage: Double?
                let resets_at: Double?

                var usage: UsageWindow? { UsageWindow(usedPercent: used_percentage, resetEpoch: resets_at) }
            }

            let five_hour: Window?
            let seven_day: Window?
        }

        let rate_limits: Limits?
    }

    static let cache = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Caches/local.sundial/claude-usage.json")

    static func load(from file: URL = cache) -> UsageSnapshot? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(UsageSnapshot.self, from: data)
    }

    static func record(_ input: Data, to file: URL = cache) throws {
        let limits = try JSONDecoder().decode(StatusLine.self, from: input).rate_limits
        guard let snapshot = UsageSnapshot(fiveHour: limits?.five_hour?.usage, weekly: limits?.seven_day?.usage) else { return }
        try save(snapshot, to: file)
    }

    static func save(_ snapshot: UsageSnapshot, to file: URL = cache) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
    }

    // MARK: Asking the CLI

    /// One line of the CLI's stream-json output; only the answer to get_usage has limits
    private struct Reply: Decodable {
        struct Outer: Decodable {
            struct Inner: Decodable {
                struct Limits: Decodable {
                    struct Window: Decodable {
                        let utilization: Double?
                        let resets_at: String?

                        var usage: UsageWindow? {
                            UsageWindow(usedPercent: utilization, resetEpoch: parseResetTime(resets_at)?.timeIntervalSince1970)
                        }
                    }

                    let five_hour: Window?
                    let seven_day: Window?
                }

                let rate_limits: Limits?
            }

            let response: Inner?
        }

        let type: String
        let response: Outer?
    }

    static func parseReply(_ data: Data) -> UsageSnapshot? {
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(line)), reply.type == "control_response",
                  let limits = reply.response?.response?.rate_limits else { continue }
            return UsageSnapshot(fiveHour: limits.five_hour?.usage, weekly: limits.seven_day?.usage)
        }
        return nil
    }

    /// Asks Claude Code for the limits, without a model call. Only terminal sessions run the status line, so
    /// this is what keeps the card current while you work in the Claude desktop app. Safe mode keeps hooks
    /// (Sundial's own among them) and MCP servers from starting. Returns nil when the limits can't be had,
    /// such as when the server has been asked too often.
    static func fetch(timeout: TimeInterval = 20) -> UsageSnapshot? {
        let request = #"{"type":"control_request","request_id":"sundial","request":{"subtype":"get_usage"}}"# + "\n"
        return runTool("claude", ["-p", "--safe-mode", "--no-session-persistence", "--verbose",
                                  "--input-format", "stream-json", "--output-format", "stream-json"],
                       input: Data(request.utf8), timeout: timeout).flatMap(parseReply)
    }
}

struct AntigravityUsageSnapshot: Sendable {
    let gemini: UsageSnapshot?
    let claude: UsageSnapshot?
    let receivedAt: Date

    init?(gemini: UsageSnapshot?, claude: UsageSnapshot?, receivedAt: Date = .now) {
        guard gemini != nil || claude != nil else { return nil }
        self.gemini = gemini
        self.claude = claude
        self.receivedAt = receivedAt
    }
}

enum AntigravityUsage {
    private struct Response: Decodable {
        struct Command: Decodable {
            struct Payload: Decodable {
                struct Group: Decodable {
                    struct Bucket: Decodable {
                        let id: String?
                        let window: String?
                        let remaining_fraction: Double?
                        let reset_time: String?

                        var usage: UsageWindow? {
                            UsageWindow(remainingFraction: remaining_fraction, resetsAt: parseResetTime(reset_time))
                        }
                    }

                    let name: String?
                    let buckets: [Bucket]?

                    var isGemini: Bool {
                        if buckets?.contains(where: { $0.id?.hasPrefix("gemini-") == true }) == true {
                            return true
                        }
                        return name?.localizedCaseInsensitiveContains("gemini") == true
                    }

                    var isClaude: Bool {
                        if buckets?.contains(where: { $0.id?.hasPrefix("3p-") == true }) == true {
                            return true
                        }
                        return name?.localizedCaseInsensitiveContains("claude") == true
                    }

                    func snapshot(fiveHourID: String, weeklyID: String) -> UsageSnapshot? {
                        UsageSnapshot(
                            fiveHour: usage(window: "5h", id: fiveHourID),
                            weekly: usage(window: "weekly", id: weeklyID)
                        )
                    }

                    func usage(window target: String, id targetID: String) -> UsageWindow? {
                        buckets?.first { $0.window == target || $0.id == targetID }?.usage
                    }
                }

                let groups: [Group]?
            }

            let data: Payload?
        }

        let status: String?
        let command: Command?

        var snapshot: AntigravityUsageSnapshot? {
            if let status, status != "SUCCESS" { return nil }
            let groups = command?.data?.groups ?? []
            let gemini = groups.first(where: \.isGemini)?.snapshot(fiveHourID: "gemini-5h", weeklyID: "gemini-weekly")
            let claude = groups.first(where: \.isClaude)?.snapshot(fiveHourID: "3p-5h", weeklyID: "3p-weekly")
            return AntigravityUsageSnapshot(gemini: gemini, claude: claude)
        }
    }

    static func parse(_ data: Data) -> AntigravityUsageSnapshot? {
        let decoder = JSONDecoder()
        if let snapshot = try? decoder.decode(Response.self, from: data).snapshot {
            return snapshot
        }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where !line.isEmpty {
            if let snapshot = try? decoder.decode(Response.self, from: Data(line)).snapshot {
                return snapshot
            }
        }
        return nil
    }

    static func load(timeout: TimeInterval = 15) -> AntigravityUsageSnapshot? {
        runTool("agy", ["usage", "--json"], timeout: timeout).flatMap(parse)
    }
}

/// Runs a command line tool and returns its output, or nil if it fails or takes too long. A login shell finds
/// it on the terminal PATH, preferring ~/.local/bin where agy and claude install updates.
private func runTool(_ name: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-lc", "export PATH=\"$HOME/.local/bin:$PATH\"; exec \"$0\" \"$@\"", name] + arguments
    let output = Pipe()
    let inputPipe = input.map { _ in Pipe() }
    process.standardInput = inputPipe ?? FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let reader = output.fileHandleForReading

    do {
        try process.run()
        if let input, let inputPipe {
            // A tool that is missing or quits early closes its end: get an error for that, not a fatal SIGPIPE
            let writer = inputPipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        defer {
            try? reader.close()
            if process.isRunning {
                process.terminate()
                let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
                while process.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline {
                    usleep(10_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        guard let data = readOutput(reader: reader, deadline: deadline) else { return nil }
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            usleep(10_000)
        }
        guard !process.isRunning, process.terminationStatus == 0 else { return nil }
        return data
    } catch {
        return nil
    }
}

private func readOutput(reader: FileHandle, deadline: TimeInterval) -> Data? {
    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 8192)
    while true {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { return nil }
        let count = chunk.withUnsafeMutableBytes { read(reader.fileDescriptor, $0.baseAddress, $0.count) }
        if count < 0 && errno == EINTR { continue }
        if count == 0 { return data }
        guard count > 0 else { return nil }
        data.append(contentsOf: chunk.prefix(count))
        guard data.count <= 1_048_576 else { return nil }
    }
}

private func parseResetTime(_ value: String?) -> Date? {
    guard let value, !value.isEmpty else { return nil }
    let date = (try? Date(value, strategy: .iso8601))
        ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    guard let date, date.timeIntervalSince1970 > 0 else { return nil }
    return date
}

struct UsageLimitsCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Usage Limits")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if model.isRefreshingUsageLimits {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing Usage")
                }
                Button {
                    model.reloadUsageLimits()
                } label: {
                    Label("Refresh Usage", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(model.isRefreshingUsageLimits)
                .help("Refresh Usage")
            }

            TimelineView(.periodic(from: .now, by: 15)) { context in
                VStack(alignment: .leading, spacing: 12) {
                    claudeSection(now: context.date)
                    Divider()
                    antigravitySection(now: context.date)
                }
            }
        }
        .card(fill: true)
    }

    private func claudeSection(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                toolBadge(symbol: "asterisk", color: .orange)
                Text("Claude Code")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let receivedAt = model.claudeUsage?.receivedAt {
                    Text("Received \(shortUsageTime(receivedAt, now: now))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(Text("Received \(receivedAt.formatted(date: .abbreviated, time: .standard))"))
                }
                if let executable = Bundle.main.executableURL {
                    Menu {
                        Button("Copy Claude Code Usage Command") {
                            copyToPasteboard("\(shellQuote(executable.path)) --record-claude-usage")
                        }
                        Button("Copy Claude Code Usage Pipe") {
                            copyToPasteboard("\(shellQuote(executable.path)) --record-claude-usage --passthrough | ")
                        }
                    } label: {
                        Label("Claude Code Setup", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Claude Code Setup")
                }
            }
            // Half the width, so its rings sit right above Antigravity's first pair
            HStack(alignment: .top, spacing: 12) {
                UsageRingPair(snapshot: model.claudeUsage, color: .orange, now: now)
                Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func antigravitySection(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                toolBadge(symbol: "arrow.up", color: .blue)
                Text("Antigravity")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let receivedAt = model.antigravityUsage?.receivedAt {
                    Text("Received \(shortUsageTime(receivedAt, now: now))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(Text("Received \(receivedAt.formatted(date: .abbreviated, time: .standard))"))
                }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Gemini")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    UsageRingPair(snapshot: model.antigravityUsage?.gemini, color: .blue, now: now)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Claude")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    UsageRingPair(snapshot: model.antigravityUsage?.claude, color: .orange, now: now)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func toolBadge(symbol: String, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct UsageRingPair: View {
    let snapshot: UsageSnapshot?
    let color: Color
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            UsageRing(period: "5h", label: "5h left", usage: snapshot?.fiveHour, color: color, now: now)
            UsageRing(period: "wk", label: "Weekly left", usage: snapshot?.weekly, color: color, now: now)
        }
    }
}

private struct UsageRing: View {
    let period: String
    let label: LocalizedStringKey
    let usage: UsageWindow?
    let color: Color
    let now: Date

    var body: some View {
        let current = usage.flatMap { $0.isCurrent(at: now) ? $0 : nil }
        let remaining = current.map { min(max($0.remainingPercent / 100, 0), 1) }
        let percent = remaining.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"

        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(.quaternary, lineWidth: 5)
                if let remaining, remaining > 0 {
                    Circle()
                        .trim(from: 0, to: remaining)
                        .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(verbatim: percent)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .accessibilityLabel(Text(label))
                    .accessibilityValue(Text(verbatim: percent))
            }
            .frame(width: 50, height: 50)

            VStack(spacing: 1) {
                Text(verbatim: period)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                if let reset = current?.resetsAt {
                    let time = shortUsageTime(reset, now: now)
                    Label(time, systemImage: "arrow.clockwise")
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel(Text("Resets \(time)"))
                        .help(Text("Resets \(reset.formatted(date: .abbreviated, time: .standard))"))
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

func shortUsageTime(_ date: Date, now: Date) -> String {
    if Calendar.current.isDate(date, inSameDayAs: now) {
        return date.formatted(date: .omitted, time: .shortened)
    }
    return date.formatted(.dateTime.month(.defaultDigits).day().hour().minute())
}

private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
