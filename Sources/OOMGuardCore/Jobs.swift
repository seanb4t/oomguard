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
    /// What to signal, as `kill` takes it: a negative number is a process group, a positive one a
    /// single process that shares its group with an agent. Empty means the group `pgid`.
    public var targets: [Int32] = []
    /// Found by `startedByAgents`, which does not resolve `agent`: an orphan's is unknown.
    public var startedByAgent = false
    /// A process of the job that was running when it was found; the group's leader may be long gone.
    public var livePid: Int32?
    /// The Codex tool call that ran this job, if one did.
    public var toolCall: String?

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
                            command: command, tier: tier, agent: nil, livePid: leader.pid))
        }
        return jobs.sorted { ($0.tier, $0.bytes) > ($1.tier, $1.bytes) }
    }

    /// Everything coding agents started, one job per command, biggest first.
    ///
    /// A command is a child of an agent together with all its descendants. Descendants that lost
    /// their parent are recognised by the environment variables agents set for the commands they
    /// run, and count as one job per process group. Agents, and the shells they run in, are never
    /// part of a job; whatever shares a process group with them is taken process by process.
    public static func startedByAgents(
        processes: [ProcessInfoRecord], ownPgid: Int32, rules: Rules, names: [String],
        launch: (ProcessInfoRecord) -> Launch, arguments: (Int32) -> [String]
    ) -> [Job] {
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let agents = Set(processes.filter { p in
            let executable = (launch(p).executable as NSString).lastPathComponent
            return names.contains { $0 == p.name || $0 == executable }
        }.map(\.pid))
        func ancestors(_ process: ProcessInfoRecord) -> [ProcessInfoRecord] {
            var chain: [ProcessInfoRecord] = []
            var next = byPid[process.ppid]
            while let parent = next, parent.pid > 1, chain.count < 64 {
                chain.append(parent)
                next = byPid[parent.ppid]
            }
            return chain
        }
        var spared = agents
        for pid in agents { spared.formUnion(ancestors(byPid[pid]!).map(\.pid)) }
        /// The process, among this one and its ancestors, that an agent started directly.
        func command(of process: ProcessInfoRecord) -> Int32? {
            ([process] + ancestors(process)).first { agents.contains($0.ppid) }?.pid
        }
        var commands: [Int32: (members: [ProcessInfoRecord], targets: [Int32])] = [:]
        func add(_ members: [ProcessInfoRecord], leader: ProcessInfoRecord, target: Int32) {
            guard let root = members.lazy.compactMap(command(of:)).first
                ?? (members.contains { launch($0).markedByAgent } ? abs(target) : nil),
                rules.tier(leader: leader.name, command: arguments(leader.pid).joined(separator: " ")) != nil else { return }
            commands[root, default: ([], [])].members += members
            commands[root]!.targets.append(target)
        }
        for (pgid, group) in Dictionary(grouping: processes, by: \.pgid) where pgid > 1 && pgid != ownPgid {
            if group.contains(where: { spared.contains($0.pid) }) {
                for p in group where !spared.contains(p.pid) { add([p], leader: p, target: p.pid) }
            } else {
                add(group, leader: group.first { $0.pid == pgid } ?? group[0], target: -pgid)
            }
        }
        return commands.map { root, job in
            // An agent wraps commands in a long shell line; the biggest process says more.
            let biggest = job.members.max { $0.footprint < $1.footprint }!
            let main = job.members.first { $0.pid == root } ?? biggest
            let argv = arguments(biggest.pid)
            return Job(pgid: job.targets.contains(-main.pgid) ? main.pgid : main.pid,
                       bytes: job.members.reduce(0) { $0 + $1.footprint }, processes: job.members.count,
                       leader: biggest.name, command: argv.isEmpty ? biggest.name : argv.joined(separator: " "),
                       tier: .normal, agent: nil, targets: job.targets.sorted(), startedByAgent: true, livePid: main.pid,
                       toolCall: job.members.compactMap { launch($0).toolCall }.first)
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
