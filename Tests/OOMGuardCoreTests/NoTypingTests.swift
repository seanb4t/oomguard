import Foundation
import Testing
@testable import OOMGuardCore

@Suite struct NoTypingTests {
    @Test func aWarningAboutAJobOfAnAgentStartsOnlyTheNotificationAndTheHook() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([], paths: [:])
        let runner = runner(fake, directory: directory) {
            $0.notifications = true
            $0.onAgentJob = "true"
        }
        let job = job(agent: Agent(pid: 300, name: "claude", tty: "ttys004"))

        runner.perform(.warn(job, reasons: "compressor 62% full", cause: someCause), sample: sample())
        runner.perform(.agentJob(job), sample: sample())

        #expect(fake.launched.map(\.first) == ["/usr/bin/osascript", "/bin/sh"])
        #expect(fake.launched.last == ["/bin/sh", "-c", "true"])
        #expect(!fake.launched.joined().contains { $0.localizedCaseInsensitiveContains("tmux") || $0.contains("send-keys") })
    }

    @Test func withNoHookAndNoNotificationAWarningStartsNothing() {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let fake = FakeMachine([], paths: [:])
        let runner = runner(fake, directory: directory)
        let job = job(agent: Agent(pid: 300, name: "claude", tty: "ttys004"))

        runner.perform(.warn(job, reasons: "compressor 62% full", cause: someCause), sample: sample())
        runner.perform(.agentJob(job), sample: sample())

        #expect(fake.launched.isEmpty)
    }

    @Test func theOldKeysForTypingAreConfigErrors() {
        #expect {
            try Config(toml: parseTOML("[agents]\ntmux = \"/usr/bin/tmux\""))
        } throws: { "\($0)".contains("unknown key agents.tmux") }
        #expect {
            try Config(toml: parseTOML("[agents]\nmessage = \"stop the job\""))
        } throws: { "\($0)".contains("unknown key agents.message") }
    }
}
