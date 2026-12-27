#!/usr/bin/env bash
# A pull request's review level, L0 to L3, decided by rules and never by a model.
# The level sets how much evidence a change owes (the checklist's items, and
# later the quiz and the review depth), so it has to be the same answer every
# time for the same facts, and cheap enough to run on every push.
#
#   level.sh run        facts from the event or the API, then decide
#   level.sh decide     decide from facts already in the environment (test.sh)
#   level.sh declared   < BODY -> the level a description declares, or nothing
#   level.sh uncomment  < TEXT -> TEXT without HTML comments (the checklist reads
#                                 the description through it too)
#   level.sh sensitive-default -> SENSITIVE_DEFAULT (for the tests that compare it)
#
# The rules, first match wins:
#   L0  docs only (the whole list read, every file a doc), a dependency bot's
#       PR, or an automation PR on a lane branch (back-merge, standards or mirror
#       sync). Those merge through their own lane rules, with their own review.
#   L3  Risk High or Critical, Effort High, a sensitive path, a `sec:` label, a
#       migration path, or more than LARGE changed lines.
#   L0  the issue's type is Chore, and the file list was read in full.
#   L1  Risk Low, Effort Low, under SMALL changed lines, the whole file list read.
#   L2  everything else, any unset field included.
# Then the description may raise it: the level is the higher of the computed
# one and a declared `L0`-`L3`. Lowering it means fixing the issue's Risk field.
#
# `elevated` is the flag pr-review deepens its review on; its gate reads it
# from here. It is true at L3, and also when a sensitive path or a `sec:` label
# is all there is on a lane PR, because those two alone have always elevated. A lane PR stays L0 so its own
# merge lane is not held, and a review of it still runs at the deeper level.
# The sensitive-path default and its matching (whitespace removed, case
# ignored) are pr-review's; SENSITIVE_DEFAULT is the one copy outside it, and
# Self test and test.sh compare the two.
#
# Reads its inputs from the environment (see decide() and run()) and writes
# level/computed/declared/reasons/elevated and the facts it used to
# $GITHUB_OUTPUT. action.yml is a thin wrapper.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# pr-review's `sensitive-paths` default with its whitespace removed. An empty
# SENSITIVE means this list; to match nothing, pass a pattern that never does.
SENSITIVE_DEFAULT='(auth|login|signup|session|token|jwt|oauth|saml|password|credential|secret|vault|keystore|payment|billing|invoice|checkout|subscription|payout|permission|role|policy|acl|rbac|tenant|crypt|cipher|sign|hash|migration|schema|middleware|proxy|cors|csp|webhook|Dockerfile|entrypoint|deploy)'

out() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; printf '%s=%s\n' "$1" "$2"; }

# uncomment < TEXT: TEXT without its HTML comments, which may span lines.
uncomment() {
  awk '
    {
      line = $0; kept = ""
      while (1) {
        if (incomment) {
          i = index(line, "-->"); if (!i) { line = ""; break }
          line = substr(line, i + 3); incomment = 0
        }
        i = index(line, "<!--"); if (!i) { kept = kept line; break }
        kept = kept substr(line, 1, i - 1); line = substr(line, i + 4); incomment = 1
      }
      print kept
    }'
}

# declared < BODY: the first `L0`-`L3` under a `Level` heading, or on a line
# that starts `Level:`. HTML comments are dropped first, so the template's own
# hint text, which names every level, declares nothing.
declared() {
  uncomment | awk '
    function pick(s) {
      if (match(s, /(^|[^A-Za-z0-9])L[0-3]([^A-Za-z0-9]|$)/)) {
        s = substr(s, RSTART, RLENGTH); sub(/^[^L]*/, "", s); print substr(s, 1, 2); found = 1; exit
      }
    }
    /^#/ { insec = (tolower($0) ~ /^#+[ \t]*level[ \t]*$/); next }
    insec { pick($0) }
    tolower($0) ~ /^[ \t]*level[ \t]*:/ { pick($0) }
  '
}

rank() { printf '%s' "${1#L}"; }

# decide: the level from facts in the environment.
#   FILES       changed paths, newline-separated (or FILES_PATH, a file of them)
#   COMPLETE    "true" when FILES is the whole list (changed-files' `complete`)
#   LINES       additions + deletions; empty when unknown
#   RISK EFFORT TYPE   the linked issue's fields; empty when unset or no issue
#   LABELS      JSON array of the PR's label names
#   AUTHOR_KIND agent-gate's kind of the PR author
#   HEAD_REF    the head branch
#   BODY        the PR description, for a declared level
#   SENSITIVE   ERE of sensitive paths, empty for SENSITIVE_DEFAULT; MIGRATIONS ERE; DOCS globs
#   SMALL LARGE line thresholds; LANES ERE of lane head branches
decide() {
  local files complete lines pattern sens sec migr docs_only=false lane='' computed
  local l3=() why2=() reasons=() decl level elevated=false
  [ -z "${FILES_PATH:-}" ] || FILES=$(<"$FILES_PATH")
  files="${FILES:-}"; complete="${COMPLETE:-false}"; lines="${LINES:-}"
  case "$lines" in ''|*[!0-9]*) lines='' ;; esac

  # pr-review's exact match: the multi-line ERE collapsed, case ignored.
  pattern=$(printf '%s' "${SENSITIVE:-$SENSITIVE_DEFAULT}" | tr -d '[:space:]')
  sens=''; migr=''
  if [ -n "$files" ] && [ -n "$pattern" ]; then
    sens=$(printf '%s\n' "$files" | grep -iE -m1 "$pattern" || true)
  fi
  if [ -n "$files" ] && [ -n "${MIGRATIONS:-}" ]; then
    migr=$(printf '%s\n' "$files" | grep -iE -m1 "$MIGRATIONS" || true)
  fi
  sec=$(jq -r 'if any(.[]?; type == "string" and startswith("sec:")) then "true" else "" end' <<<"${LABELS:-[]}" 2>/dev/null || true)

  if [ "$complete" = true ] && [ -n "$files" ] && [ -n "${DOCS:-}" ] \
     && [ "$(printf '%s\n' "$files" | "$HERE/../changed-files/changed-files.sh" --all "$DOCS")" = true ]; then
    docs_only=true
  fi

  case "${AUTHOR_KIND:-human}" in
    dependency) lane="dependency update" ;;
    automation) if [ -n "${HEAD_REF:-}" ] && [ -n "${LANES:-}" ] && printf '%s' "$HEAD_REF" | grep -qE "$LANES"; then
                  lane="automation lane $HEAD_REF"
                fi ;;
  esac

  case "${RISK:-}" in High|Critical) l3+=("Risk $RISK") ;; esac
  [ "${EFFORT:-}" != High ] || l3+=("Effort High")
  [ -z "$sens" ] || l3+=("sensitive path $sens")
  [ -z "$sec" ] || l3+=("sec: label")
  [ -z "$migr" ] || l3+=("migration $migr")
  if [ -n "$lines" ] && [ "$lines" -gt "${LARGE:-800}" ]; then l3+=("$lines changed lines, over ${LARGE:-800}"); fi

  if [ "$docs_only" = true ]; then
    computed=L0; reasons=("docs only")
  elif [ -n "$lane" ]; then
    computed=L0; reasons=("$lane")
    # pr-review's own rule still deepens the review of a lane PR.
    if [ -n "$sens" ] || [ -n "$sec" ]; then
      elevated=true; reasons+=("review elevated: ${sens:+sensitive path $sens}${sens:+${sec:+, }}${sec:+sec: label}")
    fi
  elif [ ${#l3[@]} -gt 0 ]; then
    computed=L3; reasons=("${l3[@]}")
  # A list not read in full may hide the sensitive path that makes this an L3.
  elif [ "${TYPE:-}" = Chore ] && [ "$complete" = true ]; then
    computed=L0; reasons=("Chore type")
  else
    [ "${RISK:-}" = Low ] || why2+=("Risk ${RISK:-unset}")
    [ "${EFFORT:-}" = Low ] || why2+=("Effort ${EFFORT:-unset}")
    if [ -z "$lines" ]; then why2+=("changed lines unknown")
    elif [ "$lines" -ge "${SMALL:-150}" ]; then why2+=("$lines changed lines, ${SMALL:-150} or more")
    fi
    [ "$complete" = true ] || why2+=("file list not read in full")
    if [ ${#why2[@]} -eq 0 ]; then
      computed=L1; reasons=("Risk Low, Effort Low, $lines changed lines")
    else
      computed=L2; reasons=("${why2[@]}")
    fi
  fi

  level=$computed
  decl=$(printf '%s\n' "${BODY:-}" | declared)
  if [ -n "$decl" ]; then
    if [ "$(rank "$decl")" -gt "$(rank "$computed")" ]; then
      level=$decl; reasons+=("raised to $decl in the description")
    elif [ "$(rank "$decl")" -lt "$(rank "$computed")" ]; then
      reasons+=("the description declares $decl, below the computed $computed, which stands")
    fi
  fi
  [ "$level" != L3 ] || elevated=true

  out level "$level"
  out computed "$computed"
  out declared "$decl"
  out elevated "$elevated"
  out reasons "$(printf '%s; ' "${reasons[@]}" | sed 's/; $//' | tr -d '\r\n')"
  out lines "$lines"
  out risk "${RISK:-}"; out effort "${EFFORT:-}"; out type "${TYPE:-}"
}

# run: read the facts decide() needs, once each.
#   REPO NUMBER (the PR); GITHUB_EVENT_PATH, read before the API: a pull_request
#   event carries the PR, an issue_comment event does not.
#   Optional overrides: BODY_IN LABELS_IN LINES_IN ISSUE_IN RISK_IN EFFORT_IN TYPE_IN.
#   FILES_PATH and COMPLETE from changed-files.
run() {
  : "${REPO:?}" "${NUMBER:?}"
  local pr pr_path issue fields
  pr=$(jq -c --argjson n "$NUMBER" 'select(.pull_request.number == $n) | .pull_request' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)
  [ -n "$pr" ] || pr=$(gh api "/repos/$REPO/pulls/$NUMBER")
  pr_path=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pr-level.XXXXXX")
  printf '%s' "$pr" > "$pr_path"
  out pr-path "$pr_path"

  local body labels lines head_ref login
  eval "$(jq -r '@sh "body=\(.body // "") labels=\([.labels[]?.name] | tojson) head_ref=\(.head.ref // "") login=\(.user.login // "")",
                 @sh "lines=\(if .additions != null then (.additions + .deletions | tostring) else "" end)"' <<<"$pr")"
  BODY="${BODY_IN:-$body}"; LABELS="${LABELS_IN:-$labels}"; LINES="${LINES_IN:-$lines}"; HEAD_REF="$head_ref"
  AUTHOR_KIND=$("$HERE/../agent-gate/gate.sh" kind "$login")
  issue="${ISSUE_IN:-$(printf '%s\n' "$BODY" | "$HERE/../factory/factory.sh" closes)}"
  out issue "$issue"

  RISK="${RISK_IN:-}"; EFFORT="${EFFORT_IN:-}"; TYPE="${TYPE_IN:-}"
  if [ -n "$issue" ] && [ -z "$RISK$EFFORT$TYPE" ]; then
    # factory's reader, so the fields are read the way the factory reads them.
    fields=$(REPO="$REPO" ISSUE="$issue" GITHUB_OUTPUT=/dev/null "$HERE/../factory/factory.sh" fields)
    RISK=$(sed -n 's/^risk=//p' <<<"$fields"); EFFORT=$(sed -n 's/^effort=//p' <<<"$fields")
    TYPE=$(sed -n 's/^type=//p' <<<"$fields")
  fi
  export BODY LABELS LINES HEAD_REF AUTHOR_KIND RISK EFFORT TYPE
  decide
}

case "${1:-}" in
  run)      run ;;
  decide)   decide ;;
  declared) declared ;;
  uncomment) uncomment ;;
  sensitive-default) printf '%s\n' "$SENSITIVE_DEFAULT" ;;
  *) echo "usage: level.sh run|decide|declared|uncomment|sensitive-default" >&2; exit 2 ;;
esac
