import AppKit

/// The service list's columns, in display order.
enum ServiceColumn: Int, CaseIterable, Sendable {
    case label, state, pid, lastExit, kind, starts, cpu, memory, origin, program

    var title: String {
        switch self {
        case .label: "SERVICE"
        case .state: "STATE"
        case .pid: "PID"
        case .lastExit: "LAST EXIT"
        case .kind: "TYPE"
        case .starts: "STARTS"
        case .cpu: "%CPU"
        case .memory: "MEM"
        case .origin: "ORIGIN"
        case .program: "PROGRAM"
        }
    }

    /// Like the process list's, these add up to fit the default window.
    var width: CGFloat {
        switch self {
        case .label: 330
        case .state, .lastExit: 80
        case .pid, .cpu, .memory: 60
        case .kind: 65
        case .starts: 190
        case .origin: 85
        case .program: 310
        }
    }

    /// Header tooltip.
    var help: String {
        switch self {
        case .label: "The name launchd knows the service by."
        case .state: "Failed: not running, and its last run ended with an error code or a crash. Idle: loaded and waiting for something to start it. Not loaded: installed, but launchd isn't managing it in this session."
        case .pid: "Process ID, while running."
        case .lastExit: "How the previous run ended: 0 is success, another number an error code, SIG… the signal that stopped it, Jetsam a kill by macOS, usually to free memory, Idle exit a stop by macOS because it was idle. Blank if it never exited. A running service can show an old one."
        case .kind: "Daemons run for the whole Mac, agents for the logged-in user."
        case .starts: "What makes macOS start it, from its plist."
        case .cpu: "CPU use of the service's own process, as in the process list: 100% is one full core."
        case .memory: "Memory use of the service's own process, as in the process list."
        case .origin: "Apple, App (registered from inside an app) or Third-party, worked out from where its plist or program is."
        case .program: "The program it runs."
        }
    }

    var isText: Bool { ![.pid, .cpu, .memory].contains(self) }

    /// Column names in exported files. Scripts may rely on them, so don't rename them.
    var exportName: String {
        switch self {
        case .label: "label"
        case .state: "state"
        case .pid: "pid"
        case .lastExit: "last_exit"
        case .kind: "type"
        case .starts: "starts"
        case .cpu: "cpu_percent"
        case .memory: "memory_bytes"
        case .origin: "origin"
        case .program: "program"
        }
    }
}

/// A service with its process's figures, if it's running and top has seen it.
struct ServiceRow: Equatable, Sendable {
    var entry: ServiceEntry
    var process: TopProcess?

    subscript(column: ServiceColumn) -> String {
        switch column {
        case .label: entry.label
        case .state: entry.state.title
        case .pid: entry.pid.map(String.init) ?? ""
        case .lastExit: entry.lastExit
        case .kind: entry.kind.rawValue
        case .starts: entry.starts
        case .cpu: process?[.cpu] ?? ""
        case .memory: process?[.memory] ?? ""
        case .origin: entry.origin.rawValue
        case .program: entry.program
        }
    }

    /// Nil for text, and for numbers that aren't known.
    func number(_ column: ServiceColumn) -> Double? {
        switch column {
        case .pid: entry.pid.map(Double.init)
        case .cpu: process?.sortValues[TopColumn.cpu.rawValue]
        case .memory: process?.sortValues[TopColumn.memory.rawValue]
        default: nil
        }
    }

    func exportValue(_ column: ServiceColumn) -> ExportValue {
        if !column.isText { return number(column).map(ExportValue.number) ?? .empty }
        let text = self[column]
        return text.isEmpty || (column == .state && entry.state == .unknown) ? .empty : .text(text)
    }
}

extension ExportTable {
    /// Every column of the service list, then where each one is defined.
    init(services: [ServiceRow]) {
        columns = ServiceColumn.allCases.map(\.exportName) + ["plist"]
        rows = services.map { row in
            ServiceColumn.allCases.map(row.exportValue) + [row.entry.plistPath.isEmpty ? .empty : .text(row.entry.plistPath)]
        }
    }
}

/// The dashboard's service list. Keeps the selection across refreshes.
@MainActor
final class ServiceTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    private var entries: [ServiceEntry] = []
    private var processes: [Int: TopProcess] = [:]
    private var rows: [ServiceRow] = []
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private let physicalMemory = Double(ProcessInfo.processInfo.physicalMemory)

    var filter = "" {
        didSet { if filter != oldValue { reload() } }
    }
    /// Apple's own services outnumber the rest by far, so they start hidden.
    var showsApple = false {
        didSet { if showsApple != oldValue { reload() } }
    }

    override init() {
        super.init()
        for column in ServiceColumn.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(column.rawValue)))
            tableColumn.title = column.title
            tableColumn.width = column.width
            // Otherwise a narrow window squeezes the last column to nothing.
            if column == .program { tableColumn.minWidth = 150 }
            tableColumn.headerCell.alignment = column.isText ? .left : .right
            tableColumn.headerToolTip = column.help
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: String(column.rawValue), ascending: column.isText)
            table.addTableColumn(tableColumn)
        }
        table.dataSource = self
        table.delegate = self
        // As in the process list.
        table.style = .plain
        table.intercellSpacing = NSSize(width: 4, height: 0)
        table.rowHeight = 18
        table.backgroundColor = Palette.canvas
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.sortDescriptors = [NSSortDescriptor(key: String(ServiceColumn.state.rawValue), ascending: true)]
    }

    func show(_ entries: [ServiceEntry]) {
        self.entries = entries
        reload()
    }

    func update(_ processes: [TopProcess]) {
        self.processes = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, last in last })
        // Nothing to redraw for while the process list is showing instead.
        if table.enclosingScrollView?.isHidden == false { reload() }
    }

    func reload() {
        let selected = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].entry.id : nil
        let all = entries.map { entry in ServiceRow(entry: entry, process: entry.pid.flatMap { processes[$0] }) }
        rows = Self.sorted(Self.filtered(all, by: filter, showsApple: showsApple), by: table.sortDescriptors.first)
        table.reloadData()
        if let selected, let index = rows.firstIndex(where: { $0.entry.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
    }

    var exportTable: ExportTable { ExportTable(services: rows) }

    /// The program behind the row that was right-clicked.
    var clickedProgram: String? {
        guard rows.indices.contains(table.clickedRow) else { return nil }
        let row = rows[table.clickedRow]
        return row.process?[.command] ?? (row.entry.program as NSString).lastPathComponent
    }

    /// Such as "38 services   12 running   1 failed", for the listed ones.
    var summary: String {
        let running = rows.count(where: { $0.entry.state == .running })
        let failed = rows.count(where: { $0.entry.state == .failed })
        return "\(rows.count) services   \(running) running   \(failed) failed"
    }

    /// Matches part of any text column, or a whole PID.
    static func filtered(_ rows: [ServiceRow], by filter: String, showsApple: Bool) -> [ServiceRow] {
        rows.filter { row in
            guard showsApple || row.entry.origin != .apple else { return false }
            guard !filter.isEmpty else { return true }
            return row[.pid] == filter || ServiceColumn.allCases.contains {
                $0.isText && row[$0].localizedCaseInsensitiveContains(filter)
            }
        }
    }

    /// Ties fall back to the name. Unknown numbers sort below 0.
    static func sorted(_ rows: [ServiceRow], by descriptor: NSSortDescriptor?) -> [ServiceRow] {
        guard let descriptor, let column = descriptor.key.flatMap(Int.init).flatMap(ServiceColumn.init(rawValue:)) else { return rows }
        func compare<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
            x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        }
        return rows.sorted { a, b in
            let order: ComparisonResult
            if column == .state {
                order = compare(a.entry.state.rawValue, b.entry.state.rawValue)
            } else if column.isText {
                order = a[column].localizedCaseInsensitiveCompare(b[column])
            } else {
                order = compare(a.number(column) ?? -1, b.number(column) ?? -1)
            }
            if order == .orderedSame { return a.entry.id.localizedCaseInsensitiveCompare(b.entry.id) == .orderedAscending }
            return descriptor.ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        reload()
    }

    /// Nil for a service that isn't running, which is drawn in gray.
    private func heat(of row: ServiceRow) -> Double? {
        switch row.entry.state {
        case .failed: 1
        case .running: row.process.map { Heat.score(of: $0, physicalMemory: physicalMemory) } ?? 0
        default: nil
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = TintedRowView()
        if let heat = heat(of: rows[row]) { view.tint = Heat.background(heat) }
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier,
              let column = Int(identifier.rawValue).flatMap(ServiceColumn.init(rawValue:)) else { return nil }
        let label = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? {
            let new = NSTextField(labelWithString: "")
            new.identifier = identifier
            new.lineBreakMode = .byTruncatingTail
            return new
        }()
        let service = rows[row]
        label.attributedStringValue = NeonText.make(service[column], heat: heat(of: service), font: font, alignsRight: !column.isText)
        // Long names and paths get cut off.
        label.toolTip = column == .label || column == .program || column == .starts ? service[column] : nil
        return label
    }
}
