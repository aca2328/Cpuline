import Foundation
import Testing
@testable import Cpuline

struct ExportTests {
    private let windowServer = TopProcess(line: "620    22.1 12:35:39 21     6650-  802M   301M   1     sleeping 18563242+  _windowserver         479369559 379673635 209281883+ 26725781+ 26299   WindowServer    ")!
    private let helper = TopProcess(line: "52304  0.0  42:24.75 16     101    21M    16M    52188 sleeping 5824       aca2328               0         0         1000       2000      30      Claude Helper (P")!

    private func value(_ column: TopColumn, of process: TopProcess) -> ExportValue {
        ExportTable(processes: [process]).rows[0][column.rawValue]
    }

    @Test func processesExportAsNumbersInBaseUnits() {
        #expect(value(.pid, of: windowServer) == .number(620))
        #expect(value(.cpu, of: windowServer) == .number(22.1))
        #expect(value(.memory, of: windowServer) == .number(802 * 1_048_576))
        #expect(value(.time, of: windowServer) == .number(12 * 3_600 + 35 * 60 + 39))
        #expect(value(.command, of: windowServer) == .text("WindowServer"))
    }

    @Test func unknownValuesExportAsEmptyNotZero() {
        // No previous sample to work a rate out from, and no cycles for IPC.
        #expect(value(.switchRate, of: helper) == .empty)
        #expect(value(.ipc, of: helper) == .empty)
        #expect(value(.limits, of: helper) == .empty)
        #expect(value(.cpu, of: helper) == .number(0))
    }

    @Test func columnNamesAreUnique() {
        let columns = ExportTable(processes: []).columns
        #expect(Set(columns).count == TopColumn.allCases.count)
    }

    @Test func csvQuotesOnlyWhereNeeded() {
        let table = ExportTable(columns: ["name", "n"], rows: [
            [.text("plain"), .number(3)],
            [.text("a,b"), .number(1.5)],
            [.text("say \"hi\""), .empty],
            [.text("two\r\nlines"), .number(0)]
        ])
        #expect(table.csv == "name,n\r\nplain,3\r\n\"a,b\",1.5\r\n\"say \"\"hi\"\"\",\r\n\"two\r\nlines\",0\r\n")
    }

    @Test func csvNeutralisesFormulasButNotNumbers() {
        let table = ExportTable(columns: ["a", "b"], rows: [[.text("=1+1"), .number(-2)], [.text("@x"), .text("a=b")]])
        #expect(table.csv == "a,b\r\n'=1+1,-2\r\n'@x,a=b\r\n")
    }

    @Test func jsonKeepsExactTextNumbersAndNulls() throws {
        let table = ExportTable(columns: ["name", "n", "gone"], rows: [[.text("=/a"), .number(22.5), .empty]])
        let object = try JSONSerialization.jsonObject(with: table.data(as: .json))
        let rows = try #require(object as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows[0]["name"] as? String == "=/a")
        #expect(rows[0]["n"] as? Double == 22.5)
        #expect(rows[0]["gone"] is NSNull)
    }

    @Test func fileNamesCarryTheTimeAndExtension() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let name = ExportTable.fileName(for: "processes", format: .csv, date: Date(timeIntervalSince1970: 0), timeZone: utc)
        #expect(name == "Cpuline-processes-1970-01-01-000000.csv")
    }

    @MainActor @Test func filterMatchesNameUserCategoryOrWholePID() {
        var server = windowServer
        server.setCategory(path: "/System/Library/WindowServer")
        let rows = [server, helper]
        func pids(_ filter: String) -> [Int] { ProcessTableController.filtered(rows, by: filter).map(\.pid) }
        #expect(pids("") == [620, 52304])
        #expect(pids("claude") == [52304])
        #expect(pids("_window") == [620])
        #expect(pids("macos") == [620])
        #expect(pids("620") == [620])
        #expect(pids("62") == [])
    }
}
