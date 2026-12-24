import AppKit

/// The log list's columns, in display order.
enum LogColumn: Int, CaseIterable, Sendable {
    case time, level, process, pid, subsystem, category, message

    var title: String {
        switch self {
        case .time: "TIME"
        case .level: "LEVEL"
        case .process: "PROCESS"
        case .pid: "PID"
        case .subsystem: "SUBSYSTEM"
        case .category: "CATEGORY"
        case .message: "MESSAGE"
        }
    }

    /// Like the other lists', these add up to fit the default window.
    var width: CGFloat {
        switch self {
        case .time: 95
        case .level, .pid: 60
        case .process: 160
        case .subsystem: 210
        case .category: 130
        case .message: 625
        }
    }

    /// Header tooltip.
    var help: String {
        switch self {
        case .time: "When it was logged."
        case .level: "Fault: a bug or a serious system problem. Error: something failed. Many errors are routine and harmless."
        case .process: "The program that logged it."
        case .pid: "Its process ID."
        case .subsystem: "The part of the system or app it's about, if given."
        case .category: "A finer grouping within the subsystem."
        case .message: "macOS replaces details it considers private with <private>. Hover over a message to read all of it."
        }
    }

    func text(of event: LogEvent) -> String {
        switch self {
        case .time: event.clock
        case .level: event.level.rawValue
        case .process: event.process
        case .pid: String(event.pid)
        case .subsystem: event.subsystem
        case .category: event.category
        case .message: event.message
        }
    }
}

/// Events over time as stacked bars. Click one to list only its events.
final class LogChartView: NSView {
    var histogram: LogHistogram? { didSet { needsDisplay = true } }
    var selection: Range<TimeInterval>? { didSet { needsDisplay = true } }
    var onSelect: ((Range<TimeInterval>?) -> Void)?

    override var isFlipped: Bool { false }

    private var plot: NSRect {
        NSRect(x: 10, y: 8, width: max(0, bounds.width - 20), height: max(0, bounds.height - 32))
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    override func draw(_ dirtyRect: NSRect) {
        Palette.canvas.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        guard let histogram else { return }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: Palette.text
        ]
        let from = Self.timeFormatter.string(from: Date(timeIntervalSince1970: histogram.start))
        let title = "EVENTS PER \(Int(histogram.barSeconds)) S, FROM \(from)" as NSString
        title.draw(at: NSPoint(x: 10, y: bounds.height - 18), withAttributes: attributes)
        let peak = "peak \(histogram.peak)" as NSString
        let peakWidth = peak.size(withAttributes: attributes).width
        peak.draw(at: NSPoint(x: bounds.width - 10 - peakWidth, y: bounds.height - 18), withAttributes: attributes)

        guard histogram.peak > 0 else { return }
        let slot = plot.width / CGFloat(histogram.bars.count)
        let scale = plot.height / CGFloat(histogram.peak)
        for (index, bar) in histogram.bars.enumerated() where bar.total > 0 {
            let isDimmed = selection.map { !$0.contains(histogram.range(ofBar: index).lowerBound + histogram.barSeconds / 2) } ?? false
            var y = plot.minY
            for (count, level) in [(bar.other, LogLevel.standard), (bar.errors, .error), (bar.faults, .fault)] where count > 0 {
                // At least a pixel, so a lone fault among many errors shows.
                let height = max(1, CGFloat(count) * scale)
                let rect = NSRect(x: plot.minX + CGFloat(index) * slot + 1, y: y, width: max(1, slot - 2), height: height)
                // A translucent halo, like the graph lines' glow.
                Heat.color(level.heat, alpha: isDimmed ? 0.05 : 0.2).setFill()
                rect.insetBy(dx: -1, dy: 0).fill(using: .sourceOver)
                Heat.color(level.heat, alpha: isDimmed ? 0.25 : 0.95).setFill()
                rect.fill(using: .sourceOver)
                y += height
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let histogram, plot.width > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x - plot.minX
        let index = Int(floor(x / (plot.width / CGFloat(histogram.bars.count))))
        // A click on the selected bar, or outside the bars, lists everything again.
        guard histogram.bars.indices.contains(index) else {
            onSelect?(nil)
            return
        }
        let range = histogram.range(ofBar: index)
        onSelect?(range == selection ? nil : range)
    }
}

/// The dashboard's Logs tab: the chart over the list.
@MainActor
final class LogTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    let chart = LogChartView()
    private(set) var query = LogQuery()
    /// Everything read, then what matches the filter, then what's listed.
    private var events: [LogEvent] = []
    private var matching: [LogEvent] = []
    private var listed: [LogEvent] = []
    private var nextID = 1
    private var hasDropped = false
    /// When a finished period ends; nil while live.
    private var chartEnd: TimeInterval?
    private var range: Range<TimeInterval>?
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    /// Called when a click in the chart changed the list.
    var onChange: (() -> Void)?

    var filter = "" {
        didSet {
            guard filter != oldValue else { return }
            matching = Self.filtered(events, by: filter)
            reload()
        }
    }

    override init() {
        super.init()
        for column in LogColumn.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(column.rawValue)))
            tableColumn.title = column.title
            tableColumn.width = column.width
            // Otherwise a narrow window squeezes the last column to nothing.
            if column == .message { tableColumn.minWidth = 200 }
            tableColumn.headerCell.alignment = column == .pid ? .right : .left
            tableColumn.headerToolTip = column.help
            // Newest first, and otherwise A to Z.
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: String(column.rawValue), ascending: column != .time)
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
        table.sortDescriptors = [NSSortDescriptor(key: String(LogColumn.time.rawValue), ascending: false)]
        chart.toolTip = "Green: default level. Yellow: errors. Red: faults. Click a bar to list only its events, and again to list all."
        chart.onSelect = { [weak self] range in
            guard let self else { return }
            self.range = range
            self.reload()
            self.onChange?()
        }
    }

    /// Empties the list for a new query.
    func begin(_ query: LogQuery) {
        self.query = query
        events = []
        matching = []
        hasDropped = false
        range = nil
        chartEnd = query.period == .live ? nil : Date().timeIntervalSince1970
        reload()
    }

    func add(_ new: [LogEvent]) {
        guard !new.isEmpty else {
            // The live chart moves on even when nothing is logged.
            if chartEnd == nil { updateChart() }
            return
        }
        var new = new
        for index in new.indices {
            new[index].id = nextID
            nextID += 1
        }
        events += new
        matching += Self.filtered(new, by: filter)
        if events.count > query.limit {
            hasDropped = true
            events.removeFirst(events.count - query.limit)
            let oldest = events[0].id
            matching.removeAll { $0.id < oldest }
        }
        reload()
    }

    var count: Int { events.count }

    var summary: String {
        let faults = listed.count(where: { $0.level == .fault })
        let errors = listed.count(where: { $0.level == .error })
        let dropped = hasDropped ? "   (newest \(query.limit.formatted()) kept)" : ""
        return "\(listed.count.formatted()) events   \(errors.formatted()) errors   \(faults.formatted()) faults" + dropped
    }

    var exportTable: ExportTable { ExportTable(logs: listed) }

    private func updateChart() {
        chart.histogram = LogHistogram(matching, end: chartEnd ?? Date().timeIntervalSince1970, span: query.period.seconds)
        chart.selection = range
    }

    private func reload() {
        updateChart()
        let selected = listed.indices.contains(table.selectedRow) ? listed[table.selectedRow].id : nil
        // New events push rows down; stay on what's being read, unless that's the top.
        let clip = table.enclosingScrollView?.contentView
        let top = table.rows(in: table.visibleRect).location
        let isAtTop = top <= 0
        let anchor = !isAtTop && listed.indices.contains(top) ? listed[top].id : nil
        let offset = isAtTop ? 0 : table.visibleRect.minY - table.rect(ofRow: top).minY

        let inRange = range.map { range in matching.filter { range.contains($0.time) } } ?? matching
        listed = Self.sorted(inRange, by: table.sortDescriptors.first)
        table.reloadData()

        if let selected, let row = listed.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        if let anchor, let clip, let row = listed.firstIndex(where: { $0.id == anchor }) {
            // The header covers part of the clip view, so move by the difference.
            let delta = table.rect(ofRow: row).minY + offset - table.visibleRect.minY
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + delta))
            table.enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// Matches part of any text, or a whole PID.
    static func filtered(_ events: [LogEvent], by filter: String) -> [LogEvent] {
        guard !filter.isEmpty else { return events }
        let pid = Int(filter)
        return events.filter { event in
            event.pid == pid || [event.message, event.process, event.subsystem, event.category, event.level.rawValue].contains {
                $0.localizedCaseInsensitiveContains(filter)
            }
        }
    }

    /// Ties fall back to the newest first.
    static func sorted(_ events: [LogEvent], by descriptor: NSSortDescriptor?) -> [LogEvent] {
        guard let descriptor, let column = descriptor.key.flatMap(Int.init).flatMap(LogColumn.init(rawValue:)) else { return events }
        func isNewer(_ a: LogEvent, _ b: LogEvent) -> Bool { a.time == b.time ? a.id > b.id : a.time > b.time }
        // A localized comparison of every pair would freeze the window in long lists.
        let keys = column == .time || column == .pid ? [] : events.map { column.text(of: $0).lowercased() }
        return events.indices.sorted { i, j in
            let (a, b) = (events[i], events[j])
            switch column {
            case .time:
                return descriptor.ascending ? isNewer(b, a) : isNewer(a, b)
            case .pid:
                if a.pid == b.pid { return isNewer(a, b) }
                return (a.pid < b.pid) == descriptor.ascending
            default:
                if keys[i] == keys[j] { return isNewer(a, b) }
                return (keys[i] < keys[j]) == descriptor.ascending
            }
        }.map { events[$0] }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { listed.count }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        reload()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = TintedRowView()
        // Only faults: with errors tinted too, the usual list would be all yellow.
        if listed[row].level == .fault { view.tint = Heat.background(1) }
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier,
              let column = Int(identifier.rawValue).flatMap(LogColumn.init(rawValue:)) else { return nil }
        let label = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? {
            let new = NSTextField(labelWithString: "")
            new.identifier = identifier
            new.lineBreakMode = .byTruncatingTail
            new.maximumNumberOfLines = 1
            return new
        }()
        let event = listed[row]
        let text = column.text(of: event)
        // Messages can run to pages; the row only has room for one line.
        let line = column == .message ? String(text.prefix(400)).components(separatedBy: .newlines).joined(separator: " ") : text
        label.attributedStringValue = NeonText.make(line, heat: event.level.heat, font: font, alignsRight: column == .pid)
        label.toolTip = column == .message || column == .subsystem ? String(text.prefix(4_000)) : nil
        return label
    }
}

/// A list's right-click menu, for now with just "Show Logs".
@MainActor
final class ListMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let programName: () -> String?
    private let onShowLogs: (String) -> Void

    /// `programName` gives the clicked row's program, or nil if it has none.
    init(programName: @escaping () -> String?, onShowLogs: @escaping (String) -> Void) {
        self.programName = programName
        self.onShowLogs = onShowLogs
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Reads the row now, since the lists refresh while the menu is open.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let name = programName(), !name.isEmpty else { return }
        let item = NSMenuItem(title: "Show Logs of “\(name)”", action: #selector(showLogs), keyEquivalent: "")
        item.target = self
        item.representedObject = name
        menu.addItem(item)
    }

    @objc private func showLogs(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String else { return }
        onShowLogs(name)
    }
}
