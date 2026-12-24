import Foundation

/// What launchd says about one domain's services. The text comes from
/// `launchctl print`, whose format Apple doesn't promise to keep, so anything
/// that doesn't look right is skipped.
struct LaunchctlStatus: Equatable, Sendable {
    struct Job: Equatable, Sendable {
        var label: String
        /// Nil when not running.
        var pid: Int?
        /// How the last run ended, as launchctl writes it: "-", "0", "78", "-9", "(jt)".
        var lastExit: String
    }

    var jobs: [Job] = []
    /// Services switched on or off by hand, over what their plist says.
    var disabled: [String: Bool] = [:]

    /// Nil if there's no list of services in `text`.
    static func parse(_ text: String) -> LaunchctlStatus? {
        enum Section { case none, services, disabled }
        var status = LaunchctlStatus()
        var section = Section.none
        var foundServices = false
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "services = {" {
                section = .services
                foundServices = true
            } else if line == "disabled services = {" {
                section = .disabled
            } else if line == "}" {
                section = .none
            } else if section == .services {
                let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
                guard fields.count == 3, let pid = Int(fields[0]) else { continue }
                status.jobs.append(Job(label: fields[2].trimmingCharacters(in: .whitespaces),
                                       pid: pid > 0 ? pid : nil, lastExit: String(fields[1])))
            } else if section == .disabled {
                let parts = line.components(separatedBy: " => ")
                guard parts.count == 2 else { continue }
                let label = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                // Older versions of macOS write true and false.
                switch parts[1] {
                case "disabled", "true": status.disabled[label] = true
                case "enabled", "false": status.disabled[label] = false
                default: break
                }
            }
        }
        return foundServices ? status : nil
    }

    /// Adds the services that only `other` has.
    func merging(_ other: LaunchctlStatus) -> LaunchctlStatus {
        let known = Set(jobs.map(\.label))
        return LaunchctlStatus(jobs: jobs + other.jobs.filter { !known.contains($0.label) },
                               disabled: disabled.merging(other.disabled) { mine, _ in mine })
    }

    /// A field near the top of `launchctl print <domain>/<label>`.
    static func field(_ name: String, in text: String) -> String? {
        let prefix = name + " = "
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(prefix) { return String(trimmed.dropFirst(prefix.count)) }
        }
        return nil
    }
}

/// The parts of a launchd plist the list shows.
struct ServicePlist: Equatable, Sendable {
    var label: String
    var path: String
    var program: String?
    var starts: String
    var isDisabled: Bool

    /// Nil if it isn't a launchd plist; a few in Apple's folders have no label.
    static func parse(_ data: Data, path: String) -> ServicePlist? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String else { return nil }
        let program = plist["Program"] as? String
            ?? (plist["ProgramArguments"] as? [String])?.first
            ?? plist["BundleProgram"] as? String
        return ServicePlist(label: label, path: path, program: program, starts: starts(plist),
                            isDisabled: plist["Disabled"] as? Bool ?? false)
    }

    /// What makes launchd start it, in a few words.
    private static func starts(_ plist: [String: Any]) -> String {
        var reasons: [String] = []
        // KeepAlive is true, or a dictionary of conditions.
        if plist["KeepAlive"] as? Bool ?? (plist["KeepAlive"] != nil) { reasons.append("Kept running") }
        if plist["RunAtLoad"] as? Bool ?? false { reasons.append("At load") }
        if let seconds = plist["StartInterval"] as? Int { reasons.append("Every " + duration(seconds)) }
        if plist["StartCalendarInterval"] != nil { reasons.append("Scheduled") }
        if plist["WatchPaths"] != nil || plist["QueueDirectories"] != nil { reasons.append("File changes") }
        if plist["StartOnMount"] as? Bool ?? false { reasons.append("Disk mounts") }
        if plist["MachServices"] != nil || plist["Sockets"] != nil || plist["LaunchEvents"] != nil { reasons.append("On demand") }
        return reasons.joined(separator: ", ")
    }

    private static func duration(_ seconds: Int) -> String {
        if seconds >= 86_400, seconds % 86_400 == 0 { return "\(seconds / 86_400)d" }
        if seconds >= 3_600, seconds % 3_600 == 0 { return "\(seconds / 3_600)h" }
        if seconds >= 60, seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }
}

enum ServiceState: Int, Sendable {
    // In sorting order: what needs attention first.
    case failed, running, idle, disabled, notLoaded, unknown

    var title: String {
        switch self {
        case .failed: "Failed"
        case .running: "Running"
        case .idle: "Idle"
        case .disabled: "Disabled"
        case .notLoaded: "Not loaded"
        case .unknown: "-"
        }
    }
}

enum ServiceOrigin: String, Sendable {
    case apple = "Apple", app = "App", thirdParty = "Third-party"

    /// By location, which only Apple can write to, before the label, which
    /// anyone can choose.
    init(path: String?, program: String?, label: String) {
        let appleFolders = ["/System/", "/Library/Apple/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"]
        if let path {
            if path.hasPrefix("/System/") || path.hasPrefix("/Library/Apple/") {
                self = .apple
            } else {
                self = path.contains(".app/") ? .app : .thirdParty
            }
        } else if let program {
            if appleFolders.contains(where: program.hasPrefix) {
                self = .apple
            } else {
                self = program.contains(".app/") ? .app : .thirdParty
            }
        } else {
            self = label.hasPrefix("com.apple.") ? .apple : .thirdParty
        }
    }
}

/// One launchd service: loaded, or only present as a plist.
struct ServiceEntry: Equatable, Sendable {
    enum Kind: String, Sendable {
        case daemon = "Daemon", agent = "Agent"
    }

    var label: String
    var kind: Kind
    var state: ServiceState
    var pid: Int?
    /// Blank if it never exited.
    var lastExit: String
    var starts: String
    var origin: ServiceOrigin
    var program: String
    var plistPath: String

    var id: String { kind.rawValue + "/" + label }

    /// Where launchd says a service without a plist in the usual folders came from.
    struct Source: Equatable, Sendable {
        var path: String?
        var program: String?
        var plist: ServicePlist?
    }

    /// Joins launchd's list with the plists. `status` is nil if launchctl
    /// couldn't be read, which leaves the states unknown.
    static func merge(kind: Kind, status: LaunchctlStatus?, plists: [ServicePlist],
                      sources: [String: Source] = [:]) -> [ServiceEntry] {
        let plistsByLabel = Dictionary(plists.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [ServiceEntry] = []
        var seen = Set<String>()

        for job in status?.jobs ?? [] where !isRunningApp(job.label) && seen.insert(job.label).inserted {
            let source = sources[job.label]
            let plist = plistsByLabel[job.label] ?? source?.plist
            let path = plist?.path ?? source?.path
            let program = source?.program ?? plist?.program
            let isDisabled = status?.disabled[job.label] ?? plist?.isDisabled ?? false
            let state: ServiceState
            if job.pid != nil {
                state = .running
            } else if isDisabled {
                state = .disabled
            } else {
                state = isFailure(job.lastExit) ? .failed : .idle
            }
            entries.append(ServiceEntry(label: job.label, kind: kind, state: state, pid: job.pid,
                                        lastExit: exitText(job.lastExit), starts: plist?.starts ?? "",
                                        origin: ServiceOrigin(path: path, program: program, label: job.label),
                                        program: program ?? "", plistPath: path ?? ""))
        }
        for plist in plists where seen.insert(plist.label).inserted {
            var state = ServiceState.unknown
            if let status {
                state = status.disabled[plist.label] ?? plist.isDisabled ? .disabled : .notLoaded
            }
            entries.append(ServiceEntry(label: plist.label, kind: kind, state: state, pid: nil, lastExit: "",
                                        starts: plist.starts,
                                        origin: ServiceOrigin(path: plist.path, program: plist.program, label: plist.label),
                                        program: plist.program ?? "", plistPath: plist.path))
        }
        return entries
    }

    /// launchd also lists every open app, which the process list already covers.
    static func isRunningApp(_ label: String) -> Bool { label.hasPrefix("application.") }

    /// An error code, or a crash. macOS itself stops idle services with
    /// SIGKILL, SIGTERM or Jetsam, so those aren't failures.
    static func isFailure(_ lastExit: String) -> Bool {
        guard let code = Int(lastExit) else { return false }
        return code != 0 && code != -9 && code != -15
    }

    static func exitText(_ lastExit: String) -> String {
        switch lastExit {
        case "-": return ""
        case "(jt)": return "Jetsam"
        default:
            guard let code = Int(lastExit), code < 0 else { return lastExit }
            let names = [1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT",
                         8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 13: "SIGPIPE", 15: "SIGTERM"]
            return names[-code] ?? "signal \(-code)"
        }
    }
}

struct ServiceList: Sendable {
    var entries: [ServiceEntry]
    /// False if launchctl couldn't be read for some of them.
    var hasStates: Bool
}

/// Reads launchd's services, without sudo. Used from one queue at a time.
final class ServiceReader: @unchecked Sendable {
    private var plistCache: [String: (modified: Date, plist: ServicePlist?)] = [:]
    private var sources: [String: ServiceEntry.Source] = [:]

    func read() -> ServiceList {
        let user = getuid()
        let system = status(of: "system")
        let gui = status(of: "gui/\(user)")
        let background = status(of: "user/\(user)")
        let agents = gui.map { gui in background.map(gui.merging) ?? gui } ?? background

        let daemonPlists = plists(in: ["/Library/LaunchDaemons", "/System/Library/LaunchDaemons",
                                       "/Library/Apple/System/Library/LaunchDaemons"])
        let agentPlists = plists(in: [NSHomeDirectory() + "/Library/LaunchAgents", "/Library/LaunchAgents",
                                      "/System/Library/LaunchAgents", "/Library/Apple/System/Library/LaunchAgents"])

        let entries = ServiceEntry.merge(kind: .daemon, status: system, plists: daemonPlists,
                                         sources: findSources(of: system, besides: daemonPlists, domains: ["system"]))
            + ServiceEntry.merge(kind: .agent, status: agents, plists: agentPlists,
                                 sources: findSources(of: agents, besides: agentPlists, domains: ["gui/\(user)", "user/\(user)"]))
        return ServiceList(entries: entries, hasStates: system != nil && agents != nil)
    }

    private func launchctl(_ target: String) -> String? {
        guard case .success(let text) = CommandRunner.run("/bin/launchctl", ["print", target], timeout: 5) else { return nil }
        return text
    }

    private func status(of domain: String) -> LaunchctlStatus? {
        launchctl(domain).flatMap(LaunchctlStatus.parse)
    }

    /// Asks launchd about the services with no plist in the usual folders,
    /// mostly ones that apps register from inside their bundle. Remembered,
    /// since each one takes a launchctl run.
    private func findSources(of status: LaunchctlStatus?, besides plists: [ServicePlist],
                             domains: [String]) -> [String: ServiceEntry.Source] {
        let known = Set(plists.map(\.label))
        var found: [String: ServiceEntry.Source] = [:]
        for job in status?.jobs ?? [] where !known.contains(job.label) && !ServiceEntry.isRunningApp(job.label) {
            let key = domains[0] + "/" + job.label
            if let source = sources[key] {
                found[job.label] = source
                continue
            }
            guard let text = domains.lazy.compactMap({ self.launchctl($0 + "/" + job.label) }).first else { continue }
            // Can also be a note such as "(submitted by …)" instead of a path.
            let path = LaunchctlStatus.field("path", in: text).flatMap { $0.hasPrefix("/") ? $0 : nil }
            let plist = path.flatMap { path in
                FileManager.default.contents(atPath: path).flatMap { ServicePlist.parse($0, path: path) }
            }
            let source = ServiceEntry.Source(path: path, program: LaunchctlStatus.field("program", in: text), plist: plist)
            sources[key] = source
            found[job.label] = source
        }
        return foundServices ? status : nil
    }

    /// Adds the services that only `other` has.
    func merging(_ other: LaunchctlStatus) -> LaunchctlStatus {
        let known = Set(jobs.map(\.label))
        return LaunchctlStatus(jobs: jobs + other.jobs.filter { !known.contains($0.label) },
                               disabled: disabled.merging(other.disabled) { mine, _ in mine })
    }

    /// A field near the top of `launchctl print <domain>/<label>`.
    static func field(_ name: String, in text: String) -> String? {
        let prefix = name + " = "
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(prefix) { return String(trimmed.dropFirst(prefix.count)) }
        }
        return nil
    }
}

/// The parts of a launchd plist the list shows.
struct ServicePlist: Equatable, Sendable {
    var label: String
    var path: String
    var program: String?
    var starts: String
    var isDisabled: Bool

    /// Nil if it isn't a launchd plist; a few in Apple's folders have no label.
    static func parse(_ data: Data, path: String) -> ServicePlist? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String else { return nil }
        let program = plist["Program"] as? String
            ?? (plist["ProgramArguments"] as? [String])?.first
            ?? plist["BundleProgram"] as? String
        return ServicePlist(label: label, path: path, program: program, starts: starts(plist),
                            isDisabled: plist["Disabled"] as? Bool ?? false)
    }

    /// What makes launchd start it, in a few words.
    private static func starts(_ plist: [String: Any]) -> String {
        var reasons: [String] = []
        // KeepAlive is true, or a dictionary of conditions.
        if plist["KeepAlive"] as? Bool ?? (plist["KeepAlive"] != nil) { reasons.append("Kept running") }
        if plist["RunAtLoad"] as? Bool ?? false { reasons.append("At load") }
        if let seconds = plist["StartInterval"] as? Int { reasons.append("Every " + duration(seconds)) }
        if plist["StartCalendarInterval"] != nil { reasons.append("Scheduled") }
        if plist["WatchPaths"] != nil || plist["QueueDirectories"] != nil { reasons.append("File changes") }
        if plist["StartOnMount"] as? Bool ?? false { reasons.append("Disk mounts") }
        if plist["MachServices"] != nil || plist["Sockets"] != nil || plist["LaunchEvents"] != nil { reasons.append("On demand") }
        return reasons.joined(separator: ", ")
    }

    private static func duration(_ seconds: Int) -> String {
        if seconds >= 86_400, seconds % 86_400 == 0 { return "\(seconds / 86_400)d" }
        if seconds >= 3_600, seconds % 3_600 == 0 { return "\(seconds / 3_600)h" }
        if seconds >= 60, seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }
}

enum ServiceState: Int, Sendable {
    // In sorting order: what needs attention first.
    case failed, running, idle, disabled, notLoaded, unknown

    var title: String {
        switch self {
        case .failed: "Failed"
        case .running: "Running"
        case .idle: "Idle"
        case .disabled: "Disabled"
        case .notLoaded: "Not loaded"
        case .unknown: "-"
        }
    }
}

enum ServiceOrigin: String, Sendable {
    case apple = "Apple", app = "App", thirdParty = "Third-party"

    /// By location, which only Apple can write to, before the label, which
    /// anyone can choose.
    init(path: String?, program: String?, label: String) {
        let appleFolders = ["/System/", "/Library/Apple/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"]
        if let path {
            if path.hasPrefix("/System/") || path.hasPrefix("/Library/Apple/") {
                self = .apple
            } else {
                self = path.contains(".app/") ? .app : .thirdParty
            }
        } else if let program {
            if appleFolders.contains(where: program.hasPrefix) {
                self = .apple
            } else {
                self = program.contains(".app/") ? .app : .thirdParty
            }
        } else {
            self = label.hasPrefix("com.apple.") ? .apple : .thirdParty
        }
    }
}

/// One launchd service: loaded, or only present as a plist.
struct ServiceEntry: Equatable, Sendable {
    enum Kind: String, Sendable {
        case daemon = "Daemon", agent = "Agent"
    }

    var label: String
    var kind: Kind
    var state: ServiceState
    var pid: Int?
    /// Blank if it never exited.
    var lastExit: String
    var starts: String
    var origin: ServiceOrigin
    var program: String
    var plistPath: String

    var id: String { kind.rawValue + "/" + label }

    /// Where launchd says a service without a plist in the usual folders came from.
    struct Source: Equatable, Sendable {
        var path: String?
        var program: String?
        var plist: ServicePlist?
    }

    /// Joins launchd's list with the plists. `status` is nil if launchctl
    /// couldn't be read, which leaves the states unknown.
    static func merge(kind: Kind, status: LaunchctlStatus?, plists: [ServicePlist],
                      sources: [String: Source] = [:]) -> [ServiceEntry] {
        let plistsByLabel = Dictionary(plists.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [ServiceEntry] = []
        var seen = Set<String>()

        for job in status?.jobs ?? [] where !isRunningApp(job.label) && seen.insert(job.label).inserted {
            let source = sources[job.label]
            let plist = plistsByLabel[job.label] ?? source?.plist
            let path = plist?.path ?? source?.path
            let program = source?.program ?? plist?.program
            let isDisabled = status?.disabled[job.label] ?? plist?.isDisabled ?? false
            let state: ServiceState
            if job.pid != nil {
                state = .running
            } else if isDisabled {
                state = .disabled
            } else {
                state = isFailure(job.lastExit) ? .failed : .idle
            }
            entries.append(ServiceEntry(label: job.label, kind: kind, state: state, pid: job.pid,
                                        lastExit: exitText(job.lastExit), starts: plist?.starts ?? "",
                                        origin: ServiceOrigin(path: path, program: program, label: job.label),
                                        program: program ?? "", plistPath: path ?? ""))
        }
        for plist in plists where seen.insert(plist.label).inserted {
            var state = ServiceState.unknown
            if let status {
                state = status.disabled[plist.label] ?? plist.isDisabled ? .disabled : .notLoaded
            }
            entries.append(ServiceEntry(label: plist.label, kind: kind, state: state, pid: nil, lastExit: "",
                                        starts: plist.starts,
                                        origin: ServiceOrigin(path: plist.path, program: plist.program, label: plist.label),
                                        program: plist.program ?? "", plistPath: plist.path))
        }
        return entries
    }

    /// launchd also lists every open app, which the process list already covers.
    static func isRunningApp(_ label: String) -> Bool { label.hasPrefix("application.") }

    /// An error code, or a crash. macOS itself stops idle services with
    /// SIGKILL, SIGTERM or Jetsam, so those aren't failures.
    static func isFailure(_ lastExit: String) -> Bool {
        guard let code = Int(lastExit) else { return false }
        return code != 0 && code != -9 && code != -15
    }

    static func exitText(_ lastExit: String) -> String {
        switch lastExit {
        case "-": return ""
        case "(jt)": return "Jetsam"
        default:
            guard let code = Int(lastExit), code < 0 else { return lastExit }
            let names = [1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT",
                         8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 13: "SIGPIPE", 15: "SIGTERM"]
            return names[-code] ?? "signal \(-code)"
        }
    }
}

struct ServiceList: Sendable {
    var entries: [ServiceEntry]
    /// False if launchctl couldn't be read for some of them.
    var hasStates: Bool
}

/// Reads launchd's services, without sudo. Used from one queue at a time.
final class ServiceReader: @unchecked Sendable {
    private var plistCache: [String: (modified: Date, plist: ServicePlist?)] = [:]
    private var sources: [String: ServiceEntry.Source] = [:]

    func read() -> ServiceList {
        let user = getuid()
        let system = status(of: "system")
        let gui = status(of: "gui/\(user)")
        let background = status(of: "user/\(user)")
        let agents = gui.map { gui in background.map(gui.merging) ?? gui } ?? background

        let daemonPlists = plists(in: ["/Library/LaunchDaemons", "/System/Library/LaunchDaemons",
                                       "/Library/Apple/System/Library/LaunchDaemons"])
        let agentPlists = plists(in: [NSHomeDirectory() + "/Library/LaunchAgents", "/Library/LaunchAgents",
                                      "/System/Library/LaunchAgents", "/Library/Apple/System/Library/LaunchAgents"])

        let entries = ServiceEntry.merge(kind: .daemon, status: system, plists: daemonPlists,
                                         sources: findSources(of: system, besides: daemonPlists, domains: ["system"]))
            + ServiceEntry.merge(kind: .agent, status: agents, plists: agentPlists,
                                 sources: findSources(of: agents, besides: agentPlists, domains: ["gui/\(user)", "user/\(user)"]))
        return ServiceList(entries: entries, hasStates: system != nil && agents != nil)
    }

    private func launchctl(_ target: String) -> String? {
        guard case .success(let text) = CommandRunner.run("/bin/launchctl", ["print", target], timeout: 5) else { return nil }
        return text
    }

    private func status(of domain: String) -> LaunchctlStatus? {
        launchctl(domain).flatMap(LaunchctlStatus.parse)
    }

    /// Asks launchd about the services with no plist in the usual folders,
    /// mostly ones that apps register from inside their bundle. Remembered,
    /// since each one takes a launchctl run.
    private func findSources(of status: LaunchctlStatus?, besides plists: [ServicePlist],
                             domains: [String]) -> [String: ServiceEntry.Source] {
        let known = Set(plists.map(\.label))
        var found: [String: ServiceEntry.Source] = [:]
        for job in status?.jobs ?? [] where !known.contains(job.label) && !ServiceEntry.isRunningApp(job.label) {
            let key = domains[0] + "/" + job.label
            if sources[key] == nil {
                let text = domains.lazy.compactMap { self.launchctl($0 + "/" + job.label) }.first ?? ""
                // Can also be a note such as "(submitted by …)" instead of a path.
                let path = LaunchctlStatus.field("path", in: text).flatMap { $0.hasPrefix("/") ? $0 : nil }
                let plist = path.flatMap { path in
                    FileManager.default.contents(atPath: path).flatMap { ServicePlist.parse($0, path: path) }
                }
                sources[key] = ServiceEntry.Source(path: path, program: LaunchctlStatus.field("program", in: text), plist: plist)
            }
            found[job.label] = sources[key]
        }
        return found
    }

    /// Only reads files that changed: there are around 900, checked every few seconds.
    private func plists(in folders: [String]) -> [ServicePlist] {
        folders.flatMap { folder -> [ServicePlist] in
            let files = (try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return files.filter { $0.pathExtension == "plist" }.compactMap { file in
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if let cached = plistCache[file.path], cached.modified == modified { return cached.plist }
                let plist = (try? Data(contentsOf: file)).flatMap { ServicePlist.parse($0, path: file.path) }
                plistCache[file.path] = (modified, plist)
                return plist
            }
        }
    }
}
