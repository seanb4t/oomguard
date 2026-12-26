import Foundation

/// The coding agent (Claude Code, Codex, ...) whose shell started a job.
public struct Agent: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let tty: String?
}

/// A process group: the kernel's notion of a job. Shells, Claude and Codex start every
/// command in its own group, so a worker pool is one job and the agent that launched it
/// is another. Killing a group is one `killpg`, which also reaches detached children.
public struct Job: Equatable, Sendable {
    public let pgid: Int32
    public let bytes: UInt64
    public let processes: Int
    public let leader: String
    public let command: String
    public var tier: Tier
    public var agent: Agent?
    /// Every process group of an agent's command, which may have started more than one; the
    /// system-wide triggers only ever deal in single groups.
    public var otherGroups: [Int32] = []
    /// Found by `startedByAgents`, which does not resolve `agent`: an orphan's is unknown.
    public var startedByAgent = false
    var groups: [Int32] { [pgid] + otherGroups }

    /// Kill order, like oom_score_adj collapsed to three bands.
    public enum Tier: Int, Comparable, Sendable {
        case avoid = 0, normal = 1, prefer = 2
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }
}

public struct Rules: Sendable {
    let prefer: [NSRegularExpression]
    let avoid: [NSRegularExpression]
    let never: [NSRegularExpression]

    public init(_ config: Config) {
        func compile(_ patterns: [String]) -> [NSRegularExpression] { patterns.compactMap { try? NSRegularExpression(pattern: $0) } }
        prefer = compile(config.prefer)
        avoid = compile(config.avoid)
        never = compile(config.never)
    }

    /// nil means never kill.
    public func tier(leader: String, command: String) -> Job.Tier? {
        func matches(_ list: [NSRegularExpression], _ text: String) -> Bool {
            list.contains { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        }
        if matches(never, leader) || matches(never, command) { return nil }
        if matches(prefer, command) || matches(prefer, leader) { return .prefer }
        if matches(avoid, command) || matches(avoid, leader) { return .avoid }
        return .normal
    }
}

public enum Jobs {
    /// Groups `processes` into jobs at least `minBytes` big, largest kill-candidate first.
    /// `arguments` is only called for those, so a scan stays cheap.
    public static func build(
        processes: [ProcessInfoRecord], ownPgid: Int32, minBytes: UInt64, rules: Rules,
        arguments: (Int32) -> [String]
    ) -> [Job] {
        var members: [Int32: [ProcessInfoRecord]] = [:]
        for p in processes where p.pgid != ownPgid && p.pgid > 1 { members[p.pgid, default: []].append(p) }
        var jobs: [Job] = []
        for (pgid, group) in members {
            let bytes = group.reduce(UInt64(0)) { $0 + $1.footprint }
            guard bytes >= minBytes else { continue }
            let leader = group.first { $0.pid == pgid } ?? group.max { $0.footprint < $1.footprint }!
            let argv = arguments(leader.pid)
            let command = argv.isEmpty ? leader.name : argv.joined(separator: " ")
            guard let tier = rules.tier(leader: leader.name, command: command) else { continue }
            jobs.append(Job(pgid: pgid, bytes: bytes, processes: group.count, leader: leader.name,
                            command: command, tier: tier, agent: nil))
        }
        return jobs.sorted { ($0.tier, $0.bytes) > ($1.tier, $1.bytes) }
    }

    /// Everything coding agents started, one job per command, biggest first.
    ///
    /// A command is a child of an agent together with all its descendants. Descendants that lost
    /// their parent are recognised by the environment variables agents set for the commands they
    /// run, and count as one job per process group. A group that contains an agent is left alone.
    public static func startedByAgents(
        processes: [ProcessInfoRecord], ownPgid: Int32, rules: Rules, names: [String],
        launch: (ProcessInfoRecord) -> Launch, arguments: (Int32) -> [String]
    ) -> [Job] {
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var agents: [Int32: String] = [:]
        for p in processes {
            let executable = (launch(p).executable as NSString).lastPathComponent
            agents[p.pid] = names.first { $0 == p.name || $0 == executable }
        }
        /// The ancestor (or self) that an agent started directly.
        func command(of process: ProcessInfoRecord) -> ProcessInfoRecord? {
            var current = process
            for _ in 0..<64 {
                if agents[current.ppid] != nil { return current }
                guard let parent = byPid[current.ppid], parent.pid > 1 else { return nil }
                current = parent
            }
            return nil
        }
        var commands: [Int32: [ProcessInfoRecord]] = [:]
        for (pgid, group) in Dictionary(grouping: processes, by: \.pgid) where pgid > 1 && pgid != ownPgid {
            guard !group.contains(where: { agents[$0.pid] != nil }) else { continue }
            let root = group.lazy.compactMap(command(of:)).first?.pid
            guard root != nil || group.contains(where: { launch($0).markedByAgent }) else { continue }
            let leader = group.first { $0.pid == pgid } ?? group[0]
            guard rules.tier(leader: leader.name, command: arguments(leader.pid).joined(separator: " ")) != nil else { continue }
            commands[root ?? pgid, default: []] += group
        }
        return commands.map { root, members in
            // An agent wraps commands in a long shell line; the biggest process says more.
            let biggest = members.max { $0.footprint < $1.footprint }!
            let argv = arguments(biggest.pid)
            // The root may be in the agent's own group, which must never be signalled.
            let main = members.first { $0.pid == root }?.pgid ?? biggest.pgid
            var job = Job(pgid: main, bytes: members.reduce(0) { $0 + $1.footprint }, processes: members.count,
                          leader: biggest.name, command: argv.isEmpty ? biggest.name : argv.joined(separator: " "),
                          tier: .normal, agent: nil)
            job.otherGroups = Set(members.map(\.pgid)).subtracting([main]).sorted()
            job.startedByAgent = true
            return job
        }.sorted { $0.bytes > $1.bytes }
    }

    /// The nearest ancestor of the job's leader that is a coding agent.
    public static func agent(
        for job: Job, processes: [ProcessInfoRecord], names: [String], arguments: (Int32) -> [String]
    ) -> Agent? {
        guard !names.isEmpty else { return nil }
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var current = byPid[job.pgid]?.ppid ?? processes.first { $0.pgid == job.pgid }?.ppid
        var hops = 0
        while let pid = current, pid > 1, let record = byPid[pid], hops < 32 {
            let argv0 = arguments(pid).first.map { ($0 as NSString).lastPathComponent } ?? ""
            if let name = names.first(where: { $0 == record.name || $0 == argv0 }) {
                return Agent(pid: pid, name: name, tty: record.tty)
            }
            current = record.ppid
            hops += 1
        }
        return nil
    }
}
