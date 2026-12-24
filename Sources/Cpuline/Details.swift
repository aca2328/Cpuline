import AppKit

/// Crashes and kills over memory use macOS recorded lately, by program.
enum CrashReports {
    static let recentDays = 7

    struct Incident: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case crash, lowMemory }
        var program: String
        var kind: Kind
        var date: Date
    }

    /// Reads one `.ips` report: a line of JSON, then more JSON. Empty for other
    /// kinds of report.
    static func parse(_ data: Data) -> [Incident] {
        guard let newline = data.firstIndex(of: 0x0A),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              let date = (header["timestamp"] as? String).flatMap(date) else { return [] }
        switch header["bug_type"] as? String {
        case "309":
            // Written for a misbehaving program that kept running.
            guard header["is_simulated"] as? Int != 1 else { return [] }
            guard let name = header["app_name"] as? String ?? header["name"] as? String else { return [] }
            return [Incident(program: name, kind: .crash, date: date)]
        case "298":
            // Lists every process; the ones that were killed have a reason.
            let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
            let processes = body?["processes"] as? [[String: Any]] ?? []
            return processes.filter { $0["reason"] != nil }.compactMap { $0["name"] as? String }
                .map { Incident(program: $0, kind: .lowMemory, date: date) }
        default:
            return []
        }
    }

    /// Such as "2026-12-23 14:43:23.00 +0100".
    private static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        return formatter.date(from: text)
    }

    /// Such as "2 crash reports in the last 7 days". Nil if there are none.
    static func summary(of program: String, in incidents: [Incident]) -> String? {
        let own = incidents.filter { $0.program == program }
        let crashes = own.count(where: { $0.kind == .crash })
        let kills = own.count - crashes
        var parts: [String] = []
        if crashes > 0 { parts.append("\(crashes) crash report\(crashes == 1 ? "" : "s")") }
        if kills > 0 { parts.append("stopped \(kills) time\(kills == 1 ? "" : "s") by macOS over memory use") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + " in the last \(recentDays) days"
    }

    /// Empty for a folder that can't be read, which only loses the line about it.
    static func load(now: Date = Date()) -> [Incident] {
        let cutoff = now.addingTimeInterval(-Double(recentDays) * 86_400)
        let folders = ["/Library/Logs/DiagnosticReports", NSHomeDirectory() + "/Library/Logs/DiagnosticReports"]
        return folders.flatMap { folder -> [Incident] in
            let files = (try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return files.filter { file in
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return file.pathExtension == "ips" && (modified ?? .distantPast) >= cutoff
            }.flatMap { file in autoreleasepool { (try? Data(contentsOf: file)).map(parse) ?? [] } }
        }.filter { $0.date >= cutoff }
    }
}

/// What the details panel shows beyond the list's columns.
struct ProcessDetails: Equatable, Sendable {
    var elapsed: TimeInterval
    /// The command line. Shown but never exported, as it can hold secrets.
    var arguments: String

    /// Reads a line of `ps -o etime=,args=`: "2-03:04:05 /bin/thing --flag".
    /// The start time isn't asked for because its format follows the locale.
    init?(psLine: String) {
        let parts = psLine.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1)
        guard let time = parts.first.flatMap({ Self.seconds(String($0)) }) else { return nil }
        elapsed = time
        arguments = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
    }

    static func load(pid: Int) -> ProcessDetails? {
        // ps is setuid root, so this works for every user's processes.
        guard case .success(let output) = CommandRunner.run("/bin/ps", ["-ww", "-o", "etime=,args=", "-p", String(pid)], timeout: 2) else { return nil }
        return ProcessDetails(psLine: output)
    }

    /// Reads "[[days-]hours:]minutes:seconds".
    static func seconds(_ text: String) -> TimeInterval? {
        let dayParts = text.split(separator: "-")
        guard let clock = dayParts.last, dayParts.count <= 2 else { return nil }
        let fields = clock.split(separator: ":").map { Int($0) }
        guard (2...3).contains(fields.count), !fields.contains(nil) else { return nil }
        let seconds = fields.reduce(0) { $0 * 60 + ($1 ?? 0) }
        guard dayParts.count == 2 else { return TimeInterval(seconds) }
        return Int(dayParts[0]).map { TimeInterval($0 * 86_400 + seconds) }
    }

    /// The process's parent, the parent's parent and so on, up to launchd.
    static func ancestors(of pid: Int, in processes: [Int: TopProcess]) -> [TopProcess] {
        var chain: [TopProcess] = []
        var seen: Set<Int> = [pid]
        var next = processes[pid]
        while let current = next {
            let parent = Int(current.sortValues[TopColumn.ppid.rawValue])
            // The kernel is its own parent, and PIDs are reused.
            guard parent > 0, seen.insert(parent).inserted, let process = processes[parent] else { break }
            chain.append(process)
            next = process
        }
        return chain
    }
}

/// The panel under the process list, about the selected process.
@MainActor
final class ProcessDetailsView: NSView {
    private let title = NSTextField(labelWithString: "")
    private let origin = NSTextField(labelWithString: "")
    private let arguments = NSTextField(wrappingLabelWithString: "")
    private(set) var pid: Int?

    init() {
        super.init(frame: .zero)
        title.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        origin.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        arguments.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        arguments.maximumNumberOfLines = 2
        for label in [title, origin, arguments] {
            label.textColor = Palette.text
            label.isSelectable = true
            label.lineBreakMode = .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            // Long command lines mustn't widen the window.
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        arguments.lineBreakMode = .byCharWrapping
        let stack = NSStackView(views: [title, origin, arguments])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            arguments.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        // The labels would otherwise pick light-mode selection colors.
        appearance = NSAppearance(named: .darkAqua)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        Palette.canvas.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }

    /// What the list already knows, until `show` adds the rest.
    func begin(_ process: TopProcess, ancestors: [TopProcess]) {
        pid = process.pid
        title.stringValue = "\(process[.command]) (\(process.pid))"
        let chain = ancestors.map { "\($0[.command]) (\($0.pid))" }.joined(separator: " ‹ ")
        origin.stringValue = chain.isEmpty ? "" : "Started by \(chain)"
        arguments.stringValue = ""
        arguments.toolTip = nil
    }

    func clear() { pid = nil }

    func show(_ details: ProcessDetails?, service: String?, crashes: String?) {
        guard let details else {
            arguments.stringValue = "No more details."
            return
        }
        let start = Date(timeIntervalSinceNow: -details.elapsed)
        var parts = [title.stringValue, "started \(start.formatted(date: .abbreviated, time: .shortened))",
                     "running for \(Format.uptime(seconds: details.elapsed))"]
        if let service { parts.append("service \(service)") }
        if let crashes { parts.append(crashes) }
        title.stringValue = parts.joined(separator: "   ")
        title.toolTip = title.stringValue
        origin.toolTip = origin.stringValue
        arguments.stringValue = String(details.arguments.prefix(2_000))
        arguments.toolTip = String(details.arguments.prefix(4_000))
    }
}
