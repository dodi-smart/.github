#!/usr/bin/env bash
# Decide whether deps-verify has anything new to judge, before it starts a job.
#
# Renovate re-pushes a branch for reasons that change nothing the agent reads: a
# rebase of the same update, lock file maintenance. Each push used to run the
# agent again, at about 8 minutes of large-pool time. The judge is:
#   skip      the run ends here and the label and comment already on the PR stand.
#             Only when ALL hold: the build is green, the PR carries
#             `deps:verified` (or `deps:fixed` with its fix commits still on the
#             branch), and the diff hashes to what the last comment recorded.
#   lockfile  green lock file maintenance with nothing but lockfiles changed: no
#             changelog to read, so the build result is the whole verdict.
#   agent     everything else, and always for a build that is not green.
#
# The hash covers every changed file except lockfiles, so an unknown stack is
# covered without a list of its manifests. It keeps only the +/- lines of each
# patch, so a rebase onto a moved base gives the same hash. A file the API sends
# no patch for (binary, too large) hashes its blob id instead. An EMPTY hash
# never matches: a transitive bump with the same manifests is not unchanged.
#
# Reads the diff from the compare API, so it needs no checkout. `run` reads its
# inputs from the environment and writes judge/intent/update/reason to
# $GITHUB_OUTPUT; `hash`, `rounds`, `previous` and `decide` are the parts test.sh runs.
# `covers` is merge-gate's question: does the verdict on the PR hold for this head?
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Lockfiles only. A version catalog or manifest is a change, so this is not the
# list deps-verify's push step refuses to edit, which does include the catalog.
# The one lockfile list, shared with setup-stack's `lockfiles` output.
LOCK_RE="$(cat "$HERE/../setup-stack/lockfiles.re")"

sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

# Hash of a compare payload on stdin (one JSON object per page), or nothing when
# no file besides a lockfile changed or the API cut the file list off at 300.
hash_diff() {
  local text
  text=$(jq -rs --arg re "$LOCK_RE" '
    [.[].files[]?] as $all
    | if ($all | length) >= 300 then empty else
        [$all[] | select(.filename | test($re) | not)] | sort_by(.filename)
        | if length == 0 then empty else
            map(.filename,
                (if .patch == null then "blob " + (.sha // "")
                 else .patch | split("\n") | map(select(test("^[+-]"))) | .[] end))
            | join("\n")
          end
      end')
  [ -n "$text" ] || return 0
  printf '%s\n' "$text" | sha
}

# Fix commits this job pushed, from a compare payload on stdin.
count_rounds() {
  jq -s '[.[].commits[]? | select(.commit.message | test("(^|\n)Deps-Verify-Round: "))] | length'
}

# The intent hash the last deps-verify comment recorded, from that comment's body.
previous_hash() {
  sed -n 's/^<!-- deps-intent: \([0-9a-f]\{64\}\) -->$/\1/p' | sed -n '$p'
}

# The commit that comment judged. Both are its last lines, so the last match wins.
previous_head() {
  sed -n 's/^<!-- deps-head: \([0-9a-f]\{40\}\) -->$/\1/p' | sed -n '$p'
}

# The verdict that comment gives. The job writes it first, so the first match wins.
previous_verdict() {
  sed -n 's/^\*\*deps:\([a-z-]*\)\*\* .*/\1/p' | sed -n 1p
}

# Whether that comment says `verified` for HEAD_SHA: `head` when it judged that commit
# or the same diff (the rule `decide` skips on), else `no`. Fails when a read does.
# Its own verdict counts, not the label's: the label changes after the comment.
covers() {
  local body hash now
  body=$(gh api "/repos/$REPO/issues/$NUMBER/comments?per_page=100" --paginate \
           | AUTHOR='github-actions[bot]' "$HERE/../sticky-comment/sticky.sh" --body deps-verify) || return 1
  if [ "$(previous_verdict <<<"$body")" != verified ]; then echo no; return; fi
  if [ "$(previous_head <<<"$body")" = "$HEAD_SHA" ]; then echo head; return; fi
  hash=$(previous_hash <<<"$body")
  if [ -z "$hash" ]; then echo no; return; fi
  now=$(gh api "/repos/$REPO/compare/$BASE_REF...$HEAD_SHA?per_page=100" --paginate | hash_diff) || return 1
  if [ "$now" = "$hash" ]; then echo head; else echo no; fi
}

# The update kind: major | minor | patch | lockfile | unknown, from the shared
# preset's labels (deps:major, deps:minor, deps:patch, deps:lockfile), the lock
# file maintenance title, or a Dependabot "from A to B" title. A grouped PR
# carries every member's label, so one major makes it major. deps-verify and
# actions/merge-gate both read this one answer.
kind() {
  local labels from to a1 b1 a2 b2
  labels=$(jq -r '.[]' <<<"${LABELS:-[]}" 2>/dev/null || true)
  has() { grep -qxF "$1" <<<"$labels"; }
  if has deps:major; then echo major
  elif has deps:lockfile || printf '%s' "${TITLE:-}" | grep -qi 'lock file maintenance'; then echo lockfile
  elif has deps:minor; then echo minor
  elif has deps:patch; then echo patch
  else
    read -r from to < <(printf '%s' "${TITLE:-}" \
      | sed -nE 's/.* from v?([0-9]+(\.[0-9]+){0,2})[^ ]* to v?([0-9]+(\.[0-9]+){0,2}).*/\1 \3/p' | sed -n 1p) || true
    if [ -z "${from:-}" ] || [ -z "${to:-}" ]; then echo unknown; return; fi
    IFS=. read -r a1 b1 _ <<<"$from"; IFS=. read -r a2 b2 _ <<<"$to"
    if [ "$a1" != "$a2" ]; then echo major
    elif [ "${b1:-0}" != "${b2:-0}" ]; then echo minor
    else echo patch; fi
  fi
}

# Sets judge and reason from VERDICT, UPDATE, LABELS (a JSON array), ROUNDS,
# INTENT and PREVIOUS.
decide() {
  has() { printf '%s' "$LABELS" | jq -e --arg l "$1" 'index($l) != null' >/dev/null; }
  if [ "$VERDICT" != green ]; then
    judge=agent;    reason="the build is ${VERDICT:-not known yet}, so the agent reads it"
  elif [ "$UPDATE" = lockfile ] && [ -z "$INTENT" ]; then
    judge=lockfile; reason="lock file maintenance with a green build: nothing to read"
  elif [ -z "$INTENT" ]; then
    judge=agent;    reason="no diff to compare, so this update is judged again"
  elif [ "$INTENT" != "$PREVIOUS" ]; then
    judge=agent;    reason="the diff is new since the last verdict"
  elif has deps:verified; then
    judge=skip;     reason="same diff as the verdict already on the PR (deps:verified)"
  elif has deps:fixed && [ "${ROUNDS:-0}" -gt 0 ]; then
    judge=skip;     reason="same diff, and the fix commits are still on the branch (deps:fixed)"
  else
    judge=agent;    reason="the PR carries no verified or fixed label to keep"
  fi
}

case "${1:-run}" in
  kind)     kind; exit 0 ;;
  hash)     hash_diff; exit 0 ;;
  rounds)   count_rounds; exit 0 ;;
  previous) previous_hash; exit 0 ;;
  covers)   : "${REPO:?}" "${NUMBER:?}" "${BASE_REF:?}" "${HEAD_SHA:?}"; covers || exit 1; exit 0 ;;
  decide) : "${UPDATE:?}" "${LABELS:?}"; VERDICT="${VERDICT:-}" ROUNDS="${ROUNDS:-0}"
          INTENT="${INTENT:-}" PREVIOUS="${PREVIOUS:-}"
          decide; printf 'judge=%s\nreason=%s\n' "$judge" "$reason"; exit 0 ;;
esac

: "${REPO:?}" "${BASE_REF:?}" "${HEAD_SHA:?}" "${NUMBER:?}"
VERDICT="${VERDICT:-}"
# The PR's labels as they are now. The event payload is a snapshot from the
# push, and a re-run replays it, so a verdict label set since then would be
# invisible and nothing could ever skip. The payload is the fallback, loudly,
# since a stale one only ever sends the run to the agent.
if ! live="$(gh api "/repos/$REPO/issues/$NUMBER/labels?per_page=100" --jq '[.[].name]')"; then
  echo "::warning title=Labels read from the event::The PR's labels could not be read live, so an unchanged update may be judged again."
  live="${LABELS:-[]}"
fi
LABELS="$live"

UPDATE=$(kind)

compare="$(gh api "/repos/$REPO/compare/$BASE_REF...$HEAD_SHA?per_page=100" --paginate)"
INTENT="$(printf '%s' "$compare" | hash_diff)"
ROUNDS="$(printf '%s' "$compare" | count_rounds)"
PREVIOUS=""
# The comment is only worth reading when a match could skip the run.
if [ "$VERDICT" = green ] && [ -n "$INTENT" ]; then
  if [ -n "${COMMENT_FILE:-}" ]; then
    # The comment the caller read once for the whole run (sticky-comment read);
    # a file that is not there is no comment.
    PREVIOUS="$(cat "$COMMENT_FILE" 2>/dev/null | previous_hash || true)"
  else
    # A caller that reads no comment itself (a deps-verify pinned to an older
    # release, whose actions float on v1): read it here, as before.
    PREVIOUS="$(gh api "/repos/$REPO/issues/$NUMBER/comments?per_page=100" --paginate \
                  | "$HERE/../sticky-comment/sticky.sh" --body deps-verify | previous_hash)"
  fi
fi
decide

{
  echo "judge=$judge"
  echo "intent=$INTENT"
  echo "update=$UPDATE"
  echo "reason=$reason"
} >> "$GITHUB_OUTPUT"
echo "diff hash: ${INTENT:-none} (previous: ${PREVIOUS:-none})"
echo "judge: $judge, $reason"
if [ "$judge" = skip ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf 'Verification skipped: %s.\n' "$reason" >> "$GITHUB_STEP_SUMMARY"
fi
