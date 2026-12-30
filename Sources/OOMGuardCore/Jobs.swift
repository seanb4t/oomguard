import Foundation

/// The coding agent (Claude Code, Codex, ...) above a job.
public struct Agent: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let tty: String?
}

/// What the guard can kill: processes that a coding agent started. Shells, Claude and Codex
/// start every command in its own process group, so a worker pool is one job, and one `killpg`
/// reaches it with its detached children. A group that also holds an agent is never one job;
/// see `Jobs.build`.
public struct Job: Equatable, Sendable {
    public let pgid: Int32
    public let bytes: UInt64
    public let processes: Int
    public let leader: String
    public let command: String
    public var tier: Tier
    public var agent: Agent?
    /// nil: the job is its whole process group. Otherwise the group also holds an agent, the
    /// job is only these processes, and they are signaled one by one.
    public var members: [Int32]? = nil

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
    let agents: [NSRegularExpression]

    public init(_ config: Config) {
        func compile(_ patterns: [String]) -> [NSRegularExpression] { patterns.compactMap { try? NSRegularExpression(pattern: $0) } }
        prefer = compile(config.prefer)
        avoid = compile(config.avoid)
        never = compile(config.never)
        agents = compile(config.agentPaths)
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

/// What the guard knows about the program of a process.
public enum Program: Sendable {
    /// Its path matches a pattern of `agents.paths`.
    case agent
    /// Its path matches no pattern.
    case other
    /// The kernel gives no path, for example after an update deleted the program file. Such a
    /// process can be an agent, so it gets no signal, and it is the agent of no job.
    case unknown
}

/// Tells which processes are coding agents: those whose program path matches a pattern of
/// `agents.paths`. It remembers its answers, so make a new one for each scan.
public final class AgentFinder {
    let patterns: [NSRegularExpression]
    let path: (Int32) -> String?
    var answers: [Int32: Program] = [:]

    public init(patterns: [NSRegularExpression], path: @escaping (Int32) -> String?) {
        self.patterns = patterns
        self.path = path
    }

    public func program(_ pid: Int32) -> Program {
        if let answer = answers[pid] { return answer }
        var answer = Program.unknown
        if let text = path(pid) {
            let matches = patterns.contains { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
            answer = matches ? .agent : .other
        }
        answers[pid] = answer
        return answer
    }
}

public enum Jobs {
    /// Turns `processes` into the jobs that have an agent above them and are at least
    /// `minBytes` big, largest kill-candidate first. A job with no agent above it is never a
    /// candidate, whatever its size.
    ///
    /// A process group with no agent in it is one job, and the agent above its leader is its
    /// agent. A group that holds an agent is split, because a signal to the group would reach
    /// the agent: each child of such an agent is one job with the processes below it in the
    /// group, and the processes of the group that are below none of its agents are one more
    /// job. A process whose program is unknown is spared like an agent, and it is in no job.
    /// `arguments` is only called for jobs that are big enough.
    public static func build(
        processes: [ProcessInfoRecord], ownPgid: Int32, minBytes: UInt64, rules: Rules,
        program: (Int32) -> Program, arguments: (Int32) -> [String]
    ) -> [Job] {
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var groups: [Int32: [ProcessInfoRecord]] = [:]
        for p in processes where p.pgid != ownPgid && p.pgid > 1 { groups[p.pgid, default: []].append(p) }

        /// The nearest agent above `pid`, and the child of that agent on the way down to `pid`.
        func above(_ pid: Int32) -> (agent: ProcessInfoRecord, child: Int32)? {
            var child = pid
            var current = byPid[pid]?.ppid
            var hops = 0
            while let parent = current, parent > 1, let record = byPid[parent], hops < 64 {
                if program(parent) == .agent { return (record, child) }
                child = parent
                current = record.ppid
                hops += 1
            }
            return nil
        }

        var jobs: [Job] = []
        /// Adds `members` as one job if it is big enough, has an agent above it and no rule spares it.
        func add(_ members: [ProcessInfoRecord], pgid: Int32, lead: ProcessInfoRecord?, agent: ProcessInfoRecord?, wholeGroup: Bool) {
            let bytes = members.reduce(UInt64(0)) { $0 + $1.footprint }
            guard bytes >= minBytes, let leader = lead ?? members.max(by: { $0.footprint < $1.footprint }),
                  let agent = agent ?? above(leader.pid)?.agent else { return }
            let argv = arguments(leader.pid)
            let command = argv.isEmpty ? leader.name : argv.joined(separator: " ")
            guard let tier = rules.tier(leader: leader.name, command: command) else { return }
            jobs.append(Job(pgid: pgid, bytes: bytes, processes: members.count, leader: leader.name, command: command, tier: tier,
                            agent: Agent(pid: agent.pid, name: agent.name, tty: agent.tty),
                            members: wholeGroup ? nil : members.map(\.pid).sorted()))
        }

        for (pgid, group) in groups {
            guard group.reduce(UInt64(0), { $0 + $1.footprint }) >= minBytes else { continue }
            if group.allSatisfy({ program($0.pid) == .other }) {
                add(group, pgid: pgid, lead: group.first { $0.pid == pgid }, agent: nil, wholeGroup: true)
                continue
            }
            let agentsInside = Set(group.map(\.pid).filter { program($0) == .agent })
            var below: [Int32: (agent: ProcessInfoRecord, members: [ProcessInfoRecord])] = [:]
            var rest: [ProcessInfoRecord] = []
            for p in group where program(p.pid) == .other {
                if let (agent, child) = above(p.pid), agentsInside.contains(agent.pid) {
                    below[child, default: (agent, [])].members.append(p)
                } else {
                    rest.append(p)
                }
            }
            for (child, entry) in below {
                add(entry.members, pgid: pgid, lead: entry.members.first { $0.pid == child }, agent: entry.agent, wholeGroup: false)
            }
            add(rest, pgid: pgid, lead: rest.first { $0.pid == pgid }, agent: nil, wholeGroup: false)
        }
        return jobs.sorted { ($0.tier, $0.bytes) > ($1.tier, $1.bytes) }
    }

    /// The processes of group `pgid` that are below `pids`, are not in `pids`, and are neither
    /// an agent nor unknown: what a process forked between the scan and its stop.
    public static func descendants(
        of pids: [Int32], pgid: Int32, processes: [ProcessInfoRecord], program: (Int32) -> Program
    ) -> [Int32] {
        var known = Set(pids)
        var found: [Int32] = []
        var grew = true
        while grew {
            grew = false
            for p in processes where p.pgid == pgid && !known.contains(p.pid) && known.contains(p.ppid) && program(p.pid) == .other {
                known.insert(p.pid)
                found.append(p.pid)
                grew = true
            }
        }
        return found
    }
}
