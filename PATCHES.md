# Patches

This repository is a fork of [trentshaines/oomguard](https://github.com/trentshaines/oomguard).
Its branch `sb/main` is upstream at commit `ff950a1f03e20f8da7a5190fb6ce1d30085c7331` (upstream
0.2.1) plus the commits below, one commit for each patch, in this order. To take a new upstream
commit, rebase the series onto it in a clone. Do not merge, and do not use "Sync fork" on
`sb/main`.

The branch `main` is a copy of `main` of upstream and holds no patch. It only moves forward.
A branch for a pull request to upstream starts from it.

Each section names the commit by its subject, says why the fork needs it, and gives the
status upstream. `git log ff950a1f03e20f8da7a5190fb6ce1d30085c7331..sb/main` shows the commits.

## Keep the state files private to the owner

The state directory holds the command lines of the user's jobs, and upstream created it with
the umask of the process that started the guard. The fork creates the directory with mode
0700 and each file with mode 0600, and `oomguard run` sets the umask 077. The line of a
sample holds the size and the process group of the biggest job, and no command.

Upstream: merged in upstream pull request 2, as commit `73b943d`.

## Pass the notification text to osascript as an argument

Upstream built an AppleScript from the text of the notification, which holds the command of a
job. A command with a quote could change the script. The fork runs a fixed script and gives
the text as an argument.

Upstream: merged in upstream pull request 2, as commit `a9c9e3b`.

## Stop when the config file named with --config is missing

With `--config <path>` and no file at the path, upstream ran with the defaults. A service
with a renamed config then killed by rules that nobody chose. The fork stops with an error.
With no `--config`, a missing default file still means the defaults.

Upstream: merged in upstream pull request 2, as commit `db69d66`.

## Build with the SwiftPM sandbox on

The Makefile of upstream built with `--disable-sandbox`. The package has no dependency and no
plugin, so the fork builds with the sandbox on.

Upstream: not offered yet. It applies to upstream as it is.

## Kill only a job that a coding agent started

Upstream kills the biggest job of the user, whatever started it, and finds an agent by its
process name. The fork is for a Mac where agents run beside the work of a person: it can kill
only a job that has an agent above it, and it finds an agent by the path of its program
(`agents.paths`, which replaces `agents.names`). An agent never gets a signal. A process
group that holds an agent is split into jobs that the guard signals process by process.

Upstream: not offered. It changes what the tool is for.

## Type nothing into a terminal

Upstream typed a message with the command line of a job into the tmux pane of an agent, and
pressed Enter. So text from any process of the user reached the prompt of an agent. The fork
has no tmux code and no `agents.tmux` or `agents.message` key. The `on_agent_job` hook stays.

Upstream: not offered. It removes a feature of upstream.

## Spare a process whose program is unknown

For some processes the kernel gives no program path. The fork treats such a process as a
possible agent: it gets no signal, it is in no job, and a group that holds one is never
signaled as a whole. The default patterns of `agents.paths` hold the whole path from the
root.

Upstream: not offered. It builds on the two patches before it.

## Write events and the state as data for readers

The fork writes `events.jsonl` (one JSON object for each kill, each kill that a dry run held back, and each warning, with
a reason code and numbers) and `status.json` (the level, the room for swap and the biggest job
under an agent). The line of a kill is on disk before SIGTERM or SIGKILL goes out. A plugin of
an agent reads these files and tells the agent, so the guard itself sends nothing to an agent.

Upstream: not offered yet. It applies to upstream without the agent fields.

## Build a release from a version tag

A version tag builds the arm64 program on GitHub and attaches it to a release, with a
checksum file and a build attestation. Each action is pinned by commit. The first version of
the fork is 0.3.0-sb.

Upstream: not offered. Upstream releases through its Homebrew tap.

## Start the pool of the fill test under a test agent

`scripts/fill-test.sh` started its pool itself, and the fork kills only a job of an agent. A
test agent now starts the pool. The script was not run for this change.

Upstream: not offered. It follows from the patch that kills only jobs of agents.

## Describe the fork

This file, the note at the top of the README, the parts of the README that the patches
changed, and the entry for the first release of the fork in the changelog.

Upstream: not offered. It is about the fork.

## Give each process to the agent above it

The guard took a process group for one job and asked only its leader which agent started it.
When the leader had ended, the biggest process answered for the group. A job of an agent that
joined a group of the user's own programs then made the whole group a target. The fork asks
each process. A group gets one signal only when all of its processes are below the same agent.
In every other group, the guard signals the processes below an agent one by one, and a process
with no agent above it gets no signal.

Upstream: fork only. It builds on the agent rules of the fork.

## Start no kill when the room for swap is unknown

The guard adds the free space of the VM volume to the unused swap space. When it could not
read the volume, it counted the volume as full. Before the first swap file exists, the result
was no room at all, and the guard then killed one job each second. The fork keeps a failed
reading apart. The room is then unknown: the swap headroom triggers and the warning stay off,
one line in the log says so, and `status.json` gives `headroom_bytes` as `null`.

Upstream: offered as upstream pull request 8, without the part for `status.json`.

## Keep an orphan in the job of its living leader

A worker whose parent ended has launchd as its parent, so no agent is above it. After the
commit before this one, such a worker got no signal, and a pool that lost its parent was able
to fill the memory. The fork gives an orphan to the agent of the leader of its group while that
leader lives, because only a process or its parent puts the process into a group. An orphan in
a group with no leader gets no signal: nothing says who started it.

Upstream: fork only. It builds on the agent rules of the fork.

## Check who owns a group again before the kill

The guard decided at the scan that a group is one job, and sent the signal to the group
later. A process of another owner that joined the group between the two got the signal too.
The fork asks again, just before the first signal, who owns each process of the group. If one
of them belongs to no job of the agent, the guard sends no signal, and the next sample takes
the job without that process.

Upstream: fork only. It builds on the agent rules of the fork.

## Keep command lines out of the service log

The guard wrote each event to stdout with the command line of the job, and a command line can
hold a token. launchd makes the file behind stdout, so the guard does not set its mode. The
fork writes the name of the leader of the job to stdout. `events.log` in the private state
directory keeps the command line.

Upstream: not offered yet. It applies to upstream as it is.

## Say how to pin and check a release

The README named an install with no version, so a new release of the fork was installed at
the next upgrade. The fork names the install with a pinned version, and the command that
checks a download against the build attestation. The changelog lists the changes of the five
commits before this one.

Upstream: fork only.

## Give no orphan to an agent that leads its group

The commit "Keep an orphan in the job of its living leader" also gave an orphan to an agent
that leads the group of the orphan. A shell makes that group, and a wrapper can start a helper
in it before the wrapper becomes the agent. That helper was never below the agent, and the
guard was able to kill it. In the fork, an orphan in a group that an agent leads belongs to no
agent. The leader of a group must also be in that group.

Upstream: fork only. It builds on the agent rules of the fork.

## Name the versions of the fork with the suffix -sb

A version of the fork has `-sb` at its end, such as `0.3.0-sb`, and its tag is `v0.3.0-sb`. So
no version of the fork reads as a version of upstream. The release workflow runs only on such
a tag, and `oomguard version` prints the version with the suffix.

Upstream: not offered. It is about the fork.

## Keep the agent of the end-to-end test alive after the kill

The agent of `scripts/e2e.sh` waits on a pipe. When its job ends, the shell gets a signal, and
the signal interrupts the open of the pipe. The agent then ended, and the test said that the
agent died with the job. The agent now opens the pipe again. No code of the program changes.

Upstream: not offered. The agent of the test is the fork's.

## Run CI only on runner images that GitHub offers

GitHub no longer offers the `macos-14` image, so the job of that image did not start and each
CI run failed. The matrix keeps `macos-15` and `macos-15-intel`.

Upstream: not offered. Upstream made the same change by itself.

## Accept each order of the warn and agent hooks in the end-to-end test

The watcher starts the warn hook and the agent hook and waits for neither. So the order of
their lines in the log of `scripts/e2e.sh` is not fixed, and the test failed when the agent hook
wrote first. The test now compares the sorted lines, and checks apart that `pre_kill` comes
before `post_kill`. No code of the program changes.

Upstream: not offered. The agent hook is the fork's.

## Record what upstream took and what is offered

The sections above give, for each patch, the pull request of upstream that took it or that
offers it. This commit changes those lines only. At the next rebase onto upstream, a patch
that upstream merged leaves the series.

Upstream: not offered. It is about the fork.

## Keep the patches on the branch sb/main

The series was on `main` of the fork, so each rebase onto upstream rewrote `main`. The series
is now on `sb/main`, which is the default branch, and `main` is a copy of `main` of upstream.
CI runs on a push to `sb/main`.

Upstream: not offered. It is about the fork.
