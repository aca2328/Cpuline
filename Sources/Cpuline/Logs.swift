import Foundation

enum LogLevel: String, Sendable {
    case debug = "Debug", info = "Info", standard = "Default", error = "Error", fault = "Fault"

    /// On the same scale as the lists' heat.
    var heat: Double {
        switch self {
        case .debug, .info, .standard: 0
        case .error: 0.5
        case .fault: 1
        }
    }
}

/// One message from macOS's unified log.
struct LogEvent: Equatable, Sendable {
    /// Counts up in the order events were read. Set by `LogTableController`.
    var id = 0
    /// Seconds since 1970.
    var time: TimeInterval
    /// As the log writes it: "2026-12-23 14:43:23.295411+0100".
    var timestamp: String
    var level: LogLevel
    var process: String
    var pid: Int
    var subsystem: String
    var category: String
    var message: String

    /// Reads one line of `log … --style ndjson`. Nil for the header and
    /// trailer lines and for records that aren't messages.
    init?(line: Data) {
        guard line.first == UInt8(ascii: "{"),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["eventType"] as? String == "logEvent",
              let timestamp = object["timestamp"] as? String,
              let time = Self.seconds(timestamp) else { return nil }
        self.time = time
        self.timestamp = timestamp
        level = (object["messageType"] as? String).flatMap(LogLevel.init(rawValue:)) ?? .standard
        process = (object["processImagePath"] as? String).map { ($0 as NSString).lastPathComponent } ?? ""
        pid = object["processID"] as? Int ?? 0
        subsystem = object["subsystem"] as? String ?? ""
        category = object["category"] as? String ?? ""
        message = object["eventMessage"] as? String ?? ""
    }

    /// The time of day, to the millisecond.
    var clock: String { String(timestamp.dropFirst(11).prefix(12)) }

    /// By hand, because an hour can hold 40,000 events and `DateFormatter`
    /// takes about as long as reading them.
    static func seconds(_ timestamp: String) -> TimeInterval? {
        let bytes = Array(timestamp.utf8)
        guard bytes.count >= 24 else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in bytes[range] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        // The offset is always the last five characters.
        let zone = bytes.count - 5
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              bytes[19] == UInt8(ascii: "."), zone > 20, let fraction = number(20..<zone),
              let zoneHours = number(zone + 1..<zone + 3), let zoneMinutes = number(zone + 3..<zone + 5),
              (1...12).contains(month) else { return nil }
        // Days since 1970, counting years from March so leap days come last.
        let shiftedYear = month > 2 ? year : year - 1
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let leapDays = shiftedYear / 4 - shiftedYear / 100 + shiftedYear / 400
        let days = 365 * shiftedYear + leapDays + dayOfYear - 719_468
        let offset = (zoneHours * 3_600 + zoneMinutes * 60) * (bytes[zone] == UInt8(ascii: "-") ? -1 : 1)
        let whole = days * 86_400 + hour * 3_600 + minute * 60 + second - offset
        return TimeInterval(whole) + TimeInterval(fraction) / pow(10, TimeInterval(zone - 20))
    }

    /// Laid out like `log show --style syslog`, on one line.
    var syslogLine: String {
        let source = subsystem.isEmpty && category.isEmpty ? "" : " [\(subsystem):\(category)]"
        let text = message.components(separatedBy: .newlines).joined(separator: " ")
        return "\(timestamp)  localhost \(process)[\(pid)]: <\(level.rawValue)>\(source) \(text)"
    }
}

extension ExportTable {
    init(logs: [LogEvent]) {
        // Scripts may rely on these names, so don't rename them.
        columns = ["timestamp", "level", "process", "pid", "subsystem", "category", "message"]
        rows = logs.map { event in
            func text(_ value: String) -> ExportValue { value.isEmpty ? .empty : .text(value) }
            return [.text(event.timestamp), .text(event.level.rawValue), text(event.process), .number(Double(event.pid)),
                    text(event.subsystem), text(event.category), text(event.message)]
        }
        lines = logs.map(\.syslogLine)
    }
}

/// What to ask `/usr/bin/log` for.
struct LogQuery: Equatable, Sendable {
    enum Levels: Int, CaseIterable, Sendable {
        case errors, faults, all

        var title: String {
            switch self {
            case .errors: "Errors and faults"
            case .faults: "Faults only"
            case .all: "All levels"
            }
        }

        var predicate: String? {
            switch self {
            case .errors: "messageType == error OR messageType == fault"
            case .faults: "messageType == fault"
            case .all: nil
            }
        }
    }

    enum Period: Int, CaseIterable, Sendable {
        case live, fiveMinutes, fifteenMinutes, hour

        var title: String {
            switch self {
            case .live: "Live"
            case .fiveMinutes: "Last 5 minutes"
            case .fifteenMinutes: "Last 15 minutes"
            case .hour: "Last hour"
            }
        }

        /// The time the chart covers.
        var seconds: TimeInterval {
            switch self {
            case .live, .fiveMinutes: 300
            case .fifteenMinutes: 900
            case .hour: 3_600
            }
        }
    }

    var levels = Levels.errors
    var period = Period.fiveMinutes

    /// Five minutes of every level is already around 80,000 events and 90 MB.
    var isTooLarge: Bool { levels == .all && period.seconds > 300 }

    /// The newest events kept in memory; older ones are dropped.
    var limit: Int { period == .live ? 20_000 : 50_000 }

    var arguments: [String] {
        let source = period == .live
            ? ["stream", "--level", "default"]
            : ["show", "--last", "\(Int(period.seconds / 60))m"]
        return source + ["--style", "ndjson"] + (levels.predicate.map { ["--predicate", $0] } ?? [])
    }
}

/// Cuts a stream of bytes into lines.
struct LineBuffer: Sendable {
    private var rest = Data()

    mutating func append(_ data: Data) -> [Data] {
        rest.append(data)
        var lines: [Data] = []
        var start = rest.startIndex
        while let newline = rest[start...].firstIndex(of: 0x0A) {
            lines.append(rest[start..<newline])
            start = newline + 1
        }
        rest = Data(rest[start...])
        return lines
    }
}

/// Event counts by level over time, for the chart.
struct LogHistogram: Equatable, Sendable {
    struct Bar: Equatable, Sendable {
        var other = 0
        var errors = 0
        var faults = 0
        var total: Int { other + errors + faults }
    }

    static let barCount = 60

    var start: TimeInterval
    var barSeconds: TimeInterval
    var bars: [Bar]

    var peak: Int { bars.map(\.total).max() ?? 0 }

    /// Ends at the first whole bar after `end`, so that bars keep their
    /// counts while a live chart moves on.
    init(_ events: [LogEvent], end: TimeInterval, span: TimeInterval) {
        barSeconds = span / Double(Self.barCount)
        start = (floor(end / barSeconds) + 1) * barSeconds - span
        bars = Array(repeating: Bar(), count: Self.barCount)
        for event in events {
            let index = Int(floor((event.time - start) / barSeconds))
            guard bars.indices.contains(index) else { continue }
            switch event.level {
            case .fault: bars[index].faults += 1
            case .error: bars[index].errors += 1
            default: bars[index].other += 1
            }
        }
    }

    func range(ofBar index: Int) -> Range<TimeInterval> {
        let from = start + Double(index) * barSeconds
        return from..<from + barSeconds
    }
}

/// One run of `/usr/bin/log`. Its output is parsed as it arrives, off the main
/// thread, and collected with `drain`.
final class LogStream: @unchecked Sendable {
    struct Batch: Sendable {
        var events: [LogEvent]
        /// True once, after the last events.
        var isFinished: Bool
        /// Why the command stopped, if it failed.
        var error: String?
    }

    private let process = Process()
    private let limit: Int
    private let lock = NSLock()
    // All guarded by `lock`.
    private var pending: [LogEvent] = []
    private var isAtEnd = false
    private var hasExited = false
    private var error: String?

    init(_ query: LogQuery) {
        limit = query.limit
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = query.arguments
    }

    func start() {
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        // Only ever touched by the handler, which runs one call at a time.
        nonisolated(unsafe) var buffer = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            // JSONSerialization autoreleases a lot, over tens of megabytes.
            autoreleasepool {
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    self?.markEnd()
                    return
                }
                self?.add(buffer.append(data).compactMap(LogEvent.init(line:)))
            }
        }
        process.terminationHandler = { [weak self] process in
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let error = process.terminationStatus == 0 ? nil : (text.isEmpty ? "exit \(process.terminationStatus)" : text)
            self?.markExit(error)
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            markEnd()
            markExit(error.localizedDescription)
        }
    }

    private func markEnd() {
        lock.withLock { isAtEnd = true }
    }

    private func markExit(_ error: String?) {
        lock.withLock {
            hasExited = true
            self.error = error
        }
    }

    private func add(_ events: [LogEvent]) {
        lock.withLock {
            pending += events
            // Not on every call, as dropping from the front moves the rest.
            if pending.count > limit * 2 { pending.removeFirst(pending.count - limit) }
        }
    }

    /// The events since the last call.
    func drain() -> Batch {
        lock.withLock {
            defer { pending = [] }
            return Batch(events: pending, isFinished: isAtEnd && hasExited, error: error)
        }
    }

    func stop() {
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        if process.isRunning { process.terminate() }
    }

    /// Standard accounts can't read the log.
    static var isAdmin: Bool {
        var groups = [gid_t](repeating: 0, count: 64)
        let count = getgroups(Int32(groups.count), &groups)
        return count > 0 && groups.prefix(Int(count)).contains(80)
    }
}
