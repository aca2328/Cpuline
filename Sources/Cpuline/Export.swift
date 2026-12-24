import Foundation

/// One exported cell. Numbers stay numbers, so a spreadsheet can add them up.
enum ExportValue: Equatable, Sendable, Encodable {
    case text(String)
    case number(Double)
    case empty

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .number(let number): try container.encode(number)
        case .empty: try container.encodeNil()
        }
    }
}

/// Raw values are the file extensions.
enum ExportFormat: String, CaseIterable, Sendable {
    case csv, json, jsonLines = "jsonl", syslog = "log"

    var title: String {
        switch self {
        case .csv: "CSV"
        case .json: "JSON"
        case .jsonLines: "JSON Lines"
        case .syslog: "Syslog Text"
        }
    }
}

/// A list ready to be written to a file. Each row has one value per column.
struct ExportTable: Equatable, Sendable {
    var columns: [String]
    var rows: [[ExportValue]]
    /// The rows as plain text, for lists that have such a form.
    var lines: [String] = []

    func data(as format: ExportFormat) throws -> Data {
        switch format {
        case .csv:
            return Data(csv.utf8)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(rows.map(object))
        case .jsonLines:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try rows.reduce(into: Data()) { data, row in
                data += try encoder.encode(object(row))
                data.append(0x0A)
            }
        case .syslog:
            return Data(lines.map { $0 + "\n" }.joined().utf8)
        }
    }

    private func object(_ row: [ExportValue]) -> [String: ExportValue] {
        Dictionary(zip(columns, row), uniquingKeysWith: { first, _ in first })
    }

    /// RFC 4180: comma-separated, CRLF line ends, quotes only where needed.
    var csv: String {
        let lines = [columns.map(Self.quoted)] + rows.map { $0.map(Self.csvField) }
        return lines.map { $0.joined(separator: ",") + "\r\n" }.joined()
    }

    private static func csvField(_ value: ExportValue) -> String {
        switch value {
        case .empty: return ""
        case .number(let number): return Int(exactly: number).map(String.init) ?? String(number)
        case .text(let text):
            // Any program can pick its own name, and a spreadsheet runs text
            // that starts like a formula. The apostrophe makes it plain text.
            let isFormula = text.unicodeScalars.first.map { "=+-@\t\r".unicodeScalars.contains($0) } ?? false
            return quoted(isFormula ? "'" + text : text)
        }
    }

    private static func quoted(_ text: String) -> String {
        // Scalars, because Swift treats "\r\n" as one character equal to neither.
        guard text.unicodeScalars.contains(where: { ",\"\r\n".unicodeScalars.contains($0) }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Such as "Cpuline-processes-2026-12-23-144501.csv", in local time.
    static func fileName(for list: String, format: ExportFormat, date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Cpuline-\(list)-\(formatter.string(from: date)).\(format.rawValue)"
    }
}

extension ExportTable {
    /// Every column of the process list, in display order.
    init(processes: [TopProcess]) {
        columns = TopColumn.allCases.map(\.exportName)
        rows = processes.map { process in TopColumn.allCases.map { $0.exportValue(of: process) } }
    }
}

extension TopColumn {
    /// Column names in exported files. Scripts may rely on them, so don't rename them.
    var exportName: String {
        switch self {
        case .category: "category"
        case .pid: "pid"
        case .command: "command"
        case .cpu: "cpu_percent"
        case .ipc: "ipc"
        case .time: "cpu_time_seconds"
        case .threads: "threads"
        case .ports: "ports"
        case .memory: "memory_bytes"
        case .compressed: "compressed_bytes"
        case .growth: "memory_growth_bytes"
        case .ppid: "ppid"
        case .state: "state"
        case .idleWakeups: "idle_wakeups"
        case .switchRate: "context_switches_per_second"
        case .faultRate: "page_faults_per_second"
        case .pageinRate: "page_ins_per_second"
        case .limits: "limits_exceeded"
        case .user: "user"
        }
    }

    /// A blank in the list means not known, so it exports as empty, not 0.
    func exportValue(of process: TopProcess) -> ExportValue {
        let text = process[self]
        if text.isEmpty { return .empty }
        return isText || self == .limits ? .text(text) : .number(process.sortValues[rawValue])
    }
}
