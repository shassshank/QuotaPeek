import QuotaPeekCore
import XCTest
@testable import QuotaPeek

final class AgyQuotaCommandTests: XCTestCase {
    /// `agy -p /quota --output-format json`, captured from agy on 2026-11-25.
    static let captured = """
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\\tWeekly Limit Remaining\\t87%\\t2026-12-02T06:22:49Z\\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Hydrogen, Gemini 3.8 Flash","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.8704542517662048,"reset_time":"2026-12-02T06:22:49Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.5857786536216736,"reset_time":"2026-11-25T22:42:50Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"2026-12-02T20:16:52Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-11-26T01:16:52Z"}]}]}}}
    """
    /// When it was captured.
    static let capturedAt = ISO8601DateFormatter().date(from: "2026-11-25T20:17:00Z")!

    private func parse(_ json: String, now: Date = capturedAt) throws -> ProviderData {
        try AgyQuotaCommand.parse(Data(json.utf8), now: now)
    }

    private func assertInvalid(_ json: String, now: Date = capturedAt, _ needle: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(json, now: now), file: file, line: line) { error in
            guard case AgyQuotaCommand.Failure.invalid(let why) = error else {
                return XCTFail("expected .invalid, got \(error)", file: file, line: line)
            }
            XCTAssertTrue(why.contains(needle), "\"\(why)\" does not mention \"\(needle)\"", file: file, line: line)
        }
    }

    /// The captured report with one substring replaced.
    private func mutated(_ old: String, _ new: String) -> String {
        precondition(Self.captured.contains(old))
        return Self.captured.replacingOccurrences(of: old, with: new)
    }

    func testCapturedReportMapsToBothPools() throws {
        let data = try parse(Self.captured)
        XCTAssertEqual(data.usedPercent5h, 41.4)
        XCTAssertEqual(data.usedPercentWeekly, 13.0)
        XCTAssertEqual(data.usedPercent5hThirdParty, 0)
        XCTAssertEqual(data.usedPercentWeeklyThirdParty, 0)
        XCTAssertEqual(data.resetsAt5h, Int(ISO8601DateFormatter().date(from: "2026-11-25T22:42:50Z")!.timeIntervalSince1970))
        XCTAssertEqual(data.resetsAtWeekly, Int(ISO8601DateFormatter().date(from: "2026-12-02T06:22:49Z")!.timeIntervalSince1970))
    }

    func testRejectsAnythingThatIsNotALocalQuotaReport() {
        assertInvalid("not json", "not a JSON object")
        assertInvalid("[1,2]", "not a JSON object")
        assertInvalid(mutated(#""status":"SUCCESS""#, #""status":"ERROR""#), "status")
        // /quota sent to the model instead of answered locally.
        assertInvalid(mutated(#""num_turns":0"#, #""num_turns":1"#), "model turn")
        assertInvalid(mutated(#""total_tokens":0"#, #""total_tokens":812"#), "tokens")
        assertInvalid(mutated(#""groups":"#, #""sections":"#), "groups")
        assertInvalid(String(repeating: " ", count: AgyQuotaCommand.maxOutputBytes + 1), "bytes")
    }

    func testRejectsBadValuesInsteadOfGuessing() {
        assertInvalid(mutated(#""remaining_fraction":0.5857786536216736"#, #""remaining_fraction":58.5"#), "gemini-5h")
        assertInvalid(mutated(#""remaining_fraction":0.5857786536216736"#, #""remaining_fraction":"0.58""#), "remaining_fraction")
        assertInvalid(mutated(#""remaining_fraction":0.5857786536216736,"#, ""), "remaining_fraction")
        assertInvalid(mutated(#""reset_time":"2026-11-25T22:42:50Z""#, #""reset_time":"in 2 hours""#), "ISO 8601")
        // A 5h reset two days out, or one long past, is not a 5h window.
        assertInvalid(mutated("2026-11-25T22:42:50Z", "2026-11-27T22:42:50Z"), "outside the 5h window")
        assertInvalid(mutated("2026-11-25T22:42:50Z", "2026-11-25T10:00:00Z"), "outside the 5h window")
    }

    func testUnknownGroupsAndWindowsAreSkippedButGeminiIsRequired() throws {
        let extra = mutated(#"{"id":"gemini-weekly""#,
                            #"{"id":"gemini-daily","window":"daily","remaining_fraction":0.1,"reset_time":"2026-11-26T00:00:00Z"},{"id":"gemini-weekly""#)
        XCTAssertEqual(try parse(extra).usedPercentWeekly, 13.0)
        let imageGroup = mutated(#"{"name":"Claude and GPT models","#,
                                 #"{"name":"Image models","buckets":[{"id":"img-5h","window":"5h","remaining_fraction":0.2,"reset_time":"2026-11-25T22:00:00Z"}]},{"name":"Claude and GPT models","#)
        XCTAssertEqual(try parse(imageGroup).usedPercent5h, 41.4)

        let noGemini = mutated(#""id":"gemini-weekly""#, #""id":"other-weekly""#)
            .replacingOccurrences(of: #""id":"gemini-5h""#, with: #""id":"other-5h""#)
        assertInvalid(noGemini, "no Gemini")
    }

    func testTurnEndedDatagram() {
        let ping = Data(#"{"v":1,"provider":"antigravity","observed_at_ms":1,"event":"turn_end"}"#.utf8)
        XCTAssertEqual(LocalQuotaParser.turnEnded(ping), .antigravity)
        // A quota reading is not a turn-end ping.
        let reading = Data(#"{"v":1,"provider":"antigravity","quota":{"Gemini 5h":{"remaining_fraction":0.5}}}"#.utf8)
        XCTAssertNil(LocalQuotaParser.turnEnded(reading))
        XCTAssertNil(LocalQuotaParser.turnEnded(Data(#"{"v":2,"provider":"antigravity","event":"turn_end"}"#.utf8)))
    }

    /// Runs the real agy when it is installed (skipped on CI).
    func testLiveAgyQuotaIfInstalled() async throws {
        try XCTSkipIf(AgyQuotaCommand.executablePath() == nil || ProcessInfo.processInfo.environment["CI"] != nil,
                      "agy not installed")
        let data = try await AgyQuotaCommand().fetch()
        XCTAssertNotNil(data.usedPercent5h ?? data.usedPercentWeekly)
    }
}
