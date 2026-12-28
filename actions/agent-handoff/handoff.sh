#!/usr/bin/env bash
# Hand an agent's commits and files from its own job to one that runs no agent.
#
#   pack    in the agent's job: copy the FILES of DIR and bundle BASE_SHA..HEAD
#           into RUNNER_TEMP/handoff-NAME, which the action uploads.
#   intake  in the job that publishes: take that directory in as untrusted.
#           Files land in DIR, emptied first; commits as refs/handoff/NAME,
#           dropped first, so an earlier run's never passes for this one's.
#
# FILES_ONLY=true hands on the files alone and runs no git, for an agent that
# commits nothing and a publishing job with no checkout. A bundle found in such
# a hand-off is not read.
#
# Intake drops a file that is missing from FILES, is not a regular file or is
# over its size, with a warning: it then reads as one the agent never wrote. It
# refuses the commits as a whole (`refused` says why, no ref is left) when the
# bundle:
#   - is not a regular file, is too large, or cannot be read
#   - names anything but the one ref it should
#   - needs a commit this checkout does not have, or holds a malformed object
#   - does not descend from BASE_SHA
# What the commits may contain is actions/push-round's to judge, not this one's.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null  # hk lints the files in batches
. "$HERE/../push-round/clean-git.sh"

out() { echo "$1" >> "$GITHUB_OUTPUT"; }
case "${NAME:-}" in ''|*[!a-z0-9-]*) echo "::error::name '${NAME:-}' must be lower-case letters, digits and dashes"; exit 2 ;; esac
HANDOFF="${RUNNER_TEMP:?}/handoff-$NAME"
BUNDLE="$HANDOFF/commits.bundle"
MAX_BUNDLE="${MAX_BUNDLE:-104857600}"
REF="refs/handoff/$NAME"

files_only() { [ "${FILES_ONLY:-}" = true ]; }
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }

# take FROM TO: the FILES of one directory into the other, and nothing else.
take() {
  local name max
  [ -n "${FILES:-}" ] || return 0
  while read -r name max; do
    [ -n "$name" ] || continue
    case "$name" in */*|.*) echo "::error::files takes plain names, not '$name'"; exit 2 ;; esac
    if [ ! -e "$1/$name" ] && [ ! -L "$1/$name" ]; then continue; fi
    if ! regular "$1/$name"; then
      echo "::warning title=Agent file dropped::$name is not a regular file."
    elif [ "$(wc -c < "$1/$name")" -gt "$max" ]; then
      echo "::warning title=Agent file dropped::$name is over its limit of $max bytes."
    else
      cp "$1/$name" "$2/$name"
    fi
  done <<<"$FILES"
}
fresh() { rm -rf "${1:?}"; ( umask 077; mkdir -p "$1" ); }

pack() {
  local n
  fresh "$HANDOFF"
  take "${DIR:-}" "$HANDOFF"
  if files_only; then out "commits=0"; echo "files handed on"; return 0; fi
  isolate_checkout
  n=$(git rev-list --count "$BASE_SHA..HEAD")
  if [ "$n" -gt 0 ]; then
    git update-ref "$REF" HEAD
    # Left out: what the other checkout has, so a merge brings no base history.
    # An empty file when that fails: intake then refuses the commits by name
    # rather than reading none.
    git bundle create -q "$BUNDLE" "$REF" --not "$BASE_SHA" --remotes=origin || : > "$BUNDLE"
  fi
  out "commits=$n"
  echo "$n commit(s) handed on"
}

refuse() {
  git update-ref -d "$REF"
  out "commits=0"
  out "refused=$1"
  echo "::warning title=Commits refused::$1"
  exit 0
}

intake() {
  # Nothing arrived is told apart from an agent that committed nothing.
  out "received=$([ -n "$(ls -A "$HANDOFF" 2>/dev/null)" ] && echo true || echo false)"
  [ -z "${DIR:-}" ] || { fresh "$DIR"; take "$HANDOFF" "$DIR"; }
  if files_only; then out "commits=0"; return 0; fi
  isolate_checkout
  git update-ref -d "$REF"
  if [ ! -e "$BUNDLE" ] && [ ! -L "$BUNDLE" ]; then out "commits=0"; echo "no commits handed on"; return 0; fi
  regular "$BUNDLE" || refuse "the commits' bundle is not a regular file"
  [ "$(wc -c < "$BUNDLE")" -le "$MAX_BUNDLE" ] || refuse "the commits are over $MAX_BUNDLE bytes"
  local heads
  heads=$(git bundle list-heads "$BUNDLE" 2>/dev/null) || refuse "the commits could not be read"
  [[ "$heads" =~ ^[0-9a-f]+\ "$REF"$ ]] || refuse "the commits' bundle names another ref than $REF"
  git -c fetch.fsckObjects=true fetch -q --no-tags --no-recurse-submodules --no-write-fetch-head "$BUNDLE" "+$REF:$REF" \
    || refuse "the commits do not fit this checkout, or one is malformed"
  git merge-base --is-ancestor "$BASE_SHA" "$REF" || refuse "the commits do not start from $BASE_SHA"
  [ "${CHECKOUT:-}" != true ] || git checkout -q --detach "$REF"
  out "commits=$(git rev-list --count "$BASE_SHA..$REF")"
}

case "${1:-}" in
  pack|intake) "$1" ;;
  *) echo "usage: handoff.sh pack|intake" >&2; exit 2 ;;
esac
