#!/usr/bin/env bash
# Run `zavet check` on the records themselves and exit with its verdict: 0 is
# consistent (warnings may still show), anything else fails.
#
#   tree.sh <path to the vendored zavet> <file for its output>
#
# What the CLI says goes to the log, to the file (the failure comment quotes it)
# and to GITHUB_STEP_SUMMARY when that is set; a failure is annotated too.
#
# The range is empty on purpose: it leaves the record rules and drops the trailer
# rules, which the guards step owns (AGENTS.md has why, and the limit).
# Tests: test.sh, with a fake CLI.
set -uo pipefail

[ $# -eq 2 ] || { echo "usage: tree.sh <zavet> <output-file>" >&2; exit 2; }

out=$("$1" check HEAD..HEAD 2>&1); rc=$?
if [ -z "$out" ]; then
  [ "$rc" -ne 0 ] || exit 0
  out="zavet check exited $rc and printed nothing"
fi
printf '%s\n' "$out" | tee "$2"
{ echo "### Record check"; echo '```'; printf '%s\n' "$out"; echo '```'; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

# A rule that fails prints `violation-<rule>` rows. Without one the CLI broke off,
# and its last line says why.
if [ "$rc" -ne 0 ]; then
  rows=$(grep '^violation' <<< "$out") || rows="$(tail -n 1 <<< "$out") (exit $rc)"
  while read -r row; do echo "::error title=Record check failed::$row"; done <<< "$rows"
fi
exit "$rc"
