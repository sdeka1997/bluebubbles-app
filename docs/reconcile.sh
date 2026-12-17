#!/bin/bash
set -euo pipefail
printf '%s\n' \
  'RETIRED: this daily.53/Ventura reconciliation workflow must not be run.' \
  'Its referenced worktrees no longer exist and its topology is historical.' \
  'Read ~/GitHub/BubbleBeam/ops/AGENTS.md and docs/PROJECT-STATE.md in that repository for current pins and instructions.' >&2
exit 2
