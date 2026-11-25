import QuotaPeekCore
import Foundation

/// Antigravity's fallback: `agy -p /quota --output-format json` prints the
/// quota agy itself tracks. It runs locally (no model turn, no tokens, no
/// hooks), so it is safe to run after every agy turn. Its output is checked
/// strictly before any number is used; anything unexpected is an error, never
/// a guess.
struct AgyQuotaCommand {
    enum Failure: Error, CustomStringConvertible, Equatable {
        case notInstalled
        case timedOut
        case exited(Int32, String)
        case invalid(String)

        var description: String {
            switch self {
            case .notInstalled: return "agy not found (looked in \(AgyQuotaCommand.searchPaths.joined(separator: ", ")))"
            case .timedOut: return "`agy -p /quota` did not finish within \(Int(AgyQuotaCommand.timeout)) s"
            case .exited(let code, let stderr):
                return "`agy -p /quota` exited with \(code)" + (stderr.isEmpty ? "" : ": \(stderr)")
            case .invalid(let why): return "unexpected `agy /quota` output: \(why)"
            }
        }
    }

    /// Where agy is installed; a GUI app has no shell PATH to search.
    static let searchPaths = ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
    static let timeout: TimeInterval = 30
    /// More output than this is not a quota report.
    static let maxOutputBytes = 256 * 1024
    /// Set for the agy run so a QuotaPeek hook it might trigger stays quiet.
    static let probeEnvironmentKey = "QUOTAPEEK_AGY_PROBE"

    static func executablePath() -> String? {
        searchPaths.map { ($0 as NSString).expandingTildeInPath }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func fetch(now: Date = Date()) async throws -> ProviderData {
        guard let path = Self.executablePath() else { throw Failure.notInstalled }
        let output = try await Self.run(path)
        return try Self.parse(output, now: now)
    }

    // MARK: Validation

    /// Validates the JSON `agy -p /quota --output-format json` prints:
    ///
    ///     {"status":"SUCCESS","num_turns":0,"usage":{"total_tokens":0,…},
    ///      "command":{"name":"usage","data":{"groups":[
    ///        {"name":"Gemini Models","buckets":[
    ///          {"id":"gemini-5h","window":"5h","remaining_fraction":0.58,
    ///           "reset_time":"2026-11-25T22:42:50Z"}, …]},
    ///        {"name":"Claude and GPT models","buckets":[{"id":"3p-weekly",…}]}]}}}
    ///
    /// Gemini buckets fill the main windows, Claude/GPT ("3p") buckets the
    /// third-party pool. Unknown groups and windows are skipped; a bucket in a
    /// known window with a missing or out-of-range value fails the whole
    /// report, and a report with no Gemini window fails too.
    static func parse(_ bytes: Data, now: Date) throws -> ProviderData {
        guard bytes.count <= maxOutputBytes else { throw Failure.invalid("output is \(bytes.count) bytes") }
        guard let root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw Failure.invalid("not a JSON object")
        }
        guard root["status"] as? String == "SUCCESS" else {
            throw Failure.invalid("status is \(root["status"].map { "\($0)" } ?? "missing")")
        }
        // /quota is answered locally. A model turn or token use means agy
        // treated it as a prompt, so the response is not a quota report.
        if let turns = root["num_turns"] as? NSNumber, turns.intValue != 0 {
            throw Failure.invalid("agy ran \(turns.intValue) model turn(s)")
        }
        if let usage = root["usage"] as? [String: Any], let tokens = usage["total_tokens"] as? NSNumber, tokens.intValue != 0 {
            throw Failure.invalid("agy used \(tokens.intValue) tokens")
        }
        guard let command = root["command"] as? [String: Any],
              let data = command["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]] else {
            throw Failure.invalid("no command.data.groups")
        }

        var result = ProviderData()
        let nowSec = Int(now.timeIntervalSince1970)
        for group in groups {
            let groupName = (group["name"] as? String) ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else {
                throw Failure.invalid("group \"\(groupName)\" has no buckets")
            }
            for bucket in buckets {
                let id = ((bucket["id"] as? String) ?? "").lowercased()
                let pool: Pool
                if id.hasPrefix("gemini") || (id.isEmpty && groupName.localizedCaseInsensitiveContains("gemini")) {
                    pool = .gemini
                } else if id.hasPrefix("3p") || (id.isEmpty && (groupName.localizedCaseInsensitiveContains("claude")
                                                               || groupName.localizedCaseInsensitiveContains("gpt"))) {
                    pool = .thirdParty
                } else {
                    continue // a group QuotaPeek doesn't show
                }
                guard let window = Window(rawValue: (bucket["window"] as? String) ?? "") else { continue }
                let label = id.isEmpty ? groupName : id

                guard let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue,
                      fraction.isFinite, (0...1).contains(fraction) else {
                    throw Failure.invalid("\(label): remaining_fraction missing or outside 0…1")
                }
                guard let resetText = bucket["reset_time"] as? String, let resetDate = parseDate(resetText) else {
                    throw Failure.invalid("\(label): reset_time missing or not ISO 8601")
                }
                let reset = Int(resetDate.timeIntervalSince1970)
                // A reset must lie ahead, within one window length (with slack
                // for clock skew and a just-passed reset).
                guard reset >= nowSec - 15 * 60, reset <= nowSec + window.seconds + 15 * 60 else {
                    throw Failure.invalid("\(label): reset_time \(resetText) is outside the \(window.rawValue) window")
                }

                let used = ((1 - fraction) * 1000).rounded() / 10
                let slot: (WritableKeyPath<ProviderData, Double?>, WritableKeyPath<ProviderData, Int?>)
                switch (pool, window) {
                case (.gemini, .fiveHour): slot = (\.usedPercent5h, \.resetsAt5h)
                case (.gemini, .weekly): slot = (\.usedPercentWeekly, \.resetsAtWeekly)
                case (.thirdParty, .fiveHour): slot = (\.usedPercent5hThirdParty, \.resetsAt5hThirdParty)
                case (.thirdParty, .weekly): slot = (\.usedPercentWeeklyThirdParty, \.resetsAtWeeklyThirdParty)
                }
                // Several buckets in one window: the most used one limits.
                if let existing = result[keyPath: slot.0], existing >= used { continue }
                result[keyPath: slot.0] = used
                result[keyPath: slot.1] = reset
            }
        }
        guard result.usedPercent5h != nil || result.usedPercentWeekly != nil else {
            throw Failure.invalid("no Gemini 5h or weekly window")
        }
        return result
    }

    private enum Pool { case gemini, thirdParty }

    private enum Window: String {
        case fiveHour = "5h"
        case weekly

        var seconds: Int { self == .fiveHour ? 5 * 3600 : 7 * 86400 }
    }

    private static func parseDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    // MARK: Running agy

    private static func run(_ path: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["-p", "/quota", "--output-format", "json"]
                // Outside any project folder, so agy adds no workspace.
                process.currentDirectoryURL = FileManager.default.temporaryDirectory
                var env = ProcessInfo.processInfo.environment
                env[probeEnvironmentKey] = "1"
                process.environment = env
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in done.signal() }
                do { try process.run() } catch {
                    continuation.resume(throwing: Failure.exited(-1, error.localizedDescription))
                    return
                }
                var stdout = Data()
                var stderr = Data()
                let readers = DispatchGroup()
                DispatchQueue.global(qos: .utility).async(group: readers) {
                    stdout = out.fileHandleForReading.readDataToEndOfFile()
                }
                DispatchQueue.global(qos: .utility).async(group: readers) {
                    stderr = err.fileHandleForReading.readDataToEndOfFile()
                }
                if done.wait(timeout: .now() + timeout) == .timedOut {
                    process.terminate()
                    continuation.resume(throwing: Failure.timedOut)
                    return
                }
                readers.wait()
                guard process.terminationStatus == 0 else {
                    let message = String(decoding: stderr.prefix(300), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: Failure.exited(process.terminationStatus, message))
                    return
                }
                continuation.resume(returning: stdout)
            }
        }
    }
}
