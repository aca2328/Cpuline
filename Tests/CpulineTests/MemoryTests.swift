import AppKit
import Testing
@testable import Cpuline

struct MemoryTests {
    private func process(_ pid: Int, memory: String, ppid: Int = 1, command: String = "thing") -> TopProcess {
        TopProcess(line: "\(pid)  0.0  00:24.75 16     101    \(memory)    16M    \(ppid) sleeping 5824       me               0         0         1000       2000      30      \(command)")!
    }

    // MARK: - Memory bar

    @Test func dividesMemoryLikeActivityMonitor() {
        // Page counts read on a 16 GB M4.
        var pages = vm_statistics64()
        pages.free_count = 5_182 + 9_647
        pages.speculative_count = 9_647
        pages.internal_page_count = 283_032
        pages.external_page_count = 273_760
        pages.purgeable_count = 136
        pages.wire_count = 150_908
        pages.compressor_page_count = 302_239
        pages.swapouts = 2
        let stats = MemoryStats(pages, pageSize: 16_384, swapUsed: 0, pressure: .normal)
        #expect(stats.app == 282_896 * 16_384)
        #expect(stats.cached == 273_896 * 16_384)
        #expect(stats.free == 5_182 * 16_384)
        #expect(stats.swappedOut == 32_768)
        let total = stats.app + stats.wired + stats.compressed + stats.cached + stats.free
        let installed: Double = 17_179_869_184
        #expect(total < installed)
        #expect(total > installed * 0.95)
    }

    @Test func readsThisMac() throws {
        let stats = try #require(MemoryStats.read())
        #expect(stats.wired > 0)
        #expect(stats.pressure != nil)
    }

    @Test func writesByteCounts() {
        #expect(Format.bytes(0) == "0B")
        #expect(Format.bytes(20_480) == "20K")
        #expect(Format.bytes(802 * 1_048_576) == "802M")
        #expect(Format.signedBytes(-3 * 1_048_576) == "-3M")
        #expect(Format.signedBytes(3 * 1_048_576) == "+3M")
        #expect(Format.signedBytes(0) == "0")
    }

    // MARK: - Growth

    @Test func growthCountsFromTheFirstSample() {
        var growth = MemoryGrowth()
        var first = [process(10, memory: "20M")]
        growth.update(&first)
        #expect(first[0][.growth] == "0")
        var second = [process(10, memory: "50M"), process(11, memory: "5M")]
        growth.update(&second)
        #expect(second[0][.growth] == "+30M")
        #expect(second[0].sortValues[TopColumn.growth.rawValue] == 30 * 1_048_576)
        #expect(second[1][.growth] == "0")
        var third = [process(10, memory: "12M")]
        growth.update(&third)
        #expect(third[0][.growth] == "-8M")
        #expect(third[0].sortValues[TopColumn.growth.rawValue] == -8 * 1_048_576)
    }

    @Test func aReusedPIDStartsOver() {
        var growth = MemoryGrowth()
        var first = [process(10, memory: "20M")]
        growth.update(&first)
        var second = [process(10, memory: "50M", command: "other")]
        growth.update(&second)
        #expect(second[0][.growth] == "0")
    }

    // MARK: - Details

    @Test func readsElapsedTimeAndArguments() throws {
        let details = try #require(ProcessDetails(psLine: "02-03:04:05 /bin/thing --flag  \"a b\"\n"))
        #expect(details.elapsed == 183_845)
        #expect(details.arguments == "/bin/thing --flag  \"a b\"")
        #expect(ProcessDetails.seconds("04:05") == 245)
        #expect(ProcessDetails.seconds("1:04:05") == 3_845)
        #expect(ProcessDetails.seconds("nope") == nil)
        #expect(ProcessDetails(psLine: "") == nil)
    }

    @Test func ancestorsStopAtLaunchdAndInLoops() {
        let tree = [process(1, memory: "1M", ppid: 0), process(5, memory: "1M", ppid: 1), process(9, memory: "1M", ppid: 5),
                    process(20, memory: "1M", ppid: 21), process(21, memory: "1M", ppid: 20)]
        let byPID = Dictionary(uniqueKeysWithValues: tree.map { ($0.pid, $0) })
        #expect(ProcessDetails.ancestors(of: 9, in: byPID).map(\.pid) == [5, 1])
        #expect(ProcessDetails.ancestors(of: 20, in: byPID).map(\.pid) == [21])
        #expect(ProcessDetails.ancestors(of: 99, in: byPID).isEmpty)
    }

    @Test func readsCrashAndLowMemoryReports() {
        let crash = "{\"app_name\":\"Thing\",\"timestamp\":\"2026-12-23 14:43:23.00 +0100\",\"bug_type\":\"309\"}\n{\"pid\":1}"
        let survived = "{\"app_name\":\"Agent\",\"timestamp\":\"2026-12-23 14:43:23.00 +0100\",\"bug_type\":\"309\",\"is_simulated\":1}\n{\"pid\":2}"
        let kills = "{\"timestamp\":\"2026-12-23 14:43:23.00 +0100\",\"bug_type\":\"298\"}\n"
            + "{\"processes\":[{\"name\":\"Big\",\"reason\":\"per-process-limit\"},{\"name\":\"Small\"}]}"
        let other = "{\"timestamp\":\"2026-12-23 14:43:23.00 +0100\",\"bug_type\":\"1\"}\n{}"
        let incidents = [crash, survived, kills, other, "junk"].flatMap { CrashReports.parse(Data($0.utf8)) }
        #expect(incidents.map(\.program) == ["Thing", "Big"])
        #expect(incidents.map(\.kind) == [.crash, .lowMemory])
        #expect(CrashReports.summary(of: "Thing", in: incidents) == "1 crash report in the last 7 days")
        #expect(CrashReports.summary(of: "Big", in: incidents) == "stopped 1 time by macOS over memory use in the last 7 days")
        #expect(CrashReports.summary(of: "Small", in: incidents) == nil)
    }
}
