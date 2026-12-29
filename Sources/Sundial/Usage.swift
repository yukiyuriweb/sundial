import Foundation
import SQLite3

/// Token and prompt counts read from local coding agent session logs.
struct UsageTotals: Codable, Sendable, Equatable {
    var inputTokens: Int64 = 0
    var cachedTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var prompts: Int = 0
    var promptChars: Int = 0

    var totalTokens: Int64 { inputTokens + cachedTokens + outputTokens }
    var avgPromptLength: Int { prompts > 0 ? promptChars / prompts : 0 }
    var isEmpty: Bool { totalTokens == 0 && prompts == 0 }

    mutating func add(_ other: UsageTotals) {
        inputTokens += other.inputTokens
        cachedTokens += other.cachedTokens
        outputTokens += other.outputTokens
        prompts += other.prompts
        promptChars += other.promptChars
    }
}

struct UsageSummary: Codable, Sendable, Equatable {
    var total = UsageTotals()
    var byTool: [String: UsageTotals] = [:]
    var byProject: [String: UsageTotals] = [:]

    mutating func add(tool: String, project: String?, _ usage: UsageTotals) {
        guard !usage.isEmpty else { return }
        total.add(usage)
        byTool[tool, default: UsageTotals()].add(usage)
        if let project {
            byProject[project.lowercased(), default: UsageTotals()].add(usage)
        }
    }
}

struct UsageEvent: Sendable {
    let timestamp: Date
    let tool: String
    let project: String?
    let inputTokens: Int64
    let cachedTokens: Int64
    let outputTokens: Int64
    let isPrompt: Bool
    let promptChars: Int
}

/// Reads token and prompt usage from Claude Code and Antigravity CLI local logs.
/// Nothing is sent anywhere; parsed file results are cached by modification time and size.
actor UsageAggregator {
    static let shared = UsageAggregator()

    private struct CacheEntry {
        let modified: Date
        let size: UInt64
        let events: [UsageEvent]
    }

    private var cache: [String: CacheEntry] = [:]
    private var projectCache: [String: String?] = [:]
    private let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func summarize(in range: Range<Date>) -> UsageSummary {
        var summary = UsageSummary()
        var activePaths: Set<String> = []
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        // Claude Code: ~/.claude/projects/*/*.jsonl
        let claudeRoot = home.appendingPathComponent(".claude/projects")
        if let projects = try? fm.contentsOfDirectory(at: claudeRoot, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
            for dir in projects {
                guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles) else { continue }
                for file in files where file.pathExtension == "jsonl" {
                    let events = loadEvents(url: file, rangeStart: range.lowerBound, activePaths: &activePaths) { self.parseClaudeFile(at: file) }
                    for e in events where range.contains(e.timestamp) {
                        summary.add(tool: e.tool, project: e.project, UsageTotals(
                            inputTokens: e.inputTokens,
                            cachedTokens: e.cachedTokens,
                            outputTokens: e.outputTokens,
                            prompts: e.isPrompt ? 1 : 0,
                            promptChars: e.promptChars
                        ))
                    }
                }
            }
        }

        // Antigravity CLI: ~/.gemini/antigravity-cli/brain/*/.system_generated/logs/transcript.jsonl
        let antigravitySessions = loadAntigravityProjects()
        let agRoot = home.appendingPathComponent(".gemini/antigravity-cli/brain")
        if let convs = try? fm.contentsOfDirectory(at: agRoot, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
            for dir in convs {
                let sessionId = dir.lastPathComponent
                let file = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                guard fm.fileExists(atPath: file.path) else { continue }
                let project = antigravitySessions[sessionId]
                let events = loadEvents(url: file, rangeStart: range.lowerBound, activePaths: &activePaths) { self.parseAntigravityFile(at: file, project: project) }
                for e in events where range.contains(e.timestamp) {
                    summary.add(tool: e.tool, project: project ?? e.project, UsageTotals(
                        inputTokens: e.inputTokens,
                        cachedTokens: e.cachedTokens,
                        outputTokens: e.outputTokens,
                        prompts: e.isPrompt ? 1 : 0,
                        promptChars: e.promptChars
                    ))
                }
            }
        }

        // Drop entries for deleted files or files older than the requested range
        cache = cache.filter { activePaths.contains($0.key) }
        return summary
    }

    private func loadEvents(url: URL, rangeStart: Date, activePaths: inout Set<String>, parse: () -> [UsageEvent]) -> [UsageEvent] {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate,
              let size = values.fileSize else { return [] }
        // Files untouched since before the range cannot contain events inside it.
        guard modified >= rangeStart else { return [] }
        let key = url.path
        activePaths.insert(key)
        let byteSize = UInt64(size)
        if let hit = cache[key], hit.modified == modified, hit.size == byteSize {
            return hit.events
        }
        let events = parse()
        cache[key] = CacheEntry(modified: modified, size: byteSize, events: events)
        return events
    }

    private func parseDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        return isoFrac.date(from: string) ?? isoPlain.date(from: string)
    }

    private func project(forPath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if let cached = projectCache[path] { return cached }
        let result = gitProject(forPath: path)
        projectCache[path] = result
        return result
    }

    private func parseClaudeFile(at url: URL) -> [UsageEvent] {
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else { return [] }
        // Deduplicate streamed assistant chunks by (message.id, requestId), keeping the latest usage.
        var assistantOrder: [String] = []
        var assistantEvents: [String: UsageEvent] = [:]
        var unkeyedAssistantEvents: [UsageEvent] = []
        var promptEvents: [UsageEvent] = []

        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String,
                  let ts = parseDate(obj["timestamp"] as? String) else { continue }

            if type == "assistant",
               let msg = obj["message"] as? [String: Any],
               let usage = msg["usage"] as? [String: Any] {
                let input = (usage["input_tokens"] as? NSNumber)?.int64Value ?? 0
                let cacheCreate = (usage["cache_creation_input_tokens"] as? NSNumber)?.int64Value ?? 0
                let cacheRead = (usage["cache_read_input_tokens"] as? NSNumber)?.int64Value ?? 0
                let output = (usage["output_tokens"] as? NSNumber)?.int64Value ?? 0
                guard input + cacheCreate + cacheRead + output > 0 else { continue }
                let proj = project(forPath: obj["cwd"] as? String)
                let msgId = msg["id"] as? String ?? ""
                let reqId = obj["requestId"] as? String ?? ""
                let event = UsageEvent(
                    timestamp: ts,
                    tool: "claude",
                    project: proj,
                    inputTokens: input + cacheCreate,
                    cachedTokens: cacheRead,
                    outputTokens: output,
                    isPrompt: false,
                    promptChars: 0
                )
                if msgId.isEmpty && reqId.isEmpty {
                    unkeyedAssistantEvents.append(event)
                } else {
                    let key = "\(msgId)|\(reqId)"
                    if assistantEvents[key] == nil {
                        assistantOrder.append(key)
                    }
                    assistantEvents[key] = event
                }
            } else if type == "user", (obj["isMeta"] as? Bool) != true,
                      let msg = obj["message"] as? [String: Any] {
                let textLength = claudePromptLength(msg["content"])
                if textLength > 0 {
                    let proj = project(forPath: obj["cwd"] as? String)
                    promptEvents.append(UsageEvent(
                        timestamp: ts,
                        tool: "claude",
                        project: proj,
                        inputTokens: 0,
                        cachedTokens: 0,
                        outputTokens: 0,
                        isPrompt: true,
                        promptChars: textLength
                    ))
                }
            }
        }

        return promptEvents + unkeyedAssistantEvents + assistantOrder.compactMap { assistantEvents[$0] }
    }

    private func claudePromptLength(_ content: Any?) -> Int {
        if let str = content as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        if let arr = content as? [[String: Any]] {
            // Skip tool_result-only messages
            let textBlocks = arr.filter { ($0["type"] as? String) == "text" }
            if textBlocks.isEmpty { return 0 }
            let joined = textBlocks.compactMap { $0["text"] as? String }.joined()
            return joined.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        return 0
    }

    private func parseAntigravityFile(at url: URL, project: String?) -> [UsageEvent] {
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else { return [] }
        var events: [UsageEvent] = []
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let ts = parseDate(obj["created_at"] as? String) else { continue }
            let type = obj["type"] as? String
            let input = (obj["input_tokens"] as? NSNumber)?.int64Value ?? 0
            let cached = (obj["cache_read_tokens"] as? NSNumber)?.int64Value ?? 0
            let output = (obj["output_tokens"] as? NSNumber)?.int64Value ?? 0
            if input + cached + output > 0 {
                events.append(UsageEvent(
                    timestamp: ts,
                    tool: "antigravity",
                    project: project,
                    inputTokens: input,
                    cachedTokens: cached,
                    outputTokens: output,
                    isPrompt: false,
                    promptChars: 0
                ))
            }
            if type == "USER_INPUT", let text = obj["content"] as? String {
                let len = text.trimmingCharacters(in: .whitespacesAndNewlines).count
                if len > 0 {
                    events.append(UsageEvent(
                        timestamp: ts,
                        tool: "antigravity",
                        project: project,
                        inputTokens: 0,
                        cachedTokens: 0,
                        outputTokens: 0,
                        isPrompt: true,
                        promptChars: len
                    ))
                }
            }
        }
        return events
    }

    private func loadAntigravityProjects() -> [String: String] {
        let dbURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sundial/sundial.sqlite")
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT session, project FROM agent_spans WHERE tool = 'antigravity' AND project IS NOT NULL ORDER BY end", -1, &stmt, nil) == SQLITE_OK else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        var map: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let s = sqlite3_column_text(stmt, 0), let p = sqlite3_column_text(stmt, 1) else { continue }
            map[String(cString: s)] = String(cString: p)
        }
        return map
    }
}

enum UsageSummaryCache {
    struct Entry: Codable, Sendable {
        let summary: UsageSummary
        let updatedAt: Date
    }

    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Caches/local.sundial/ai-usage-summary.json")

    static func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        if let cached = try? JSONDecoder().decode([String: Entry].self, from: data) {
            return cached
        }
        return [:]
    }

    static func save(_ entries: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

func formatTokens(_ count: Int64) -> String {
    if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000)
    }
    if count >= 1_000 {
        return String(format: "%.1fK", Double(count) / 1_000)
    }
    return "\(count)"
}
