import QuotaPeekCore
import XCTest
@testable import QuotaPeek

final class LocalQuotaParserTests: XCTestCase {
    private func json(_ s: String) -> Data { Data(s.utf8) }

    func testClaudeDatagram() throws {
        let msg = #"{"v":1,"provider":"claude","config_dir":"","observed_at_ms":1700000000123,"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1700003600},"seven_day":{"used_percent":"40.5","resets_at":"2023-11-21T00:00:00Z"}}}"#
        let r = try XCTUnwrap(LocalQuotaParser.datagram(json(msg), nowMs: 0))
        XCTAssertEqual(r.provider, .claude)
        XCTAssertEqual(r.source, .hook)
        XCTAssertEqual(r.observedAtMs, 1700000000123)
        XCTAssertEqual(r.configDir, LocalQuotaParser.canonicalConfigDir("~/.claude", provider: .claude))
        XCTAssertEqual(r.data.usedPercent5h, 30)
        XCTAssertEqual(r.data.resetsAt5h, 1700003600)
        XCTAssertEqual(r.data.usedPercentWeekly, 40.5)
        XCTAssertEqual(r.data.resetsAtWeekly, 1700524800)
    }

    func testDatagramRejectsUnknownVersionProviderAndEmptyData() {
        XCTAssertNil(LocalQuotaParser.datagram(json(#"{"v":2,"provider":"claude","rate_limits":{"five_hour":{"used_percentage":1}}}"#), nowMs: 0))
        XCTAssertNil(LocalQuotaParser.datagram(json(#"{"v":1,"provider":"gemini"}"#), nowMs: 0))
        XCTAssertNil(LocalQuotaParser.datagram(json(#"{"v":1,"provider":"claude","rate_limits":{}}"#), nowMs: 0))
        XCTAssertNil(LocalQuotaParser.datagram(json(#"{"v":1,"provider":"codex"}"#), nowMs: 0))
        XCTAssertNil(LocalQuotaParser.datagram(json("not json"), nowMs: 0))
    }

    func testPercentRejectsOutOfRangeBooleansAndNonFinite() {
        XCTAssertNil(LocalQuotaParser.percent(101))
        XCTAssertNil(LocalQuotaParser.percent(-1))
        XCTAssertNil(LocalQuotaParser.percent(true))
        XCTAssertNil(LocalQuotaParser.percent("nan"))
        XCTAssertEqual(LocalQuotaParser.percent("12.5"), 12.5)
    }

    func testAntigravityQuotaSplitsThirdPartyAndUsesRelativeReset() throws {
        let msg = #"{"v":1,"provider":"antigravity","observed_at_ms":1700000000000,"quota":{"Gemini 5h":{"remaining_fraction":0.75,"reset_in_seconds":600},"Claude/GPT weekly":{"remaining_fraction":0.1,"reset_time":"2023-11-21T00:00:00Z"},"bogus":{"remaining_fraction":2}}}"#
        let r = try XCTUnwrap(LocalQuotaParser.datagram(json(msg), nowMs: 0))
        XCTAssertEqual(r.configDir, "")
        XCTAssertEqual(r.data.usedPercent5h, 25)
        XCTAssertEqual(r.data.resetsAt5h, 1700000600)
        XCTAssertEqual(r.data.usedPercentWeeklyThirdParty, 90)
        // No first-party weekly bucket: falls back to the third-party one.
        XCTAssertEqual(r.data.usedPercentWeekly, 90)
        XCTAssertEqual(r.data.resetsAtWeekly, 1700524800)
    }

    func testCodexRolloutLine() throws {
        let line = #"{"timestamp":"2026-11-23T22:40:01.500Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":83.0,"window_minutes":300,"resets_at":1795497316},"secondary":{"used_percent":19.0,"window_minutes":10080,"resets_at":1796064365}}}}"#
        let (data, observed) = try XCTUnwrap(LocalQuotaParser.codexRolloutLine(json(line)))
        XCTAssertEqual(data.usedPercent5h, 83)
        XCTAssertEqual(data.resetsAt5h, 1795497316)
        XCTAssertEqual(data.usedPercentWeekly, 19)
        XCTAssertEqual(data.resetsAtWeekly, 1796064365)
        XCTAssertEqual(observed, 1795473601500)
    }

    func testCodexRolloutIgnoresOtherLimitIDs() {
        let line = #"{"payload":{"rate_limits":{"limit_id":"other","primary":{"used_percent":5,"window_minutes":300}}}}"#
        XCTAssertNil(LocalQuotaParser.codexRolloutLine(json(line)))
    }

    func testCanonicalConfigDir() {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        XCTAssertEqual(LocalQuotaParser.canonicalConfigDir(nil, provider: .codex), "\(home)/.codex")
        XCTAssertEqual(LocalQuotaParser.canonicalConfigDir("~/.claude/", provider: .claude), "\(home)/.claude")
        XCTAssertEqual(LocalQuotaParser.canonicalConfigDir(nil, provider: .antigravity), "")
    }
}

@MainActor
final class QuotaStoreTests: XCTestCase {
    private func reading(_ pct: Double, at ms: Int64) -> LocalReading {
        LocalReading(provider: .claude, configDir: "/c", observedAtMs: ms, source: .hook,
                     data: ProviderData(usedPercent5h: pct))
    }

    func testUsageOnlyMovesForwardWithinAWindow() {
        let store = QuotaStore()
        XCTAssertEqual(store.apply(reading(10, at: 2000)), .changed)
        XCTAssertEqual(store.apply(reading(5, at: 1000)), .ignored)
        XCTAssertEqual(store.reading(provider: .claude, configDir: "/c")?.data.usedPercent5h, 10)
        XCTAssertEqual(store.apply(reading(10, at: 3000)), .timestampOnly)
        XCTAssertEqual(store.apply(reading(12, at: 4000)), .changed)
    }

    /// An idle Claude session keeps re-sending hours-old rate limits with a
    /// fresh timestamp; it must not pull the numbers back (the flip-flop seen
    /// in validation: "0% / 36%" vs the live "55% / 43%").
    func testIdleSessionWithStaleNumbersCannotOverwrite() {
        let store = QuotaStore()
        let live = ProviderData(usedPercent5h: 55, resetsAt5h: 20_000, usedPercentWeekly: 43, resetsAtWeekly: 900_000)
        let idle = ProviderData(usedPercent5h: 0, resetsAt5h: 2_000, usedPercentWeekly: 36, resetsAtWeekly: 900_000)
        func r(_ d: ProviderData, _ ms: Int64) -> LocalReading {
            LocalReading(provider: .claude, configDir: "/c", observedAtMs: ms, source: .hook, data: d)
        }
        XCTAssertEqual(store.apply(r(live, 1_000)), .changed)
        for t in stride(from: Int64(2_000), through: 20_000, by: 3_000) {
            XCTAssertEqual(store.apply(r(idle, t)), .ignored)
            XCTAssertEqual(store.apply(r(live, t + 1)), .timestampOnly)
        }
        XCTAssertEqual(store.reading(provider: .claude, configDir: "/c")?.data, live)

        // A genuinely new 5h window (later reset) wins even with a lower percentage.
        let reset = ProviderData(usedPercent5h: 1, resetsAt5h: 38_000, usedPercentWeekly: 43, resetsAtWeekly: 900_000)
        XCTAssertEqual(store.apply(r(reset, 30_000)), .changed)
        XCTAssertEqual(store.reading(provider: .claude, configDir: "/c")?.data.usedPercent5h, 1)
    }

    /// agy's usage decays within a window (seen live: weekly 4.2% -> 3.3% used,
    /// same reset). Its /quota report is current state, so it must replace the
    /// stored numbers - including Claude/GPT windows it no longer reports.
    func testAgyQuotaReportReplacesHigherStoredNumbers() {
        let store = QuotaStore()
        let stored = ProviderData(usedPercent5h: 0.2, resetsAt5h: 1_796_699_601, usedPercentWeekly: 4, resetsAtWeekly: 1_797_268_401,
                                  usedPercent5hThirdParty: 0, resetsAt5hThirdParty: 1_796_070_228,
                                  usedPercentWeeklyThirdParty: 0, resetsAtWeeklyThirdParty: 1_796_657_028)
        let report = ProviderData(usedPercent5h: 0.2, resetsAt5h: 1_796_699_601, usedPercentWeekly: 3.3, resetsAtWeekly: 1_797_268_401)
        func r(_ d: ProviderData, _ ms: Int64, _ source: LocalReading.Source) -> LocalReading {
            LocalReading(provider: .antigravity, configDir: "", observedAtMs: ms, source: source, data: d)
        }
        store.apply(r(stored, 1_796_682_440_000, .web))
        XCTAssertEqual(store.apply(r(report, 1_796_686_000_000, .web)), .changed)
        XCTAssertEqual(store.reading(provider: .antigravity, configDir: "")?.data, report)
        XCTAssertEqual(store.reading(provider: .antigravity, configDir: "")?.observedAtMs, 1_796_686_000_000)
        // Same numbers later: still fresh, not ignored.
        XCTAssertEqual(store.apply(r(report, 1_796_686_100_000, .web)), .timestampOnly)
        // An out-of-order older report never overwrites a newer one.
        XCTAssertEqual(store.apply(r(stored, 1_796_686_050_000, .web)), .ignored)
    }

    /// A stored window whose reset has passed is over: a hook reading that no
    /// longer reports it is not "older", and the dead window is dropped.
    func testExpiredWindowMissingFromReadingIsDropped() {
        let store = QuotaStore()
        let stored = ProviderData(usedPercent5h: 10, resetsAt5h: 50_000, usedPercentWeekly: 20, resetsAtWeekly: 900_000,
                                  usedPercent5hThirdParty: 5, resetsAt5hThirdParty: 3_000)
        let next = ProviderData(usedPercent5h: 10, resetsAt5h: 50_000, usedPercentWeekly: 20, resetsAtWeekly: 900_000)
        func r(_ d: ProviderData, _ ms: Int64) -> LocalReading {
            LocalReading(provider: .antigravity, configDir: "", observedAtMs: ms, source: .hook, data: d)
        }
        store.apply(r(stored, 1_000_000))
        XCTAssertEqual(store.apply(r(next, 4_000_000)), .changed)
        XCTAssertNil(store.reading(provider: .antigravity, configDir: "")?.data.usedPercent5hThirdParty)
        // A window that is still running is protected as before.
        let live = ProviderData(usedPercent5h: 10, resetsAt5h: 50_000, usedPercentWeekly: 20, resetsAtWeekly: 900_000,
                                usedPercent5hThirdParty: 5, resetsAt5hThirdParty: 60_000)
        XCTAssertEqual(store.apply(r(live, 5_000_000)), .changed)
        XCTAssertEqual(store.apply(r(next, 6_000_000)), .ignored)
    }

    func testMixedReadingTakesBestOfEachWindow() {
        let a = ProviderData(usedPercent5h: 50, resetsAt5h: 10_000, usedPercentWeekly: 40, resetsAtWeekly: 900_000)
        let b = ProviderData(usedPercent5h: 20, resetsAt5h: 5_000, usedPercentWeekly: 44, resetsAtWeekly: 900_000)
        let (merged, newer, older) = QuotaWindows.merge(existing: a, incoming: b)
        XCTAssertEqual(merged.usedPercent5h, 50)
        XCTAssertEqual(merged.usedPercentWeekly, 44)
        XCTAssertTrue(newer)
        XCTAssertTrue(older)
    }

    func testAccountsTakeTheirReadingAndAgeToStale() {
        let config = AppConfig(accounts: [AccountConfig.makeDefault(.claude), AccountConfig.makeDefault(.codex)])
        let claude = reading(50, at: 200_000)
        let build = { (now: TimeInterval, issue: [String: String]) in
            UsageStore.buildAccounts(config: config, readings: { $0.provider == .claude ? claude : nil },
                                     webIssue: issue, now: Date(timeIntervalSince1970: now))
        }
        let fresh = build(210, [:])
        XCTAssertEqual(fresh[0].data?.usedPercent5h, 50)
        XCTAssertEqual(fresh[0].asOf, 200)
        XCTAssertEqual(fresh[0].state, .fresh)
        XCTAssertEqual(fresh[0].activeRoute, .injection)
        XCTAssertEqual(fresh[1].state, .unknown)
        XCTAssertNil(fresh[1].data)

        // Past the stale threshold; a web failure explains why it wasn't refreshed.
        let stale = build(1_000, [AccountConfig.defaultID(for: .claude): "HTTP 500"])
        XCTAssertEqual(stale[0].state, .stale)
        XCTAssertEqual(stale[0].displayLastError, "HTTP 500")

        // No reading at all plus a web failure is an error.
        let failing = build(210, [AccountConfig.defaultID(for: .codex): "login expired"])
        XCTAssertEqual(failing[1].state, .error)
        XCTAssertNil(failing[0].displayLastError)
    }

    func testStaleToFreshIsNotThrottled() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStore(configStore: AppConfigStore(url: dir.appendingPathComponent("config.json")))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        // An old reading (e.g. from a Codex log at startup), then the same
        // numbers observed just now: the second must still be applied.
        store.applyLocalReading(reading(10, at: nowMs - 3_600_000))
        store.applyLocalReading(reading(10, at: nowMs))
        XCTAssertEqual(store.quotaStore.readings.values.first?.observedAtMs, nowMs)
    }

    func testHugeNumbersDoNotCrash() {
        let msg = #"{"v":1,"provider":"antigravity","observed_at_ms":1e30,"quota":{"Gemini 5h":{"remaining_fraction":0.5,"reset_in_seconds":1e300,"reset_time":1e30}}}"#
        let r = LocalQuotaParser.datagram(Data(msg.utf8), nowMs: 42)
        XCTAssertEqual(r?.observedAtMs, 42)
        XCTAssertEqual(r?.data.usedPercent5h, 50)
        XCTAssertNil(r?.data.resetsAt5h)
    }
}

final class CodexLogReaderTests: XCTestCase {
    func testLatestRateLimitsSkipsPartialTrailingLine() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let day = dir.appendingPathComponent("sessions/2026/11/23")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = day.appendingPathComponent("rollout-x.jsonl")
        let lines = [
            #"{"payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":10,"window_minutes":300}}}}"#,
            #"{"payload":{"type":"message"}}"#,
            #"{"payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":20,"window_minutes":300}}}}"#,
            #"{"payload":{"rate_limits":{"limit_id":"codex","primary":{"used_perc"#,
        ]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)

        // A resumed older session filed under an earlier date must still be found.
        let olderDay = dir.appendingPathComponent("sessions/2025/01/02")
        try FileManager.default.createDirectory(at: olderDay, withIntermediateDirectories: true)
        try "{}".write(to: olderDay.appendingPathComponent("rollout-old.jsonl"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: file.path)

        let recent = CodexLogReader.recentRollouts(in: dir.appendingPathComponent("sessions"), limit: 5)
        XCTAssertEqual(recent.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["rollout-old.jsonl", "rollout-x.jsonl"])
        let newest = try XCTUnwrap(recent.last)
        let (data, _) = try XCTUnwrap(CodexLogReader.latestRateLimits(inFile: newest.path))
        XCTAssertEqual(data.usedPercent5h, 20)
    }
}

final class DatagramListenerTests: XCTestCase {
    func testReceivesDatagramsAndCleansUpSocket() throws {
        let path = "/tmp/qp-test-\(getpid()).sock"
        let got = expectation(description: "datagram")
        var received: Data?
        let listener = DatagramListener(path: path) { data in
            received = data
            got.fulfill()
        }
        try listener.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let bytes = Array(path.utf8)
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let payload = Array("hello".utf8)
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, payload, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(sent, payload.count)
        wait(for: [got], timeout: 2)
        XCTAssertEqual(received, Data("hello".utf8))

        listener.stop()
        let gone = expectation(description: "socket removed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gone.fulfill() }
        wait(for: [gone], timeout: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
