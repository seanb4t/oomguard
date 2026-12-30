import Darwin
import Foundation

/// The calls that read other processes and signal them. Tests replace them.
struct Machine {
    var processes: () -> [ProcessInfoRecord] = { System.processes() }
    var path: (Int32) -> String? = System.path
    var arguments: (Int32) -> [String] = System.arguments
    var groupMembers: (Int32) -> [Int32] = System.groupMembers
    /// Sends `signal` to process `id`, or to process group `id`. False if nothing took it.
    var send: (_ id: Int32, _ group: Bool, _ signal: Int32) -> Bool = { id, group, signal in
        (group ? Darwin.killpg(id, signal) : Darwin.kill(id, signal)) == 0
    }
    /// Starts a program: osascript for a notification, or /bin/sh for a hook. Nothing else.
    var launch: (Process) throws -> Void = { try $0.run() }
}

/// What a kill signals: a whole process group, or processes one by one.
enum Target: Equatable {
    case group(Int32)
    case processes([Int32])
}

/// Carries out the engine's actions: sampling, scanning, signals, notifications and hooks.
/// It types nothing into a terminal: an agent learns of a kill from the files of the recorder.
public final class Runner {
    var machine = Machine()
    /// The level and the time of the last write of status.json.
    var published: (level: Level, time: Double)?
    /// True while the last reading gave no room for swap.
    var swapRoomUnknown = false
    let config: Config
    var engine: Engine
    let rules: Rules
    let recorder: Recorder
    let ownPgid = getpgrp()
    /// Overrides applied to every reading (for testing rules and hooks without a memory crisis).
    let simulate: ((inout Signals) -> Void)?

    public init(config: Config, simulate: ((inout Signals) -> Void)? = nil, directory: String = Config.stateDirectory) {
        self.config = config
        self.simulate = simulate
        self.engine = Engine(config: config)
        self.rules = Rules(config)
        self.recorder = Recorder(enabled: config.recorderEnabled, maxMB: config.recorderMaxMB, directory: directory)
    }

    /// `protection` says what happened to the guard's own jetsam band, for the start-up line.
    public func run(protection: String? = nil) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        log("oomguard started (pid \(getpid())\(config.dryRun ? ", dry run" : "")); kills the biggest job of a coding agent over "
            + "\(config.minSizeGB)GB at \(percent(config.killOccupancy)) compressor occupancy, under "
            + "\(Int(config.killEtaSeconds))s to full, or under \(config.killHeadroomGB)GB of swap headroom")
        if let protection { log(protection) }
        if simulate != nil { log("SIMULATING readings: kills are real unless --dry-run") }
        while true {
            var signals = System.signals()
            simulate?(&signals)
            noteSwapRoom(signals)
            let tick = engine.step(signals) { self.candidates().first }
            let eventful = !tick.actions.isEmpty
            recorder.record(tick.sample, top: tick.top, durable: eventful)
            publish(tick)  // before the actions: a kill can take seconds
            for action in tick.actions { perform(action, sample: tick.sample) }
            Thread.sleep(forTimeInterval: config.intervalSeconds)
        }
    }

    /// Kill candidates, best first: the jobs that have a coding agent above them.
    public func candidates(minBytes: UInt64? = nil) -> [Job] {
        Jobs.build(
            processes: machine.processes(), ownPgid: ownPgid,
            minBytes: minBytes ?? UInt64(config.minSizeGB * 1_073_741_824), rules: rules,
            program: agentFinder().program, arguments: machine.arguments)
    }

    func agentFinder() -> AgentFinder { AgentFinder(patterns: rules.agents, path: machine.path) }

    /// What a kill of `job` can signal now. An agent gets no signal, and neither does a process
    /// whose program is unknown. A group is signaled as a whole only if the guard can list it
    /// and each of its processes is known to be no agent and belongs to the agent of the job.
    /// The checks run again here, because between the scan and the kill a process of the job
    /// can become an agent, and a process of another owner can join the group.
    func target(of job: Job) -> Target? {
        let finder = agentFinder()
        if let members = job.members {
            let allowed = members.filter { finder.program($0) == .other }
            return allowed.isEmpty ? nil : .processes(allowed)
        }
        let group = machine.groupMembers(job.pgid)
        guard let agent = job.agent, group.allSatisfy({ finder.program($0) == .other }) else { return nil }
        // The table is read after the group, so a process of the group that is not in it has ended.
        let byPid = Dictionary(machine.processes().map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let live = group.compactMap { byPid[$0] }
        let sameJob = live.allSatisfy { Jobs.owner(of: $0, in: byPid, program: finder.program)?.agent.pid == agent.pid }
        return !live.isEmpty && sameJob ? .group(job.pgid) : nil
    }

    func send(_ signal: Int32, to target: Target) {
        switch target {
        case .group(let pgid): _ = machine.send(pgid, true, signal)
        case .processes(let pids): for pid in pids { _ = machine.send(pid, false, signal) }
        }
    }

    func alive(_ target: Target) -> Bool {
        switch target {
        case .group(let pgid): machine.send(pgid, true, 0)
        case .processes(let pids): pids.contains { machine.send($0, false, 0) }
        }
    }

    /// status.json is written again after this long while the level is ok, and while it is tight.
    static let statusSeconds: Double = 60
    static let tightStatusSeconds: Double = 5

    /// Writes status.json when the level changed, and when the file is old enough. The clock
    /// is the time of the sample.
    func publish(_ tick: Tick) {
        let time = tick.sample.signals.time
        if let last = published, last.level == tick.level,
           time - last.time < (tick.level == .tight ? Runner.tightStatusSeconds : Runner.statusSeconds) { return }
        // A calm sample looks up no job, so look once for each write.
        let top = tick.top ?? candidates().first
        recorder.publish(Status(time: time, level: tick.level, headroom: tick.sample.signals.headroom,
                                top: top.flatMap { job in job.agent.map { (job.bytes, $0.pid) } }))
        published = (tick.level, time)
    }

    func log(_ message: String) { recorder.event(message) }

    /// Writes an event about a job. `message` gets the text that stands for the job: with its
    /// command line for the event log, and with the name of its leader for the service log.
    func log(_ job: Job, _ message: (String) -> String) {
        recorder.event(message(describe(job)), service: message(outline(job)))
    }

    /// Writes one line when the room for swap stops being readable, and one when it is back.
    func noteSwapRoom(_ signals: Signals) {
        guard (signals.headroom == nil) != swapRoomUnknown else { return }
        swapRoomUnknown.toggle()
        log(swapRoomUnknown ? "the room for swap cannot be read; the swap headroom triggers are off until it can"
                            : "the room for swap can be read again; the swap headroom triggers are on")
    }

    func perform(_ action: Action, sample: Sample) {
        switch action {
        case .log(let message):
            log(message)
        case .warn(let job, let reasons, let cause):
            if let job { log(job) { "WARN \(reasons); biggest job \($0)" } } else { log("WARN \(reasons)") }
            recorder.append(Event(kind: .warn, time: sample.signals.time, agentPid: job?.agent?.pid, bytes: job?.bytes, cause: cause))
            notify("Memory is getting tight (\(reasons))." + (job.map { " Biggest job: \(short($0)), \(gb($0.bytes))." } ?? ""))
            if let job { hook(config.onWarn, event: "warn", job: job) }
        case .agentJob(let job):
            guard let agent = job.agent else { return }
            log(job) { "AGENT \(agent.name) pid \(agent.pid) is above \($0)" }
            hook(config.onAgentJob, event: "agent_job", job: job, extra: [
                "OOMGUARD_AGENT_PID": String(agent.pid), "OOMGUARD_AGENT_NAME": agent.name,
            ])
        case .kill(let job, let reasons, let immediate, let cause):
            kill(job, reasons: reasons, immediate: immediate, cause: cause, sample: sample)
        }
    }

    func kill(_ job: Job, reasons: String, immediate: Bool, cause: Cause, sample: Sample) {
        let s = sample.signals
        let state = "\(reasons); compressor \(percent(s.occupancy)), swap headroom \(s.headroom.map(gb) ?? "unknown"), pressure \(s.pressure)"
        if config.dryRun {
            log(job) { "DRY RUN would kill \($0) [\(state)]" }
            recorder.append(Event(kind: .wouldKill, time: s.time, agentPid: job.agent?.pid, bytes: job.bytes, cause: cause))
            notify("Would kill \(short(job)) (\(gb(job.bytes))). Dry run: nothing was killed.")
            return
        }
        guard var target = target(of: job) else {
            log(job) { "NO KILL of \($0): it is gone, or a process in it can be a coding agent or belongs to no job of this agent; the next sample looks again [\(state)]" }
            return
        }
        // Stop the job growing before anything else: stopping is instant and needs no memory.
        send(SIGSTOP, to: target)
        if case .processes(let stopped) = target {
            // A process can fork between the scan and its stop. Its new children are in the job too.
            let late = Jobs.descendants(of: stopped, pgid: job.pgid, processes: machine.processes(), program: agentFinder().program)
            send(SIGSTOP, to: .processes(late))
            target = .processes(stopped + late)
        }
        log(job) { "KILL \($0) [\(state)]" }
        // The line is on disk before a signal that ends the job, so a reader that sees the job
        // end finds the line. Only the stop signal comes before it.
        recorder.append(Event(kind: .kill, time: s.time, agentPid: job.agent?.pid, bytes: job.bytes, cause: cause))
        if !immediate {
            hook(config.preKill, event: "pre_kill", job: job, wait: true)
            if config.termSeconds > 0 {
                send(SIGTERM, to: target)
                send(SIGCONT, to: target)  // a stopped process cannot run its SIGTERM handler
                waitForExit(target, seconds: config.termSeconds)
            }
        }
        send(SIGKILL, to: target)
        waitForExit(target, seconds: 10)
        if alive(target) { log("group \(job.pgid) still has processes of the job 10s after SIGKILL") }
        notify("Killed \(short(job)) (\(gb(job.bytes))) before this Mac ran out of memory.")
        hook(config.postKill, event: "post_kill", job: job)
    }

    func waitForExit(_ target: Target, seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, alive(target) { Thread.sleep(forTimeInterval: 0.1) }
    }

    // MARK: side effects

    /// The arguments for osascript. The script is fixed and the text follows it as an argument,
    /// so no text of a job can become part of the script.
    static func notification(_ message: String) -> [String] {
        ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"oomguard\"", "-e", "end run",
         "--", message]
    }

    func notify(_ message: String) {
        guard config.notifications else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = Runner.notification(message)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? machine.launch(process)
    }

    func hook(_ command: String, event: String, job: Job, extra: [String: String] = [:], wait: Bool = false) {
        guard !command.isEmpty else { return }
        var env = ProcessInfo.processInfo.environment
        env["OOMGUARD_EVENT"] = event
        env["OOMGUARD_PGID"] = String(job.pgid)
        env["OOMGUARD_BYTES"] = String(job.bytes)
        env["OOMGUARD_COMMAND"] = job.command
        env["OOMGUARD_DRY_RUN"] = config.dryRun ? "1" : "0"
        env.merge(extra) { _, new in new }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = env
        do {
            try machine.launch(process)
        } catch {
            log("hook \(event) failed to start: \(error)")
            return
        }
        guard wait else { return }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            log("hook \(event) still running after 3s; continuing without it")
        }
    }
}

public func gb(_ bytes: UInt64) -> String { String(format: "%.1fGB", Double(bytes) / 1_073_741_824) }

func short(_ job: Job) -> String {
    let words = job.command.split(separator: " ").prefix(3).map { ($0 as NSString).lastPathComponent }
    return String(words.joined(separator: " ").prefix(60))
}

/// `describe` with the name of the leader in place of the command line.
public func outline(_ job: Job) -> String {
    "\(gb(job.bytes)) \(job.members == nil ? "group" : "part of group") \(job.pgid) (\(job.processes) processes): \(job.leader)"
}

public func describe(_ job: Job) -> String {
    "\(gb(job.bytes)) \(job.members == nil ? "group" : "part of group") \(job.pgid) (\(job.processes) processes): \(job.command.prefix(160))"
}
