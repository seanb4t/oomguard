import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

/// The lines of events.jsonl in `directory`, each as a JSON object.
func eventLines(_ directory: String) throws -> [[String: Any]] {
    let path = (directory as NSString).appendingPathComponent("events.jsonl")
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    return try text.split(separator: "\n").map {
        try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
}

/// status.json in `directory` as a JSON object.
func status(_ directory: String) throws -> [String: Any] {
    let path = (directory as NSString).appendingPathComponent("status.json")
    return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
}

func inode(_ path: String) -> ino_t {
    var info = stat()
    return stat(path, &info) == 0 ? info.st_ino : 0
}

/// One agent (pid 9870) with one job of 31 GB in its own group.
func oneJob(command: String = "python3") -> FakeMachine {
    FakeMachine([
        proc(9870, ppid: 1, pgid: 9870, "2.1.296"),
        proc(400, ppid: 9870, pgid: 400, command, gb: 31),
    ], paths: [9870: claudePath])
}

func tick(_ t: Double, _ level: Level, top: Job? = nil, headroomGB: Double = 70) -> Tick {
    Tick(sample: sample(reading(t, headroomGB: headroomGB)), top: top, level: level, actions: [])
}

@Suite struct ReaderFilesTests {
    // MARK: The watcher records each kill for readers

    @Test func aKillAppendsOneLineWithTheAgentAndTheSize() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = oneJob()
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)

        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        let lines = try eventLines(directory)
        #expect(lines.count == 1)
        let line = try #require(lines.last)
        #expect(line["v"] as? Int == 1)
        #expect(line["kind"] as? String == "kill")
        #expect(line["agent_pid"] as? Int == 9870)
        #expect(line["bytes"] as? UInt64 == 31 * GB)
        #expect(line["time"] as? String == "1970-01-01T00:16:40Z")  // the sample of the kill, at 1000 s
        #expect(fake.signaledGroups(SIGKILL) == [400])
    }

    @Test func aLogOnlyRunSendsNoSignalAndWritesWouldKill() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = oneJob()
        let runner = runner(fake, directory: directory) { $0.dryRun = true }
        let job = try #require(runner.candidates().first)

        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(fake.sent.isEmpty)
        #expect(try eventLines(directory).map { $0["kind"] as? String } == ["would-kill"])
    }

    @Test func noLineHoldsTheCommandLineOfTheJob() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(9870, ppid: 1, pgid: 9870, "2.1.296"),
            proc(400, ppid: 9870, pgid: 400, "curl-name-tok", gb: 31),
        ], paths: [9870: claudePath])
        let runner = runner(fake, directory: directory)
        runner.machine.arguments = { _ in ["curl", "-H", "Authorization: Bearer tok-9f3a"] }
        let job = try #require(runner.candidates().first)
        #expect(job.command.contains("tok-9f3a"))

        runner.perform(.warn(job, reasons: "test", cause: someCause), sample: sample())
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        let text = try String(contentsOfFile: (directory as NSString).appendingPathComponent("events.jsonl"), encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2)
        #expect(!text.contains("tok"))
        #expect(!text.contains("curl"))
    }

    @Test func theReasonIsACodeWithItsNumbersInOwnFields() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = oneJob()
        let runner = runner(fake, directory: directory)
        let job = try #require(runner.candidates().first)

        // The room for swap stays at 3 GB, below the limit of 4 GB: the second sample kills.
        var engine = Engine(config: runner.config)
        var kills: [Action] = []
        for second in 0..<3 {
            let tick = engine.step(reading(Double(second), headroomGB: 3)) { job }
            kills += tick.actions.filter { if case .kill = $0 { true } else { false } }
            for action in tick.actions { runner.perform(action, sample: tick.sample) }
        }

        #expect(kills.count == 1)
        let line = try #require(try eventLines(directory).last { $0["kind"] as? String == "kill" })
        #expect(line["reason"] as? String == "swap-room")
        #expect(line["value"] as? Double == Double(3 * GB))
        #expect(line["limit"] as? Double == Double(4 * GB))
    }

    @Test func eachTriggerHasItsOwnCode() {
        func first(_ config: Config = Config(), _ make: (Double) -> Signals) -> Cause? {
            var engine = Engine(config: config)
            for second in 0..<60 {
                for action in engine.step(make(Double(second)), victim: { job() }).actions {
                    if case .kill(_, _, _, let cause) = action { return cause }
                }
            }
            return nil
        }
        #expect(first { reading($0, occupancy: 0.93) } == Cause(reason: .compressorNow, value: 0.93, limit: 0.92))
        #expect(first { reading($0, occupancy: 0.86) } == Cause(reason: .compressor, value: 0.86, limit: 0.85))
        #expect(first { reading($0, headroomGB: 1) } == Cause(reason: .swapRoomNow, value: Double(GB), limit: Double(2 * GB)))
        #expect(first { reading($0, headroomGB: 3) } == Cause(reason: .swapRoom, value: Double(3 * GB), limit: Double(4 * GB)))
        #expect(first { reading($0, pressure: .critical) }?.reason == .pressure)
        // From 50% the compressor fills by 1% each second: full in under 60 s.
        #expect(first { reading($0, occupancy: min(0.5 + 0.01 * $0, 0.8)) }?.reason == .timeToFull)
    }

    // MARK: The event is on disk before the kill

    @Test func theEventLineIsOnDiskBeforeTheFirstFatalSignal() throws {
        for immediate in [true, false] {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(atPath: directory) }
            let fake = oneJob()
            let runner = runner(fake, directory: directory) { $0.termSeconds = 1 }
            let job = try #require(runner.candidates().first)
            // The steps of the kill, in order: each signal, with the count of event lines on disk then.
            var steps: [(signal: Int32, lines: Int)] = []
            fake.beforeSignal = { sent in steps.append((sent.signal, (try? eventLines(directory).count) ?? -1)) }

            runner.kill(job, reasons: "test", immediate: immediate, cause: someCause, sample: sample())

            #expect(steps.first?.signal == SIGSTOP)
            let fatal = steps.filter { $0.signal == SIGTERM || $0.signal == SIGKILL }
            #expect(fatal.map(\.signal) == (immediate ? [SIGKILL] : [SIGTERM, SIGKILL]))
            #expect(fatal.allSatisfy { $0.lines == 1 })
        }
    }

    // MARK: The watcher publishes its state

    @Test func aChangeOfTheLevelIsInTheFileAfterTheSameSample() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = runner(oneJob(), directory: directory)

        runner.publish(tick(0, .ok))
        #expect(try status(directory)["level"] as? String == "ok")
        runner.publish(tick(1, .tight, headroomGB: 20))
        let tight = try status(directory)
        #expect(tight["v"] as? Int == 1)
        #expect(tight["level"] as? String == "tight")
        #expect(tight["time"] as? String == "1970-01-01T00:16:41Z")
        #expect(tight["headroom_bytes"] as? UInt64 == 20 * GB)
        runner.publish(tick(2, .ok))
        #expect(try status(directory)["level"] as? String == "ok")
    }

    @Test func inAQuietTimeTheFileIsNeverOlderThanAMinute() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = runner(oneJob(), directory: directory)
        let path = (directory as NSString).appendingPathComponent("status.json")
        var writes = 0
        var last: ino_t = 0

        for second in 0..<200 {
            runner.publish(tick(Double(second), .ok))
            let published = try #require(runner.published)
            #expect(Double(second) + 1000 - published.time <= 60)
            if inode(path) != last { writes += 1; last = inode(path) }
        }

        #expect(writes == 4)  // at 0, 60, 120 and 180 s, not each second
    }

    @Test func aWriteReplacesTheFileInOneStep() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = runner(oneJob(), directory: directory)
        let path = (directory as NSString).appendingPathComponent("status.json")

        runner.publish(tick(0, .ok))
        // A reader that opened the file before the next write keeps the whole old object.
        let reader = try #require(FileHandle(forReadingAtPath: path))
        defer { try? reader.close() }
        let old = inode(path)
        runner.publish(tick(1, .tight))

        #expect(inode(path) != old)
        let seen = try #require(try JSONSerialization.jsonObject(with: reader.readDataToEndOfFile()) as? [String: Any])
        #expect(seen["level"] as? String == "ok")
        #expect(try status(directory)["level"] as? String == "tight")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasPrefix("status") } == ["status.json"])
        #expect(mode(path) == 0o600)
    }

    @Test func topIsNullWhenNoJobOfTheMinimumSizeRunsUnderAnAgent() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([
            proc(50, ppid: 1, pgid: 50, "Browser", gb: 20),
            proc(9870, ppid: 1, pgid: 9870, "2.1.296"),
            proc(400, ppid: 9870, pgid: 400, "python3", gb: 1),
        ], paths: [9870: claudePath])
        let runner = runner(fake, directory: directory)

        runner.publish(tick(0, .tight))

        let file = try status(directory)
        #expect(file["level"] as? String == "tight")
        #expect(file["top"] is NSNull)
    }

    @Test func topIsTheBiggestJobUnderAnAgent() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = runner(oneJob(), directory: directory)

        runner.publish(tick(0, .ok))  // a calm sample carries no job: the write looks for one

        let top = try #require(try status(directory)["top"] as? [String: Any])
        #expect(top["bytes"] as? UInt64 == 31 * GB)
        #expect(top["agent_pid"] as? Int == 9870)
        #expect(top.count == 2)
    }

    @Test func whileTightTheFileIsWrittenAgainAfterFiveSeconds() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = runner(oneJob(), directory: directory)

        for second in 0..<12 { runner.publish(tick(Double(second), .tight, headroomGB: 20 - Double(second))) }

        #expect(try status(directory)["headroom_bytes"] as? UInt64 == 10 * GB)  // written at 0, 5 and 10 s
    }

    // MARK: The level follows the warning conditions

    @Test func aLowRoomForSwapGivesTheLevelTight() {
        var config = Config()
        config.warnHeadroomGB = 30
        var engine = Engine(config: config)
        #expect(engine.step(reading(0, headroomGB: 31), victim: { nil }).level == .ok)
        #expect(engine.step(reading(1, headroomGB: 29), victim: { nil }).level == .tight)
        #expect(engine.step(reading(2, headroomGB: 31), victim: { nil }).level == .ok)
    }

    @Test func aFullCompressorGivesTheLevelTight() {
        var engine = Engine(config: Config())
        #expect(engine.step(reading(0, occupancy: 0.62), victim: { nil }).level == .tight)
    }

    @Test func littleFreeMemoryAloneGivesTheLevelOk() {
        var engine = Engine(config: Config())
        let tick = engine.step(reading(0, occupancy: 0.2, freeRAM: 30), victim: { nil })
        #expect(tick.sample.tight)  // little memory is free
        #expect(tick.level == .ok)  // and no warning condition holds
    }
}
