#!/usr/bin/env bash
# The checks that must pass before a change counts as done. Claude Code runs
# this automatically at the end of any turn in which it edited this repo
# (Stop hook: ~/Developer/ai/claude/hooks/check-gate.sh) and is sent back to
# fix a failure. Run it by hand the same way. Keep it fast — it runs often.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# the spec suite, ~25s (marimo-gated specs self-skip without marimo)
make test
