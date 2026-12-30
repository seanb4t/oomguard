# Changelog

## 0.3.0-sb

The first release of the fork [seanb4t/oomguard](https://github.com/seanb4t/oomguard).
[PATCHES.md](PATCHES.md) gives the reason for each change.

- Only a job that a coding agent started can be killed. An agent is found by its program path
  (`agents.paths` replaces `agents.names`) and never gets a signal. A process whose program is
  unknown is spared like an agent.
- Each process belongs to the nearest agent above it. A process group gets one signal only
  if all of its processes belong to the same agent, and the guard checks that again just
  before the kill. Every other group is signaled process by process. An orphan stays in the
  job of the leader of its group while that leader lives and is no agent.
- A failed reading of the room for swap starts no kill. The room is then unknown, the log says
  so, and `status.json` gives `headroom_bytes` as `null`.
- The service log (stdout) names a job by its leader. The command line of a job is only in
  `events.log`.
- Nothing is typed into a terminal: the tmux code and the keys `agents.tmux` and
  `agents.message` are gone. `OOMGUARD_TMUX_PANE` and `OOMGUARD_MESSAGE` are no longer set for
  the `on_agent_job` hook.
- `events.jsonl` and `status.json` in the state directory, for programs.
- The state directory and its files are readable by the owner only. The samples have no
  `top_command` column: an old `samples.tsv` is set aside as `samples.tsv.1`.
- `oomguard run --config <path>` stops when the file does not exist.
- The notification text is an argument of a fixed AppleScript.
- The build runs with the SwiftPM sandbox on. A version tag builds a release on GitHub.

## 0.2.1 (2026-10-25)

- Occupancy and time-to-full triggers count only while memory is tight (free memory at or below
  `trigger.tight_free_ram`, default 40%, or pressure above normal). Found with a real memory fill:
  the kernel keeps empty compressor segments around, so occupancy stays high after a crunch while
  RAM is free again, which would have led to kills of innocent jobs.
- `scripts/fill-test.sh`: a real memory fill against a test guard, on the kernel's own readings.
- The private `posix_spawnattr_setjetsam_ext` is looked up at run time: on a macOS without it the
  guard still runs (and logs that it could not change its band) instead of failing to launch.
- The guard logs the jetsam band it ended up in. `oomguard status` shows whether a guard is
  running and, as root, its band.
- `--simulate free-ram=N`; `--simulate occupancy=N` also simulates low free memory.
- CI on macOS 14, macOS 15 and Intel, including the end-to-end test.
- Homebrew formula no longer requires full Xcode.

## 0.2.0 (2026-10-12)

First release: compressor occupancy, swap headroom, time to full and pressure triggers with
leaky-bucket strikes; process-group kills; agent warnings through tmux; hooks; recorder;
`oomguard exec --max-gb`.
