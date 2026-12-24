@preconcurrency import Darwin
import AppKit

/// Where the Mac's memory went, as Activity Monitor divides it.
struct MemoryStats: Equatable, Sendable {
    enum Pressure: Int, Sendable {
        // The values of kern.memorystatus_vm_pressure_level.
        case normal = 1, warning = 2, critical = 4

        var title: String {
            switch self {
            case .normal: "Normal"
            case .warning: "Warning"
            case .critical: "Critical"
            }
        }

        /// On the same scale as the lists' heat.
        var heat: Double {
            switch self {
            case .normal: 0
            case .warning: 0.5
            case .critical: 1
            }
        }
    }

    // In bytes.
    var app: Double
    var wired: Double
    var compressed: Double
    var cached: Double
    var free: Double
    var swapUsed: Double
    /// Running totals since the Mac started.
    var swappedIn: Double
    var swappedOut: Double
    /// Nil if macOS doesn't say.
    var pressure: Pressure?

    /// These don't quite add up to the installed memory: about 3% on an M4
    /// is set aside before macOS counts its pages.
    init(_ pages: vm_statistics64, pageSize: Double, swapUsed: Double, pressure: Pressure?) {
        func bytes(_ count: natural_t) -> Double { Double(count) * pageSize }
        // Apps can give purgeable memory back at any time, so it counts as cached.
        let purgeable = bytes(pages.purgeable_count)
        app = max(0, bytes(pages.internal_page_count) - purgeable)
        wired = bytes(pages.wire_count)
        compressed = bytes(pages.compressor_page_count)
        cached = bytes(pages.external_page_count) + purgeable
        // Pages read ahead from disk are in both the free and external counts.
        free = max(0, bytes(pages.free_count) - bytes(pages.speculative_count))
        swappedIn = Double(pages.swapins) * pageSize
        swappedOut = Double(pages.swapouts) * pageSize
        self.swapUsed = swapUsed
        self.pressure = pressure
    }

    static func read() -> MemoryStats? {
        var pages = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &pages) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let hasSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
        return MemoryStats(pages, pageSize: Double(getpagesize()), swapUsed: hasSwap ? Double(swap.xsu_used) : 0,
                           pressure: sysctlInt("kern.memorystatus_vm_pressure_level").flatMap(Pressure.init(rawValue:)))
    }
}

extension Format {
    /// Such as "802M" or "4.3G", like top.
    static func bytes(_ bytes: Double) -> String {
        if bytes >= 1_073_741_824 { return String(format: "%.1fG", bytes / 1_073_741_824) }
        if bytes >= 1_048_576 { return "\(Int((bytes / 1_048_576).rounded()))M" }
        return bytes >= 1_024 ? "\(Int((bytes / 1_024).rounded()))K" : "\(Int(bytes))B"
    }

    static func signedBytes(_ change: Double) -> String {
        change == 0 ? "0" : (change < 0 ? "-" : "+") + bytes(abs(change))
    }
}

/// How much each process's memory changed since the window opened, or since
/// the process was first seen after that.
struct MemoryGrowth: Sendable {
    private struct Start: Sendable {
        var command: String
        var memory: Double
    }

    private var starts: [Int: Start] = [:]

    mutating func update(_ processes: inout [TopProcess]) {
        var current: [Int: Start] = [:]
        for index in processes.indices {
            let process = processes[index]
            let memory = process.sortValues[TopColumn.memory.rawValue]
            // Another command under the same PID is a new process.
            let known = starts[process.pid].flatMap { $0.command == process[.command] ? $0 : nil }
            let start = known ?? Start(command: process[.command], memory: memory)
            current[process.pid] = start
            processes[index].set(.growth, Format.signedBytes(memory - start.memory))
        }
        starts = current
    }
}

/// The strip between the graphs and the lists: memory by kind, swap and pressure.
final class MemoryBarView: NSView {
    private var stats: MemoryStats?
    private var swapRates: (into: Double, out: Double)?
    private var time: TimeInterval = 0
    private let physicalMemory = Double(ProcessInfo.processInfo.physicalMemory)
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        toolTip = """
        App: memory programs are using. Wired: memory macOS can't move or compress. \
        Compressed: what idle memory was squeezed into. Cached: files kept for speed, given back when needed.
        Swap: memory moved to disk. Steady swapping in and out, or pressure above Normal, means the Mac is short of memory. \
        Little free memory by itself is fine.
        """
    }

    required init?(coder: NSCoder) { nil }

    func show(_ new: MemoryStats, at now: TimeInterval) {
        if let stats, now > time {
            swapRates = (max(0, new.swappedIn - stats.swappedIn) / (now - time), max(0, new.swappedOut - stats.swappedOut) / (now - time))
        }
        stats = new
        time = now
        setAccessibilityLabel((["Memory"] + parts(new).map { "\($0.name) \(Format.bytes($0.bytes))" } + [swapText(new), pressureText(new)])
            .joined(separator: ", "))
        needsDisplay = true
    }

    private func parts(_ stats: MemoryStats) -> [(name: String, bytes: Double, color: NSColor)] {
        [("App", stats.app, Palette.blue), ("Wired", stats.wired, Palette.pink), ("Compressed", stats.compressed, .systemYellow),
         ("Cached", stats.cached, .systemTeal), ("Free", stats.free, Palette.track)]
    }

    private func swapText(_ stats: MemoryStats) -> String {
        let rates = swapRates.map { "   in \(Format.bytes($0.into))/s   out \(Format.bytes($0.out))/s" } ?? ""
        return "Swap \(Format.bytes(stats.swapUsed))" + rates
    }

    private func pressureText(_ stats: MemoryStats) -> String { "Pressure \(stats.pressure?.title ?? "-")" }

    override func draw(_ dirtyRect: NSRect) {
        Palette.canvas.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        guard let stats else { return }

        func text(_ string: String, _ color: NSColor = Palette.text) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: Self.font, .foregroundColor: color])
        }
        let textY = bounds.height - 21
        // From the right first: in a narrow window the legend gives way.
        let pressure = text(pressureText(stats), Heat.color(stats.pressure?.heat ?? 0))
        var right = bounds.width - 12 - pressure.size().width
        pressure.draw(at: NSPoint(x: right, y: textY))
        let swap = text(swapText(stats))
        right -= swap.size().width + 20
        swap.draw(at: NSPoint(x: right, y: textY))

        var x: CGFloat = 12
        for part in parts(stats) {
            let label = text("\(part.name) \(Format.bytes(part.bytes))")
            guard x + 12 + label.size().width < right - 12 else { break }
            part.color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: textY + 3, width: 8, height: 8)).fill()
            label.draw(at: NSPoint(x: x + 12, y: textY))
            x += 12 + label.size().width + 14
        }

        let bar = NSRect(x: 12, y: 9, width: max(0, bounds.width - 24), height: 8)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bar, xRadius: 4, yRadius: 4).addClip()
        Palette.track.setFill()
        bar.fill(using: .sourceOver)
        var barX = bar.minX
        for part in parts(stats) where part.name != "Free" {
            let width = bar.width * CGFloat(part.bytes / physicalMemory)
            part.color.setFill()
            NSRect(x: barX, y: bar.minY, width: width, height: bar.height).fill(using: .sourceOver)
            barX += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}
