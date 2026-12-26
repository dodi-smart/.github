#!/usr/bin/env bash
# Paths as a rule matches them. Git puts a name that holds a double quote, a
# backslash or a control character in quotes, whatever core.quotePath says, and
# a rule anchored on the start or the end of a name then misses it.
#
#   git diff --name-only … | raw-paths.sh   each tab-separated field without
#                                           git's quotes, `\"` and `\\` undone
#   . raw-paths.sh                          sourced: RAW_PATH_AWK, the same as
#                                           an awk function raw(p)
#
# A line break or a tab stays escaped, so one path is one line and one field.
# shellcheck disable=SC2016  # awk, not shell
RAW_PATH_AWK='function raw(p) {
  if (p !~ /^".*"$/) return p
  p = substr(p, 2, length(p) - 2); gsub(/\\"/, "\"", p); gsub(/\\\\/, "\\", p)
  return p
}'

# Sourced: that is all.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

set -euo pipefail
LC_ALL=C awk "$RAW_PATH_AWK"' BEGIN { FS = OFS = "\t" } { for (i = 1; i <= NF; i++) $i = raw($i); print }'
