#!/usr/bin/env bash
# End-to-end test of the agent limits with real processes and signals, under 2GB in all.
#
# A fake agent (a shell whose argv[0] is "claude") and detached processes start small jobs. Only
# jobs named oomguard-e2e-pool can be killed, so other agents on this Mac are safe.
#
#   1. a job over job_max_gb is killed with workers in other groups, and its output says why
#   2. an orphan that only its environment ties to an agent is killed, for Claude Code and Codex
#   3. two jobs under job_max_gb but over total_max_gb together: one is killed
#   4. a bigger process that no agent started is never touched
set -euo pipefail

OOMGUARD=${OOMGUARD:-$(cd "$(dirname "$0")/.." && pwd)/.build/debug/oomguard}
WORK=$(mktemp -d)
POOL=$WORK/oomguard-e2e-pool
export XDG_STATE_HOME=$WORK/state
GUARD=
cleanup() { [ -z "$GUARD" ] || kill "$GUARD" 2>/dev/null || true; pkill -KILL -f "^$POOL" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $1"; cat "$WORK"/*.log 2>/dev/null || true; exit 1; }
running() { pgrep -f "^$POOL $1 " >/dev/null; }
gone() { for _ in $(seq 80); do running "$1" || return 0; sleep 0.1; done; return 1; }

# usage: pool TAG PROCESSES MB [split]; split puts every worker in its own process group
cat > "$WORK/pool.c" <<'EOF2'
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int processes = atoi(argv[2]);
    size_t bytes = (size_t)atoi(argv[3]) << 20;
    for (int i = 1; i < processes; i++) if (fork() == 0) { if (argc > 4) setpgid(0, 0); break; }
    memset(malloc(bytes), 1, bytes);
    sleep(60);
}
EOF2
clang -O0 -o "$POOL" "$WORK/pool.c"
cat > "$WORK/config.toml" <<EOF2
interval_seconds = 0.5
[victim]
never = ["^(?!.*oomguard-e2e-pool)"]
[agents]
only = true
job_max_gb = 0.35
total_max_gb = 0.5
[notify]
enabled = false
EOF2
# Leaves its own process group and its parent, with exactly the environment given.
detach() { env -i "$@" 2>>"$WORK/detached.log" & wait $!; }
DETACH='fork and exit; setpgrp; exec @ARGV'

detach /usr/bin/perl -e "$DETACH" "$POOL" bystander 1 700
"$OOMGUARD" run -c "$WORK/config.toml" > "$WORK/guard.log" & GUARD=$!

bash -c 'exec -a claude bash -c "set -m; \"$1\" workers 3 150 split 2>>\"$2\" & wait; sleep 1"' _ "$POOL" "$WORK/workers.log" &
sleep 1
gone workers || fail "a job over its limit survived, or part of it did"
grep -q "\[oomguard\] killed this command: agent job over 0.35GB" "$WORK/workers.log" || fail "the job's output does not say why it was killed"

for marker in CLAUDECODE=1 CODEX_THREAD_ID=x; do
    detach "$marker" /usr/bin/perl -e "$DETACH" "$POOL" orphan 1 450
    sleep 0.5
    gone orphan || fail "an orphan with $marker survived"
done

detach CLAUDECODE=1 /usr/bin/perl -e "$DETACH" "$POOL" first 1 280
detach CLAUDECODE=1 /usr/bin/perl -e "$DETACH" "$POOL" second 1 300
gone second || fail "jobs over the total survived"
running first || fail "the smaller job was killed too"
grep -q "KILL .*agent jobs use .* together, over 0.5GB" "$WORK/guard.log" || fail "the total limit is not in the log"

running bystander || fail "a process no agent started was killed"
[ "$(grep -c KILL "$WORK/guard.log")" = 4 ] || fail "expected 4 kills"
echo "PASS: job limit with workers in three groups, reason in the job's output, Claude Code and Codex"
echo "      orphans, total limit, and a bigger process that no agent started was left alone"
