import Foundation
import Testing
@testable import Sundial

/// Only terminal sessions run the status line, so the limits must also be readable from the CLI's own answer.
struct ClaudeUsageTests {
    @Test func readsLimitsFromReplyAmongOtherLines() throws {
        let output = """
            {"type":"system","subtype":"init"}
            {"type":"control_response","response":{"subtype":"success","request_id":"sundial","response":{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":21,"resets_at":"2027-01-01T08:10:00.123456+00:00"},"seven_day":{"utilization":3.5,"resets_at":"2027-01-08T05:00:00+00:00"},"seven_day_opus":null}}}}
            """
        let usage = try #require(ClaudeUsage.parseReply(Data(output.utf8)))
        #expect(usage.fiveHour?.remainingPercent == 79)
        #expect(usage.weekly?.remainingPercent == 96.5)
        let reset = try #require(usage.fiveHour?.resetsAt)
        #expect(abs(reset.timeIntervalSince1970 - 1_798_791_000) < 1)
    }

    /// The CLI reports success with null limits when the server refuses the request (429)
    @Test func refusedRequestGivesNothing() {
        let output = #"{"type":"control_response","response":{"subtype":"success","response":{"rate_limits_available":true,"rate_limits":null}}}"#
        #expect(ClaudeUsage.parseReply(Data(output.utf8)) == nil)
    }

    @Test func savedLimitsLoadBack() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try ClaudeUsage.record(Data(#"{"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":1798791000}}}"#.utf8), to: file)
        #expect(ClaudeUsage.load(from: file)?.fiveHour?.remainingPercent == 80)
        // A status line with no limits yet, before a session's first answer, keeps the last ones
        try ClaudeUsage.record(Data("{}".utf8), to: file)
        #expect(ClaudeUsage.load(from: file)?.fiveHour?.remainingPercent == 80)
    }
}
