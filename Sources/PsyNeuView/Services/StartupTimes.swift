import Foundation

/// One start of PsyNeuView, as the startup log keeps it (#117).
struct StartupRecord: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case started
        case failed
    }

    /// When the start began.
    var date: Date
    /// The app's version.
    var app: String
    /// The PsyNeuView version it started, when known.
    var psyNeuView: String?
    var context: StartContext
    /// Each step that ran, by its stable name, in seconds.
    var steps: [String: Double]
    /// The whole start, in seconds.
    var total: Double
    /// Whether the starting window said the start was taking longer than
    /// usual in any way: its note, or a step's row in orange (#117).
    var saidLongerThanUsual: Bool
    var outcome: Outcome
    /// The steps whose rows turned orange, past their usual time; absent
    /// when none did.
    var stepsPastUsual: [String]? = nil
    /// Absent on lines written before #117's kinds of start were fixed,
    /// which `fixingKindBeforeTheFix` corrects when they are read.
    var version: Int? = nil

    static let currentVersion = 2

    /// A start logged before the fix as "installing a PsyNeuLink update"
    /// whatever happened: every start was. One whose update step took
    /// less than `PsyNeuLinkUpdateOutcome.installedAtLeast` installed
    /// nothing. It becomes what it was: a check, in a start after an
    /// update when other steps wrote packages, a plain start otherwise.
    /// A first start stays a first start, but its update step, filed as an
    /// install whatever it did, becomes a check the same way.
    /// The line in the file is left as it was written.
    func fixingKindBeforeTheFix() -> StartupRecord {
        guard version == nil, context == .pnlUpdate || context == .firstStart else { return self }
        let check = ProgressStep.checkPsyNeuLinkUpdate.rawValue
        let install = ProgressStep.installPsyNeuLinkUpdate.rawValue
        if let seconds = steps[install], seconds >= PsyNeuLinkUpdateOutcome.installedAtLeast { return self }
        var fixed = self
        if let seconds = fixed.steps.removeValue(forKey: install) { fixed.steps[check] = seconds }
        if context == .firstStart { return fixed }
        let wroteNewFiles = ProgressStep.writesNewFiles.contains { step in
            step != .installPsyNeuLinkUpdate && steps[step.rawValue] != nil
        }
        fixed.context = wroteNewFiles ? .afterUpdate : .plain
        return fixed
    }
}

/// Every start's times, kept on this Mac only (#117).
///
///     ~/Library/Logs/PsyNeuView/startup-times.jsonl
///
/// One JSON line per start, the last `keep` kept. Nothing is sent anywhere:
/// Report a Problem carries a summary (`summaryLines`) when the user sends a
/// report, and the Logs window shows the table. Only versions and times are
/// written — no file names, no user data.
///
/// The rules are pure functions here, tested directly; `append` and `read`
/// do the I/O against a folder they are given.
enum StartupTimesLog {
    static let fileName = "startup-times.jsonl"
    static let keep = 200
    /// How many recent starts Report a Problem and the Logs window list.
    static let recentShown = 20

    /// `~/Library/Logs/PsyNeuView`, beside the launch logs; the test app's
    /// own folder for the test app (#209).
    static var directory: URL { LaunchLog.directory }

    static func fileURL(in directory: URL = directory) -> URL {
        directory.appendingPathComponent(fileName)
    }

    // MARK: Lines

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func line(_ record: StartupRecord) -> String? {
        guard let data = try? encoder().encode(record) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The record a line holds, or nil for a line this app can't read. A
    /// line from before #117's fix comes back with its kind corrected.
    static func record(_ line: String) -> StartupRecord? {
        (try? decoder().decode(StartupRecord.self, from: Data(line.utf8)))?.fixingKindBeforeTheFix()
    }

    /// The file's lines after adding one: the last `keep`, oldest first.
    static func appending(_ line: String, to existing: [String], keep: Int = keep) -> [String] {
        Array((existing.filter { !$0.isEmpty } + [line]).suffix(keep))
    }

    // MARK: I/O

    /// Add one start, trimming the file to the last `keep`.
    static func append(_ record: StartupRecord, in directory: URL = directory, keep: Int = keep) throws {
        guard let line = line(record) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(in: directory)
        let existing = (try? String(contentsOf: url, encoding: .utf8))?
            .components(separatedBy: "\n") ?? []
        let lines = appending(line, to: existing, keep: keep)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Every start the file holds, oldest first; none when there is no file.
    static func read(in directory: URL = directory) -> [StartupRecord] {
        guard let text = try? String(contentsOf: fileURL(in: directory), encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n").compactMap(record)
    }

    // MARK: Summary

    /// The median time of each step, per kind of start, over the starts
    /// that finished.
    struct Usual: Equatable {
        var context: StartContext
        var starts: Int
        /// In checklist order.
        var steps: [(step: ProgressStep, seconds: Double)]
        var total: Double

        static func == (a: Usual, b: Usual) -> Bool {
            a.context == b.context && a.starts == b.starts && a.total == b.total
                && a.steps.map(\.step) == b.steps.map(\.step) && a.steps.map(\.seconds) == b.steps.map(\.seconds)
        }
    }

    static func usual(_ records: [StartupRecord]) -> [Usual] {
        let started = records.filter { $0.outcome == .started }
        return StartContext.allCases.compactMap { context in
            let these = started.filter { $0.context == context }
            guard let total = ProgressEstimate.median(these.map(\.total).sorted()) else { return nil }
            let steps = ProgressStep.allCases.compactMap { step -> (ProgressStep, Double)? in
                let times = these.compactMap { $0.steps[step.rawValue] }.sorted()
                return ProgressEstimate.median(times).map { (step, $0) }
            }
            return Usual(context: context, starts: these.count, steps: steps, total: total)
        }
    }

    static func seconds(_ s: Double) -> String { String(format: "%.1f s", s) }

    static func when(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    /// "Plain start (30 starts): whole start 6.1 s; Starting the server 2.9 s, …"
    static func usualLine(_ u: Usual) -> String {
        let steps = u.steps.map { "\($0.step.title) \(seconds($0.seconds))" }.joined(separator: ", ")
        let count = u.starts == 1 ? "1 start" : "\(u.starts) starts"
        return "\(u.context.title) (\(count)): whole start \(seconds(u.total))"
            + (steps.isEmpty ? "" : "; \(steps)")
    }

    /// "2026-12-11 09:03 · Plain start · 6.1 s · started · app 0.6.28, PsyNeuView 0.6.28"
    static func recentLine(_ r: StartupRecord, timeZone: TimeZone = .current) -> String {
        var line = "\(when(r.date, timeZone: timeZone)) · \(r.context.title) · \(seconds(r.total)) · "
            + "\(r.outcome.rawValue) · app \(r.app)"
        if let v = r.psyNeuView { line += ", PsyNeuView \(v)" }
        if r.saidLongerThanUsual {
            line += " · said it was taking longer than usual"
            let steps = (r.stepsPastUsual ?? []).compactMap { ProgressStep(rawValue: $0)?.title }
            if !steps.isEmpty { line += " (\(steps.joined(separator: ", ")))" }
        }
        return line
    }

    /// For Settings ▸ About (#121): "Startup: usually 6.1 s on this Mac",
    /// the median whole start of the kind of start this Mac makes most (a
    /// plain one, almost always), or nil before any start finished. Only a
    /// time: nothing here names a file or a person.
    static func headline(_ records: [StartupRecord]) -> String? {
        let usual = usual(records)
        guard let most = usual.max(by: { a, b in
            a.starts != b.starts ? a.starts < b.starts
                : (StartContext.allCases.firstIndex(of: a.context) ?? 0)
                    > (StartContext.allCases.firstIndex(of: b.context) ?? 0)
        }) else { return nil }
        let count = most.starts == 1 ? "1 start" : "\(most.starts) starts"
        return "Startup: usually \(seconds(most.total))\(most.context.usualSuffix) on this Mac (\(count))"
    }

    /// For Report a Problem: the usual times per kind of start, and the last
    /// `recentShown` starts, newest first.
    static func summaryLines(_ records: [StartupRecord], timeZone: TimeZone = .current) -> [String] {
        guard !records.isEmpty else { return ["No starts logged yet"] }
        var lines = ["\(records.count) start\(records.count == 1 ? "" : "s") logged in ~/Library/Logs/…/\(fileName)"]
        lines += usual(records).map { "Usual, \(usualLine($0))" }
        lines += records.suffix(recentShown).reversed().map { "Recent: " + recentLine($0, timeZone: timeZone) }
        return lines
    }
}
