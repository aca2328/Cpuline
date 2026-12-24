import Foundation
import Testing
@testable import Cpuline

struct ServiceTests {
    // Laid out like real `launchctl print system` output on macOS 27.
    private let output = """
    system = {
    \ttype = system
    \tservices = {
    \t\t       0      - \tcom.example.waiting
    \t\t       0     78 \tcom.example.broken
    \t\t     851     -9 \tcom.example.restarted
    \t\t       0   (jt) \tcom.example.freed
    \t\t    1345      - \tapplication.com.example.App.1.2
    \t\tsomething new in a later macOS
    \t}

    \tunmanaged processes = {
    \t\t     99      - \tcom.example.unmanaged
    \t}
    \tdisabled services = {
    \t\t"com.example.waiting" => disabled
    \t\t"com.example.broken" => enabled
    \t}
    }
    """

    private func plist(_ entries: [String: Any], path: String = "/Library/LaunchDaemons/a.plist") throws -> ServicePlist? {
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
        return ServicePlist.parse(data, path: path)
    }

    private func entry(_ label: String, state: ServiceState = .running, pid: Int? = nil,
                       origin: ServiceOrigin = .thirdParty) -> ServiceEntry {
        ServiceEntry(label: label, kind: .daemon, state: state, pid: pid, lastExit: "", starts: "",
                     origin: origin, program: "", plistPath: "")
    }

    // MARK: - launchctl

    @Test func readsJobsAndSkipsUnknownLines() throws {
        let status = try #require(LaunchctlStatus.parse(output))
        #expect(status.jobs.count == 5)
        #expect(status.jobs[0] == .init(label: "com.example.waiting", pid: nil, lastExit: "-"))
        #expect(status.jobs[2] == .init(label: "com.example.restarted", pid: 851, lastExit: "-9"))
        #expect(status.disabled == ["com.example.waiting": true, "com.example.broken": false])
    }

    @Test func outputWithoutServicesIsUnreadableNotEmpty() {
        #expect(LaunchctlStatus.parse("something = else\n") == nil)
        #expect(LaunchctlStatus.parse("services = {\n}\n")?.jobs == [])
    }

    @Test func readsFieldsOfOneService() {
        let text = "system/x = {\n\tpath = /Applications/X.app/x.plist\n\tprogram = /bin/x\n}"
        #expect(LaunchctlStatus.field("path", in: text) == "/Applications/X.app/x.plist")
        #expect(LaunchctlStatus.field("program", in: text) == "/bin/x")
        #expect(LaunchctlStatus.field("pid", in: text) == nil)
    }

    @Test func mergingKeepsTheFirstOfEachLabel() {
        let a = LaunchctlStatus(jobs: [.init(label: "x", pid: 1, lastExit: "-")], disabled: ["x": false])
        let b = LaunchctlStatus(jobs: [.init(label: "x", pid: 2, lastExit: "-"), .init(label: "y", pid: 3, lastExit: "-")],
                                disabled: ["x": true, "y": true])
        let merged = a.merging(b)
        #expect(merged.jobs.map(\.pid) == [1, 3])
        #expect(merged.disabled == ["x": false, "y": true])
    }

    // MARK: - Plists

    @Test func readsProgramAndStartReasons() throws {
        let agent = try #require(try plist(["Label": "a", "ProgramArguments": ["/bin/a", "--token=secret"],
                                            "RunAtLoad": true, "StartInterval": 300]))
        #expect(agent.program == "/bin/a")
        #expect(agent.starts == "At load, Every 5m")
        let kept = try #require(try plist(["Label": "b", "KeepAlive": ["SuccessfulExit": false], "MachServices": ["b": true]]))
        #expect(kept.starts == "Kept running, On demand")
        let notKept = try #require(try plist(["Label": "c", "KeepAlive": false]))
        #expect(notKept.starts == "")
    }

    @Test func plistWithoutALabelIsNotAService() throws {
        #expect(try plist(["Program": "/bin/a"]) == nil)
        #expect(ServicePlist.parse(Data("junk".utf8), path: "/a") == nil)
    }

    // MARK: - Joining

    @Test func statesComeFromLaunchctlThenPlists() throws {
        let status = try #require(LaunchctlStatus.parse(output))
        let installed = try #require(try plist(["Label": "com.example.installed"]))
        let off = try #require(try plist(["Label": "com.example.off", "Disabled": true]))
        let entries = ServiceEntry.merge(kind: .daemon, status: status, plists: [installed, off])
        let states = Dictionary(uniqueKeysWithValues: entries.map { ($0.label, $0.state) })
        #expect(states == [
            "com.example.waiting": .disabled,
            "com.example.broken": .failed,
            "com.example.restarted": .running,
            "com.example.freed": .idle,
            "com.example.installed": .notLoaded,
            "com.example.off": .disabled
        ])
    }

    @Test func withoutLaunchctlPlistsStillListWithUnknownStates() throws {
        let installed = try #require(try plist(["Label": "x", "Program": "/opt/x"]))
        let entries = ServiceEntry.merge(kind: .agent, status: nil, plists: [installed])
        #expect(entries.map(\.state) == [.unknown])
        #expect(entries.map(\.program) == ["/opt/x"])
    }

    @Test func servicesWithoutAPlistUseTheirSource() {
        let status = LaunchctlStatus(jobs: [.init(label: "x", pid: 5, lastExit: "-")])
        let source = ServiceEntry.Source(path: "/Applications/X.app/Contents/Library/LaunchAgents/x.plist", program: "/Applications/X.app/x")
        let entries = ServiceEntry.merge(kind: .agent, status: status, plists: [], sources: ["x": source])
        #expect(entries.map(\.origin) == [.app])
        #expect(entries.map(\.program) == ["/Applications/X.app/x"])
    }

    @Test func exitsAreNamedAndOnlyErrorsAreFailures() {
        #expect(ServiceEntry.exitText("-") == "")
        #expect(ServiceEntry.exitText("78") == "78")
        #expect(ServiceEntry.exitText("-11") == "SIGSEGV")
        #expect(ServiceEntry.exitText("-31") == "signal 31")
        #expect(ServiceEntry.exitText("(jt)") == "Jetsam")
        #expect(ServiceEntry.exitText("(pe)") == "Idle exit")
        #expect(["1", "-11", "-6"].allSatisfy(ServiceEntry.isFailure))
        #expect(!["-", "0", "-9", "-15", "(jt)"].contains(where: ServiceEntry.isFailure))
    }

    @Test func originFollowsLocationOverLabel() {
        #expect(ServiceOrigin(path: "/System/Library/LaunchDaemons/x.plist", program: nil, label: "x") == .apple)
        #expect(ServiceOrigin(path: "/Users/a/Library/LaunchAgents/x.plist", program: "/bin/sh", label: "com.apple.fake") == .thirdParty)
        #expect(ServiceOrigin(path: nil, program: "/usr/libexec/x", label: "x") == .apple)
        #expect(ServiceOrigin(path: nil, program: nil, label: "com.apple.x") == .apple)
        #expect(ServiceOrigin(path: "/Library/Developer/PrivateFrameworks/x.xpc", program: nil, label: "x") == .apple)
    }

    // MARK: - List

    @MainActor @Test func hidesAppleAndFilters() {
        let rows = [entry("com.apple.a", origin: .apple), entry("org.b", pid: 42)].map { ServiceRow(entry: $0) }
        func labels(_ filter: String, apple: Bool) -> [String] {
            ServiceTableController.filtered(rows, by: filter, showsApple: apple).map(\.entry.label)
        }
        #expect(labels("", apple: false) == ["org.b"])
        #expect(labels("", apple: true) == ["com.apple.a", "org.b"])
        #expect(labels("ORG", apple: true) == ["org.b"])
        #expect(labels("42", apple: false) == ["org.b"])
        #expect(labels("4", apple: false) == [])
    }

    @MainActor @Test func failedServicesSortFirst() {
        let rows = [entry("a", state: .idle), entry("c"), entry("b"), entry("d", state: .failed)].map { ServiceRow(entry: $0) }
        let byState = NSSortDescriptor(key: String(ServiceColumn.state.rawValue), ascending: true)
        #expect(ServiceTableController.sorted(rows, by: byState).map(\.entry.label) == ["d", "b", "c", "a"])
    }

    @Test func exportsNumbersAndLeavesUnknownsEmpty() {
        let table = ExportTable(services: [ServiceRow(entry: entry("x", pid: 7)), ServiceRow(entry: entry("y", state: .unknown))])
        #expect(Set(table.columns).count == table.columns.count)
        #expect(table.rows.allSatisfy { $0.count == table.columns.count })
        #expect(table.rows[0][ServiceColumn.pid.rawValue] == .number(7))
        #expect(table.rows[0][ServiceColumn.cpu.rawValue] == .empty)
        #expect(table.rows[1][ServiceColumn.state.rawValue] == .empty)
    }
}
