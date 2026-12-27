#!/usr/bin/env bash
# The facts of a dependency PR's branch, from the checkout at its head. See
# action.yml for the outputs.
set -euo pipefail

# Fix commits deps-verify pushed. push-round writes each round as ONE commit
# with a Deps-Verify-Round trailer, so the count never depends on a subject the
# agent chose. Only commits this PR adds: a fix merged with an earlier PR is in
# the base branch's history and is not a round spent on this one.
fixes=$(git log --format='%h %s%x09%(trailers:key=Deps-Verify-Round,valueonly,separator=)' \
          "origin/$BASE_REF..HEAD" | awk -F'\t' '$2 != "" { print $1 }')
rounds=$(printf '%s' "$fixes" | grep -c . || true)

# Generated files pr-iterate's `update-deps` took from the base when they
# conflicted, named on its merge commit: the agent regenerates them. Only those
# since the last fix round: an earlier round regenerated the rest.
regen=$(git log --format='%(trailers:key=Deps-Verify-Round,valueonly,separator=)%x09%(trailers:key=Deps-Verify-Regenerate,valueonly,separator=%x1f)' \
          "origin/$BASE_REF..HEAD" | awk -F'\t' '!done && $1 != "" { done = 1 } !done { print $2 }' | tr '\037' '\n' \
          | sed '/^$/d' | sort -u | paste -sd ' ' -)

# Renovate stops rebasing a branch, so its PR can never automerge, once the
# branch carries a commit by an author it does not ignore. A fix is pushed only
# where the repo's Renovate config ignores FIX_EMAIL: listed in its own
# gitIgnoredAuthors, or inherited from this repo's preset (`default.json` lists
# it). The config is the first file in Renovate's own search order. A repo with
# none is not configured by Renovate here, so a push is not held back. The match
# is textual: a mention in a comment counts.
cfg=''
for f in renovate.json renovate.json5 .github/renovate.json .github/renovate.json5 \
         .gitlab/renovate.json .gitlab/renovate.json5 .renovaterc .renovaterc.json .renovaterc.json5; do
  if [ -f "$f" ]; then cfg="$f"; break; fi
done
if [ -z "$cfg" ] && [ -f package.json ] && jq -e '.renovate' package.json >/dev/null 2>&1; then
  cfg=package.json
fi
preset="[\"']github>${OWNER}/\\.github(#[^\"']*)?[\"']"
if [ -z "$cfg" ]; then
  ok=true; why="no Renovate config in the repo"
elif grep -qF "$FIX_EMAIL" "$cfg"; then
  ok=true; why="$cfg lists the fix author in gitIgnoredAuthors"
elif grep -qE "$preset" "$cfg"; then
  ok=true; why="$cfg extends the shared preset, which ignores the fix author"
else
  ok=false
  why="Renovate does not ignore the fix author here: add \"$FIX_EMAIL\" to gitIgnoredAuthors in $cfg, or extend the shared preset"
fi

{
  echo "regenerate=$regen"
  echo "fix-rounds=$rounds"
  echo "fix-push=$ok"
  echo "why=$why"
  echo "fixes<<EOF_FIXES"
  printf '%s\n' "${fixes:-none}"
  echo "EOF_FIXES"
} >> "$GITHUB_OUTPUT"
echo "fix-rounds=$rounds"
echo "fix-push=$ok: $why"
