import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

/// A process table that a test makes up, and a record of the signals that a kill sends to it.
final class FakeMachine {
    var table: [ProcessInfoRecord]
    /// The program paths of the agents. Every other process runs an ordinary program.
    var paths: [Int32: String]
    /// Processes whose program path the kernel does not give.
    var unreadable: Set<Int32> = []
    /// False: the kernel lists no process group.
    var listsGroups = true
    var sent: [Sent] = []
    /// The programs that the runner started: each one is the path and the arguments.
    var launched: [[String]] = []
    /// Called just before each signal is recorded.
    var beforeSignal: (Sent) -> Void = { _ in }

    struct Sent: Equatable {
        let id: Int32
        let group: Bool
        let signal: Int32
    }

    init(_ table: [ProcessInfoRecord], paths: [Int32: String]) {
        self.table = table
        self.paths = paths
    }

    var machine: Machine {
        Machine(
            processes: { self.table },
            path: { self.unreadable.contains($0) ? nil : self.paths[$0] ?? "/usr/bin/tool" },
            arguments: { _ in [] },
            groupMembers: { pgid in self.listsGroups ? self.table.filter { $0.pgid == pgid }.map(\.pid) : [] },
            send: { id, group, signal in
                guard signal != 0 else { return false }  // a probe: every process is gone at once
                let sent = Sent(id: id, group: group, signal: signal)
                self.beforeSignal(sent)
                self.sent.append(sent)
                return true
            },
            launch: { self.launched.append([$0.executableURL?.path ?? ""] + ($0.arguments ?? [])) })
    }

    func signaled(_ signal: Int32) -> [Int32] { sent.filter { $0.signal == signal && !$0.group }.map(\.id) }
    func signaledGroups(_ signal: Int32) -> [Int32] { sent.filter { $0.signal == signal && $0.group }.map(\.id) }
}

/// A cause for a test that is not about the cause.
let someCause = Cause(reason: .compressorNow, value: 0.93, limit: 0.92)

/// A runner on a made-up machine. It notifies nobody and keeps its files in `directory`.
func runner(_ fake: FakeMachine, directory: String, _ change: (inout Config) -> Void = { _ in }) -> Runner {
    var config = devConfig()
    config.notifications = false
    change(&config)
    let runner = Runner(config: config, directory: directory)
    runner.machine = fake.machine
    return runner
}

@Suite struct AgentJobsTests {
    @Test func theBiggestJobOfTheUserIsSparedWhenNoAgentStartedIt() {
        let processes = [
            proc(50, ppid: 1, pgid: 50, "Browser", gb: 20),
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "python3", gb: 3),
        ]
        #expect(build(processes).map(\.pgid) == [400])
    }

    @Test func noJobUnderAnAgentMeansNoCandidate() {
        let processes = [
            proc(50, ppid: 1, pgid: 50, "Browser", gb: 20),
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "python3", gb: 1),
        ]
        #expect(build(processes).isEmpty)
    }

    @Test func aProcessNameIsNotEnoughToBeAnAgent() {
        let processes = [proc(300, ppid: 1, pgid: 300, "claude"), proc(400, ppid: 300, pgid: 400, "python3", gb: 3)]
        #expect(build(processes, paths: [300: "/tmp/claude"]).isEmpty)
        #expect(build(processes, paths: [300: "/tmp" + claudePath]).isEmpty)
        #expect(build(processes, paths: [300: "/tmp/codex"]).isEmpty)
        #expect(build(processes, paths: [300: claudePath]).map(\.pgid) == [400])
        #expect(build(processes, paths: [300: "/Users/dev/.local/share/claude/versions/2.1.296"]).map(\.pgid) == [400])
        #expect(build(processes, paths: [300: codexPath]).map(\.pgid) == [400])
    }

    @Test func aJobWhoseAgentEndedIsNotChosen() {
        let processes = [proc(400, ppid: 1, pgid: 400, "python3", gb: 30)]
        #expect(build(processes).isEmpty)
    }

    @Test func aCommandInItsOwnGroupIsOneJob() throws {
        let processes = [proc(300, ppid: 1, pgid: 300, "2.1.296"), proc(400, ppid: 300, pgid: 400, "zsh")]
            + (0..<6).map { proc(410 + $0, ppid: 400, pgid: 400, "worker", gb: 1) }
        let job = try #require(build(processes).first)
        #expect(job.pgid == 400)
        #expect(job.processes == 7)
        #expect(job.bytes == processes.dropFirst().reduce(UInt64(0)) { $0 + $1.footprint })
        #expect(job.members == nil)
    }

    @Test func twoChildrenInTheGroupOfTheAgentAreNotAddedTogether() {
        let processes = [
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(301, ppid: 300, pgid: 300, "node", gb: 1.5),
            proc(302, ppid: 300, pgid: 300, "node", gb: 1.5),
        ]
        #expect(build(processes).isEmpty)
    }

    @Test func aBigChildInTheGroupOfTheAgentDiesAndTheAgentGetsNoSignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296", gb: 0.4),
            proc(301, ppid: 300, pgid: 300, "codegraph", gb: 30),
            proc(302, ppid: 301, pgid: 300, "codegraph-worker", gb: 1),
            proc(303, ppid: 300, pgid: 300, "node", gb: 0.2),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(job.members == [301, 302])
        #expect(job.agent?.pid == 300)
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGKILL) == [301, 302])
        #expect(fake.sent.allSatisfy { !$0.group && $0.id != 300 && $0.id != 303 })
    }

    @Test func aJobUnderAnAgentUnderAnAgentDiesAndNeitherAgentGetsASignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "codex"),
            proc(500, ppid: 400, pgid: 500, "zsh"),
            proc(501, ppid: 500, pgid: 500, "python3", gb: 30),
        ], paths: [300: claudePath, 400: codexPath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(job.agent?.pid == 400)
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaledGroups(SIGKILL) == [500])
        #expect(fake.sent.allSatisfy { $0.group && $0.id == 500 })
    }

    @Test func aGroupThatHoldsAnotherAgentIsSignaledProcessByProcess() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh"),                 // the command of the outer agent
            proc(401, ppid: 400, pgid: 400, "codex", gb: 0.3),      // an inner agent in the same group
            proc(402, ppid: 400, pgid: 400, "python3", gb: 30),     // the runaway, next to it
            proc(403, ppid: 401, pgid: 400, "node", gb: 0.2),       // below the inner agent
        ], paths: [300: claudePath, 401: codexPath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(job.members == [400, 402])
        #expect(job.agent?.pid == 300)
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGKILL) == [400, 402])
        #expect(fake.sent.allSatisfy { !$0.group && $0.id != 401 && $0.id != 403 && $0.id != 300 })
    }

    @Test func aGroupThatGainedAnAgentAfterTheScanGetsNoSignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh", gb: 30),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)
        #expect(job.members == nil)

        fake.paths[400] = codexPath  // the shell ran `exec codex`
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.sent.isEmpty)
    }

    @Test func aGroupThatAStrangerJoinedAfterTheScanGetsNoSignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh"),
            proc(401, ppid: 400, pgid: 400, "python3", gb: 30),
            proc(940, ppid: 1, pgid: 940, "fish"),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)
        #expect(job.members == nil)

        fake.table.append(proc(950, ppid: 940, pgid: 400, "tool"))
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.sent.isEmpty)
        #expect(runner.candidates().first?.members == [400, 401])  // the next scan takes the job without the stranger
    }

    @Test func aChildForkedAfterTheScanDiesWithItsJob() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(301, ppid: 300, pgid: 300, "codegraph", gb: 30),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)

        fake.table.append(proc(305, ppid: 301, pgid: 300, "codegraph-worker", gb: 4))
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGSTOP) == [301, 305])
        #expect(fake.signaled(SIGKILL) == [301, 305])
    }

    @Test func aJobThatJoinsAGroupOfTheUserDiesAlone() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(901, ppid: 1, pgid: 900, "Browser Helper", gb: 2),  // the leader 900 of its group ended
            proc(902, ppid: 1, pgid: 900, "Browser Helper", gb: 2),
            proc(400, ppid: 300, pgid: 900, "python3", gb: 30),      // joined the group, and is its biggest process
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(runner.candidates().count == 1)
        #expect(job.members == [400])
        #expect(job.agent?.pid == 300)
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGKILL) == [400])
        #expect(fake.sent.allSatisfy { !$0.group && $0.id == 400 })
    }

    @Test func aJobThatJoinsAGroupOfTheUserIsStillAJob() {
        let processes = [
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(900, ppid: 1, pgid: 900, "Browser", gb: 2),
            proc(400, ppid: 300, pgid: 900, "python3", gb: 30),
        ]
        #expect(build(processes).map(\.members) == [[400]])
    }

    @Test func aProcessWithNoAgentAboveItIsSparedInTheGroupOfAJob() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh"),
            proc(401, ppid: 400, pgid: 400, "python3", gb: 30),
            proc(940, ppid: 1, pgid: 940, "fish"),
            proc(950, ppid: 940, pgid: 400, "tool", gb: 2),  // its parent lives and is no agent
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(job.members == [400, 401])
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGKILL) == [400, 401])
        #expect(fake.sent.allSatisfy { !$0.group && $0.id != 950 })
    }

    @Test func anOrphanInTheGroupOfALivingJobDiesWithIt() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh"),
            proc(401, ppid: 400, pgid: 401, "gtimeout"),
            proc(410, ppid: 1, pgid: 401, "Python", gb: 15),  // the parent of the two workers ended
            proc(411, ppid: 1, pgid: 401, "Python", gb: 15),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)

        let job = try #require(runner.candidates().first)
        #expect(job.members == nil)
        #expect(job.processes == 3)
        #expect(job.agent?.pid == 300)
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaledGroups(SIGKILL) == [401])
    }

    @Test func anOrphanInTheGroupThatAnAgentLeadsBelongsToNoAgent() {
        let processes = [
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(350, ppid: 1, pgid: 300, "helper", gb: 30),  // a wrapper started it, and then became the agent
        ]
        #expect(build(processes).isEmpty)
    }

    @Test func anOrphanBelongsToNoAgentWhenTheLeaderOfItsGroupMovedAway() {
        let processes = [
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(401, ppid: 300, pgid: 500, "zsh"),  // it has the number of the group, and is in another group
            proc(410, ppid: 1, pgid: 401, "Python", gb: 30),
        ]
        #expect(build(processes).isEmpty)
    }

    @Test func anOrphanInAGroupWithNoLeaderBelongsToNoAgent() {
        let processes = [
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(410, ppid: 1, pgid: 401, "Python", gb: 30),
        ]
        #expect(build(processes).isEmpty)
    }

    @Test func theDefaultPatternsHoldTheWholePath() {
        let home = NSHomeDirectory()
        let finder = AgentFinder(patterns: Rules(Config()).agents) { pid in
            [
                1: home + "/.local/share/claude/versions/2.1.296",
                2: home + "/.local/share/claude/versions/bundles/2.1.296@2e91923ba1d1.458a5791/claude.app/Contents/MacOS/claude",
                3: codexPath,
                4: "/tmp" + home + "/.local/share/claude/versions/2.1.296",
                5: "/tmp/codex",
                6: home + "/.local/share/claude/versions/2.1.296/extra",
            ][pid]
        }
        #expect((1...3).allSatisfy { finder.program($0) == .agent })
        #expect((4...6).allSatisfy { finder.program($0) == .other })
        #expect(finder.program(7) == .unknown)
    }

    @Test func aProcessWithAnUnknownProgramIsSparedLikeAnAgent() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh"),
            proc(401, ppid: 400, pgid: 400, "2.1.290", gb: 0.4),   // an agent whose program file an update deleted
            proc(402, ppid: 400, pgid: 400, "python3", gb: 30),
            proc(600, ppid: 1, pgid: 600, "2.1.290", gb: 0.4),     // one more, with no known agent above it
            proc(601, ppid: 600, pgid: 601, "python3", gb: 40),    // its job: nothing known started it
        ], paths: [300: claudePath])
        fake.unreadable = [401, 600]
        let runner = runner(fake, directory: directory)

        let jobs = runner.candidates()
        #expect(jobs.map(\.members) == [[400, 402]])
        #expect(jobs.first?.agent?.pid == 300)
        runner.kill(try #require(jobs.first), reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.signaled(SIGKILL) == [400, 402])
        #expect(fake.sent.allSatisfy { !$0.group && $0.id != 401 })
    }

    @Test func aGroupWhoseProcessBecameUnknownAfterTheScanGetsNoSignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh", gb: 30),
            proc(401, ppid: 400, pgid: 400, "tool"),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)
        #expect(job.members == nil)

        fake.unreadable = [401]
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.sent.isEmpty)
    }

    @Test func aGroupThatTheKernelDoesNotListGetsNoSignal() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(300, ppid: 1, pgid: 300, "2.1.296"),
            proc(400, ppid: 300, pgid: 400, "zsh", gb: 30),
        ], paths: [300: claudePath])
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)

        fake.listsGroups = false
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.sent.isEmpty)
    }

    @Test func aBadAgentPatternIsAConfigError() {
        #expect(throws: ConfigError.self) { try Config(toml: parseTOML("[agents]\npaths = [\"(unclosed\"]")) }
        #expect(throws: ConfigError.self) { try Config(toml: parseTOML("[agents]\nnames = [\"claude\"]")) }
    }

    @Test func theKernelNamesThisProcessAndItsGroup() throws {
        let path = try #require(System.path(getpid()))
        #expect(FileManager.default.isExecutableFile(atPath: path))
        #expect(System.groupMembers(getpgrp()).contains(getpid()))
    }
}
