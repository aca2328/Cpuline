import AppKit
import Testing
@testable import Cpuline

struct LogTests {
    private func line(time: String = "2026-12-23 14:43:23.295411+0100", level: String = "Error", process: String = "/usr/sbin/cfprefsd",
                      pid: Int = 930, message: String = "It broke") -> Data {
        let object: [String: Any] = ["timestamp": time, "messageType": level, "eventType": "logEvent", "subsystem": "com.apple.defaults",
                                     "category": "cfprefsd", "processID": pid, "processImagePath": process, "eventMessage": message]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func event(second: Int = 0, level: String = "Error", pid: Int = 930, message: String = "It broke") -> LogEvent {
        let time = "2026-12-23 14:00:" + (second < 10 ? "0" : "") + "\(second).000000+0000"
        return LogEvent(line: line(time: time, level: level, pid: pid, message: message))!
    }

    // MARK: - Reading

    @Test func readsAnEvent() throws {
        let event = try #require(LogEvent(line: line()))
        #expect(event.level == .error)
        #expect(event.process == "cfprefsd")
        #expect(event.pid == 930)
        #expect(event.subsystem == "com.apple.defaults")
        #expect(event.message == "It broke")
        #expect(event.clock == "14:43:23.295")
    }

    @Test func skipsHeaderTrailerAndOtherRecords() {
        let others = [
            "Filtering the log data using \"logType == 16 OR logType == 17\"",
            "{\"count\":77091,\"finished\":1}",
            "{\"eventType\":\"activityCreateEvent\",\"timestamp\":\"2026-12-23 14:43:23.295411+0100\"}",
            "{\"eventType\":\"logEvent\"",
            ""
        ]
        #expect(others.allSatisfy { LogEvent(line: Data($0.utf8)) == nil })
    }

    @Test func timesMatchDateFormatter() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ssZ"
        for (day, zone) in [("2026-12-23 14:43:23", "+0100"), ("2028-02-29 23:59:59", "-0330"), ("2027-01-01 00:00:00", "+0000"), ("2028-03-01 00:30:00", "+0545")] {
            let expected = try #require(formatter.date(from: day + zone)).timeIntervalSince1970
            let seconds = try #require(LogEvent.seconds(day + ".500000" + zone))
            #expect(abs(seconds - expected - 0.5) < 0.001)
        }
    }

    @Test func badTimesAreRejected() {
        #expect(LogEvent.seconds("") == nil)
        #expect(LogEvent.seconds("2026-13-23 14:43:23.295411+0100") == nil)
        #expect(LogEvent.seconds("2026-12-23T14:43:xx.295411+0100") == nil)
    }

    @Test func linesSurviveBeingSplitAnywhere() {
        var buffer = LineBuffer()
        var lines: [Data] = []
        for byte in Data("one\ntwo\n\nthree".utf8) { lines += buffer.append(Data([byte])) }
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["one", "two", ""])
        #expect(buffer.append(Data("!\nx\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["three!", "x"])
    }

    // MARK: - Queries

    @Test func queriesBecomeArguments() {
        #expect(LogQuery(levels: .errors, period: .hour).arguments
            == ["show", "--last", "60m", "--style", "ndjson", "--predicate", "messageType == error OR messageType == fault"])
        #expect(LogQuery(levels: .all, period: .live).arguments == ["stream", "--level", "default", "--style", "ndjson"])
    }

    @Test func allLevelsOnlyGoBackFiveMinutes() {
        let allowed = LogQuery.Period.allCases.filter { !LogQuery(levels: .all, period: $0).isTooLarge }
        #expect(allowed == [.live, .fiveMinutes])
        #expect(LogQuery.Period.allCases.allSatisfy { !LogQuery(levels: .errors, period: $0).isTooLarge })
    }

    // MARK: - Chart

    @Test func countsEventsPerBarAndLevel() {
        let events = [event(second: 1), event(second: 2, level: "Fault"), event(second: 7), event(second: 8, level: "Default")]
        let end = event(second: 9).time
        let histogram = LogHistogram(events, end: end, span: 300)
        #expect(histogram.barSeconds == 5)
        #expect(histogram.bars.count == 60)
        #expect(histogram.bars[58] == .init(other: 0, errors: 1, faults: 1))
        #expect(histogram.bars[59] == .init(other: 1, errors: 1, faults: 0))
        #expect(histogram.peak == 2)
        #expect(histogram.range(ofBar: 59).contains(end))
    }

    @Test func barsKeepTheirCountsAsTimeMovesOn() {
        let events = [event(second: 1), event(second: 4)]
        let before = LogHistogram(events, end: event(second: 5).time, span: 300)
        let after = LogHistogram(events, end: event(second: 10).time, span: 300)
        #expect(before.bars[58].errors == 2)
        #expect(after.bars[57].errors == 2)
        #expect(before.range(ofBar: 58) == after.range(ofBar: 57))
    }

    // MARK: - List

    @MainActor @Test func filtersByAnyTextOrWholePID() {
        let events = [event(pid: 12, message: "Disk full"), event(pid: 120, message: "Timeout")]
        func messages(_ filter: String) -> [String] { LogTableController.filtered(events, by: filter).map(\.message) }
        #expect(messages("") == ["Disk full", "Timeout"])
        #expect(messages("disk") == ["Disk full"])
        #expect(messages("12") == ["Disk full"])
        #expect(messages("cfprefsd").count == 2)
    }

    @MainActor @Test func sortsNewestFirst() {
        let events = [event(second: 1), event(second: 3), event(second: 2)]
        let newest = NSSortDescriptor(key: String(LogColumn.time.rawValue), ascending: false)
        #expect(LogTableController.sorted(events, by: newest).map(\.clock) == ["14:00:03.000", "14:00:02.000", "14:00:01.000"])
    }

    @MainActor @Test func keepsOnlyTheNewestEventsUpToTheLimit() {
        let controller = LogTableController()
        controller.begin(LogQuery(levels: .errors, period: .live))
        controller.add((0..<20_001).map { event(pid: $0) })
        #expect(controller.count == 20_000)
        #expect(controller.exportTable.rows.count == 20_000)
        #expect(!controller.exportTable.rows.contains { $0[3] == .number(0) })
    }

    // MARK: - Export

    @Test func exportsJSONLinesAndSyslogOneEventPerLine() throws {
        let table = ExportTable(logs: [event(message: "two\nlines"), event(second: 5, level: "Fault")])
        let json = String(decoding: try table.data(as: .jsonLines), as: UTF8.self).split(separator: "\n")
        #expect(json.count == 2)
        let first = try #require(try JSONSerialization.jsonObject(with: Data(json[0].utf8)) as? [String: Any])
        #expect(first["message"] as? String == "two\nlines")
        let syslog = String(decoding: try table.data(as: .syslog), as: UTF8.self)
        #expect(syslog.split(separator: "\n").first
            == "2026-12-23 14:00:00.000000+0000  localhost cfprefsd[930]: <Error> [com.apple.defaults:cfprefsd] two lines")
        #expect(syslog.split(separator: "\n").count == 2)
    }
}
