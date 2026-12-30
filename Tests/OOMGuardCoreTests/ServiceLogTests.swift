import Darwin
import Foundation
import Testing
@testable import OOMGuardCore

@Suite struct ServiceLogTests {
    @Test func theServiceLogNamesTheJobWithoutItsCommandLine() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = oneJob(command: "curl")
        let runner = runner(fake, directory: directory)
        runner.machine.arguments = { _ in ["curl", "-H", "Authorization: Bearer tok-9f3a"] }
        var service: [String] = []
        runner.recorder.service = { service.append($0) }
        let job = try #require(runner.candidates().first)

        runner.perform(.warn(job, reasons: "test", cause: someCause), sample: sample())
        runner.perform(.agentJob(job), sample: sample())
        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(service.count == 3)
        #expect(service.allSatisfy { $0.contains("31.0GB group 400 (1 processes): curl") && !$0.contains("tok-9f3a") })
        let events = try String(contentsOfFile: directory + "/events.log", encoding: .utf8)
        #expect(events.split(separator: "\n").count == 3)
        #expect(events.split(separator: "\n").allSatisfy { $0.contains("Bearer tok-9f3a") })
    }

    @Test func aLineOfADryRunAndOfASparedJobHoldsNoCommandLine() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = oneJob(command: "curl")
        fake.listsGroups = false
        let runner = runner(fake, directory: directory)
        let dry = OOMGuardCoreTests.runner(fake, directory: directory) { $0.dryRun = true }
        var service: [String] = []
        for one in [runner, dry] {
            one.machine.arguments = { _ in ["curl", "-H", "Authorization: Bearer tok-9f3a"] }
            one.recorder.service = { service.append($0) }
        }
        let job = try #require(runner.candidates().first)

        runner.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())
        dry.kill(job, reasons: "test", immediate: true, cause: someCause, sample: sample())

        #expect(service.count == 2)
        #expect(service[0].contains("NO KILL of 31.0GB group 400 (1 processes): curl:"))
        #expect(service[1].contains("DRY RUN would kill 31.0GB group 400 (1 processes): curl ["))
        #expect(service.allSatisfy { !$0.contains("tok-9f3a") })
        #expect(fake.sent.isEmpty)
    }
}
