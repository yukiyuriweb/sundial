import Foundation
import SQLite3

/// What was in front during one sample: the app, the project it belonged to, and the file, directory or page
struct Activity: Equatable {
    let bundle: String
    let app: String
    let project: String?
    let detail: String?
}

/// A stretch of time spent on one activity
struct Span {
    let start: Date
    let end: Date
    let bundle: String
    let app: String
    let project: String
    let detail: String?

    func seconds(in range: Range<Date>) -> TimeInterval {
        max(0, min(end, range.upperBound).timeIntervalSince(max(start, range.lowerBound)))
    }
}

/// A stretch of one coding agent's turn: from your prompt until it stops
struct AgentSpan {
    let start: Date
    let end: Date
    let tool: String
    let project: String

    func seconds(in range: Range<Date>) -> TimeInterval {
        max(0, min(end, range.upperBound).timeIntervalSince(max(start, range.lowerBound)))
    }
}

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Opens ~/Library/Application Support/Sundial/sundial.sqlite, which the app and the agent hook command
/// (see AgentHook.swift) both write to
func openDatabase() -> OpaquePointer? {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sundial")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var db: OpaquePointer?
    guard sqlite3_open(dir.appendingPathComponent("sundial.sqlite").path, &db) == SQLITE_OK else {
        NSLog("Sundial couldn't open its database: %@", String(cString: sqlite3_errmsg(db)))
        return nil
    }
    sqlite3_busy_timeout(db, 2000)
    sqlite3_exec(db, """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS spans (
            id INTEGER PRIMARY KEY,
            start REAL NOT NULL,
            end REAL NOT NULL,
            bundle TEXT NOT NULL,
            app TEXT NOT NULL,
            project TEXT,
            detail TEXT
        );
        CREATE INDEX IF NOT EXISTS spans_end ON spans (end);
        CREATE TABLE IF NOT EXISTS agent_spans (
            id INTEGER PRIMARY KEY,
            tool TEXT NOT NULL,
            session TEXT NOT NULL,
            project TEXT,
            cwd TEXT,
            start REAL NOT NULL,
            end REAL NOT NULL,
            closed INTEGER NOT NULL DEFAULT 0,
            busy INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS agent_spans_end ON agent_spans (end);
        CREATE INDEX IF NOT EXISTS agent_spans_session ON agent_spans (tool, session);
        """, nil, nil, nil)
    // Added after the first release; fails harmlessly once the column exists.
    sqlite3_exec(db, "ALTER TABLE agent_spans ADD COLUMN busy INTEGER NOT NULL DEFAULT 0", nil, nil, nil)
    return db
}

/// Binds Double, Int64, String and nil values to a statement's parameters in order
func bind(_ stmt: OpaquePointer?, _ values: [Any?]) {
    for (i, value) in values.enumerated() {
        let index = Int32(i + 1)
        switch value {
        case let v as Double: sqlite3_bind_double(stmt, index, v)
        case let v as Int64: sqlite3_bind_int64(stmt, index, v)
        case let v as String: sqlite3_bind_text(stmt, index, v, -1, SQLITE_TRANSIENT)
        default: sqlite3_bind_null(stmt, index)
        }
    }
}

/// Keeps spans in ~/Library/Application Support/Sundial/sundial.sqlite. Consecutive samples of the same
/// activity extend one row rather than adding a row each.
@MainActor
final class Store: ObservableObject {
    /// Bumped by `noteChanges()` so views reload: when the window opens, and on ticks while it is open after a
    /// sample here or a write from an agent hook in another process
    @Published private(set) var revision = 0
    private var db: OpaquePointer?
    private var last: (id: Int64, activity: Activity, end: TimeInterval)?
    private var unshown = true
    private var dataVersion: Int64 = -1

    init() {
        db = openDatabase()
        // Records from before time outside a project was kept by app only may still name pages and windows;
        // cleared once, and the database's user_version remembers it.
        var stmt: OpaquePointer?
        var version: Int32 = 0
        if sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int(stmt, 0)
        }
        sqlite3_finalize(stmt)
        if version < 1 {
            sqlite3_exec(db, "UPDATE spans SET detail = NULL WHERE project IS NULL AND detail IS NOT NULL; PRAGMA user_version = 1",
                         nil, nil, nil)
        }
    }

    /// Credits the `interval` seconds up to `now` to project activity, or to app-only activity when `trackApp`
    /// is true. It extends the latest span when that span is the same activity and ended at the previous sample;
    /// otherwise it starts a new one.
    func record(_ activity: Activity, at now: Date, interval: TimeInterval, trackApp: Bool = false) {
        guard activity.project != nil || trackApp else {
            last = nil
            return
        }
        let t = now.timeIntervalSince1970
        if let last, last.activity == activity, t - last.end <= interval * 1.5 {
            run("UPDATE spans SET end = ? WHERE id = ?", [t, last.id])
            self.last?.end = t
        } else {
            run("INSERT INTO spans (start, end, bundle, app, project, detail) VALUES (?, ?, ?, ?, ?, ?)",
                [t - interval, t, activity.bundle, activity.app, activity.project, activity.detail])
            last = (sqlite3_last_insert_rowid(db), activity, t)
        }
        unshown = true
    }

    func noteChanges() {
        unshown = false
        revision += 1
    }

    /// Reloads views only when something was written since they last loaded: a sample here, or a commit by
    /// another process, which SQLite's data_version shows
    func noteChangesIfAny() {
        var stmt: OpaquePointer?
        var version = dataVersion
        if sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int64(stmt, 0)
        }
        sqlite3_finalize(stmt)
        if unshown || version != dataVersion {
            dataVersion = version
            noteChanges()
        }
    }

    /// Project spans that overlap the range
    func spans(in range: Range<Date>) -> [Span] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT start, end, bundle, app, project, detail FROM spans
            WHERE end > ? AND start < ? AND project IS NOT NULL ORDER BY start
            """, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, [range.lowerBound.timeIntervalSince1970, range.upperBound.timeIntervalSince1970])
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        var result: [Span] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let project = text(4) else { continue }
            result.append(Span(start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                               end: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                               bundle: text(2) ?? "", app: text(3) ?? "", project: project, detail: text(5)))
        }
        return result
    }

    /// Time spent in explicitly tracked apps (stored with project = NULL) overlapping the range
    func appShares(in range: Range<Date>, bundles: Set<String>) -> [Share] {
        guard !bundles.isEmpty else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT start, end, bundle, app FROM spans
            WHERE end > ? AND start < ? AND project IS NULL ORDER BY start
            """, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, [range.lowerBound.timeIntervalSince1970, range.upperBound.timeIntervalSince1970])
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        var totals: [String: (name: String, seconds: TimeInterval)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bundle = text(2), bundles.contains(bundle), let app = text(3) else { continue }
            let start = max(Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)), range.lowerBound)
            let end = min(Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)), range.upperBound)
            let seconds = max(0, end.timeIntervalSince(start))
            guard seconds > 0 else { continue }
            totals[bundle, default: (app, 0)].seconds += seconds
        }
        return totals.map { Share(id: $0.key, name: $0.value.name, bundle: $0.key, seconds: $0.value.seconds) }
            .sorted { ($0.seconds > $1.seconds) || ($0.seconds == $1.seconds && $0.name < $1.name) }
    }

    /// Agent turns on projects that overlap the range
    func agentSpans(in range: Range<Date>) -> [AgentSpan] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT start, end, tool, project FROM agent_spans
            WHERE end > ? AND start < ? AND project IS NOT NULL ORDER BY start
            """, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, [range.lowerBound.timeIntervalSince1970, range.upperBound.timeIntervalSince1970])
        var result: [AgentSpan] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let project = sqlite3_column_text(stmt, 3) else { continue }
            result.append(AgentSpan(start: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                                    end: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                                    tool: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                                    project: String(cString: project)))
        }
        return result
    }

    func totalSeconds(in range: Range<Date>) -> TimeInterval {
        spans(in: range).reduce(0) { $0 + $1.seconds(in: range) }
    }

    private func run(_ sql: String, _ values: [Any?]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        if sqlite3_step(stmt) != SQLITE_DONE {
            NSLog("Sundial couldn't write: %@", String(cString: sqlite3_errmsg(db)))
        }
    }
}
