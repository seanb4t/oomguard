import Testing
@testable import OOMGuardCore

let GB: UInt64 = 1_073_741_824

func proc(_ pid: Int32, ppid: Int32, pgid: Int32, _ name: String, gb: Double = 0.01, tty: String? = nil) -> ProcessInfoRecord {
    ProcessInfoRecord(pid: pid, ppid: ppid, pgid: pgid, uid: 501, name: name, tty: tty, footprint: UInt64(gb * Double(GB)))
}

/// The 2026-10-10 crash: a Claude session ran `timeout python3 make_dataset.py`, which
/// started ten ~5GB workers in their own process group. The same session also runs a build.
let crash: [ProcessInfoRecord] = [
    proc(100, ppid: 1, pgid: 100, "tmux"),
    proc(200, ppid: 100, pgid: 200, "fish", tty: "ttys004"),
    proc(300, ppid: 200, pgid: 300, "2.1.296", gb: 0.4, tty: "ttys004"),  // Claude Code reports its version as its name
    proc(301, ppid: 300, pgid: 300, "node", gb: 0.2, tty: "ttys004"),     // its MCP server
    proc(400, ppid: 300, pgid: 400, "zsh", tty: "ttys004"),
    proc(401, ppid: 400, pgid: 401, "gtimeout", tty: "ttys004"),
    proc(402, ppid: 401, pgid: 401, "Python", gb: 0.1, tty: "ttys004"),
] + (0..<10).map { proc(410 + $0, ppid: 402, pgid: 401, "Python", gb: 5.2, tty: "ttys004") }
    + [
        proc(500, ppid: 300, pgid: 500, "zsh", tty: "ttys004"),
        proc(501, ppid: 500, pgid: 500, "cargo", gb: 6, tty: "ttys004"),
        proc(900, ppid: 1, pgid: 900, "OrbStack Helper", gb: 6),
    ]

let argv: [Int32: [String]] = [
    300: ["claude", "--resume", "abc"],
    401: ["timeout", "3000", "python3", "make_dataset.py"],
    500: ["zsh", "-c", "cargo build"],
    900: ["/Applications/OrbStack.app/Contents/MacOS/OrbStack Helper", "vmgr"],
]

/// The program paths that the kernel reports. Only these decide what an agent is.
let claudePath = "/Users/dev/.local/share/claude/versions/bundles/2.1.296@2e91923ba1d1.458a5791/claude.app/Contents/MacOS/claude"
let codexPath = "/opt/homebrew/Caskroom/codex/0.180.0/bin/codex"

/// A config whose agents are the Claude Code and the Codex of the user "dev".
func devConfig() -> Config {
    var config = Config()
    config.agentPaths = [
        "^/Users/dev/\\.local/share/claude/versions/[^/]+$",
        "^/Users/dev/\\.local/share/claude/versions/bundles/[^/]+/claude\\.app/Contents/MacOS/claude$",
        "^/opt/homebrew/Caskroom/codex/[^/]+/bin/codex$",
    ]
    return config
}

/// A process with no entry in `paths` runs an ordinary program. One in `unreadable` has no path.
func finder(_ paths: [Int32: String], _ config: Config = devConfig(), unreadable: Set<Int32> = []) -> AgentFinder {
    AgentFinder(patterns: Rules(config).agents) { unreadable.contains($0) ? nil : paths[$0] ?? "/usr/bin/tool" }
}

func build(_ processes: [ProcessInfoRecord], _ config: Config = devConfig(), minGB: Double = 2,
           paths: [Int32: String] = [300: claudePath], unreadable: Set<Int32> = []) -> [Job] {
    Jobs.build(processes: processes, ownPgid: 1, minBytes: UInt64(minGB * Double(GB)), rules: Rules(config),
               program: finder(paths, config, unreadable: unreadable).program) { argv[$0] ?? [] }
}

@Test func groupsWorkerPoolIntoOneJobUnderTheAgent() throws {
    let jobs = build(crash)
    #expect(jobs.map(\.pgid) == [401, 500])
    let pool = try #require(jobs.first)
    #expect(pool.processes == 12)
    #expect(pool.bytes > 52 * GB)
    #expect(pool.command == "timeout 3000 python3 make_dataset.py")
    #expect(pool.agent == Agent(pid: 300, name: "2.1.296", tty: "ttys004"))
    #expect(pool.members == nil)
}

@Test func preferAvoidAndNeverReorderCandidates() {
    var config = devConfig()
    config.avoid = ["make_dataset"]
    #expect(build(crash, config).map(\.pgid) == [500, 401])  // avoided job goes last despite its size

    config = devConfig()
    config.prefer = ["cargo"]
    #expect(build(crash, config).first?.pgid == 500)

    config = devConfig()
    config.never = ["^gtimeout$"]
    #expect(build(crash, config).map(\.pgid) == [500])
}

@Test func defaultNeverListSparesTheDesktopAndSmallJobs() {
    let processes = [
        proc(5, ppid: 1, pgid: 5, "2.1.296"),
        proc(10, ppid: 5, pgid: 10, "Finder", gb: 3), proc(20, ppid: 5, pgid: 20, "small", gb: 1),
    ]
    #expect(build(processes, paths: [5: claudePath]).isEmpty)
}

@Test func ownGroupIsNeverACandidate() {
    let processes = [proc(5, ppid: 1, pgid: 5, "2.1.296"), proc(10, ppid: 5, pgid: 10, "oomguard-dev", gb: 3)]
    let jobs = Jobs.build(processes: processes, ownPgid: 10, minBytes: 0, rules: Rules(devConfig()),
                          program: finder([5: claudePath]).program) { _ in [] }
    #expect(jobs.isEmpty)
}
