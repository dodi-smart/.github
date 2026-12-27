#!/usr/bin/env bash
# Say which version tags a release run cut: every one, and the newest.
#
# Reads the tags from before the release (BEFORE, a sorted list) and compares
# them with the tags after it, so it works whatever cut them. Runs in the
# checkout the release ran in.
#
# A re-run cannot see by that what an earlier attempt cut. The release pushes its tag
# before it publishes, so an attempt that failed in between leaves the tag
# behind, and the next attempt, on the same commit, finds itself behind its own
# release commit and cuts nothing. Without a word here the deploy chained on
# `released` would never run. With several modules it can also release the ones
# the earlier attempt did not reach. So a later attempt reports what the run cut
# before beside what it cut itself: the tags on the commit it checked out and on
# the release commits right on top of it, and only while they are the branch's
# newest.
#
#   BEFORE        file with `git tag --list | sort` from before the release
#   RUN_ATTEMPT   github.run_attempt
#   START         the commit the run checked out (HEAD): a release commit moves HEAD
#   BRANCH        the branch released from, empty for a tag
#   REPO GH_TOKEN with a token, a tag a re-run reports gets the GitHub release the
#                 failed attempt did not reach, since what follows uploads to it
# Writes released, tag, version and tags to $GITHUB_OUTPUT.
set -euo pipefail
: "${BEFORE:?}" "${GITHUB_OUTPUT:?}"

# vX.Y.Z, X.Y.Z, prefixed (core-v1.2.0) and prerelease (v1.4.0-develop.1) all
# match; a bare alias (v1) does not.
versions() { grep -E '(^|[^0-9.])[0-9]+\.[0-9]+\.[0-9]+' || true; }

# --force: alias tags like v1 are force-moved by some configs; a moved tag keeps
# its name, so it never shows in the by-name diff below.
git fetch --force origin 'refs/tags/*:refs/tags/*'

# Only tags THIS history carries. The fetch brings every tag in the repository,
# and a release cut on another branch meanwhile looks the same by name: a main
# run once took develop's prerelease for its own, and its deploy was skipped.
tags=""
while IFS= read -r t; do
  [ -n "$t" ] || continue
  if git merge-base --is-ancestor "$t^{commit}" HEAD 2>/dev/null; then tags+="$t"$'\n'; fi
done < <(comm -13 "$BEFORE" <(git tag --list | sort) | versions)

if [ "${RUN_ATTEMPT:-1}" -gt 1 ] && [ -n "${BRANCH:-}" ]; then
  # A re-run's checkout leaves origin/BRANCH at the old commit.
  git fetch --force origin "refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
  tip="refs/remotes/origin/$BRANCH" start=$(git rev-parse "${START:-HEAD}^{commit}")
  mine=$(git log --first-parent --reverse --format='%H %s' "$start..$tip" \
           | awk '!/^[0-9a-f]+ chore\(release\)!?: / || /^[0-9a-f]+ chore\(release\): merge / { stop = 1 } !stop { print $1 }')
  end=$(tail -n 1 <<<"$mine"); end="${end:-$start}"
  # Its own tags count only when it is a change, not an earlier release's commit.
  git log -1 --format=%s "$start" | grep -qE '^chore\(release\)!?: ' || mine="$start $mine"
  not_new() { grep -vxF -f <(sed '/^$/d' <<<"$tags") || true; }   # less what this attempt cut
  later=$(git tag --merged "$tip" --no-merged "$end" | versions | not_new)
  if [ -n "$later" ]; then
    echo "A newer release is on $BRANCH, so this re-run does not report what an earlier attempt cut: $(tr '\n' ' ' <<<"$later")"
  else
    earlier=$(for c in $mine; do git tag --points-at "$c" | versions; done | not_new)
    [ -z "$earlier" ] || echo "::notice title=Release already cut::an earlier attempt of this run cut it, so it is reported again and what follows can run."
    # Only in a repository that publishes releases: some only tag.
    if [ -n "$earlier" ] && [ -n "${GH_TOKEN:-}" ]; then
      published=$(gh release list --repo "$REPO" --limit 1 --json tagName --jq '.[].tagName')
      for t in ${published:+$earlier}; do
        gh release view "$t" --repo "$REPO" --json tagName >/dev/null 2>&1 && continue
        pre=(); [[ ! "$t" =~ [0-9]+\.[0-9]+\.[0-9]+- ]] || pre=(--prerelease)
        gh release create "$t" --repo "$REPO" --verify-tag --generate-notes ${pre[@]+"${pre[@]}"}
        echo "::warning title=Release finished by a re-run::the attempt that cut $t failed while publishing it. Its GitHub release is there now; anything else it publishes, such as a package, is not."
      done
    fi
    tags+=$'\n'"$earlier"
  fi
fi
tags=$(sed '/^$/d' <<<"$tags" | sort -V)

if [ -z "$tags" ]; then
  { echo "released=false"; echo "tags=[]"; } >> "$GITHUB_OUTPUT"
  echo "No new version tags on this ref; nothing was released."
  exit 0
fi

# A stable tag wins over a prerelease: `sort -V` puts v1.4.0-develop.1 after
# v1.4.0, and semver says the opposite. Among the rest, the tag furthest along the
# history, and only on one commit the highest: modules version apart, so the
# highest number, or the last name, is not the module released last.
stable=$(grep -vE '[0-9]+\.[0-9]+\.[0-9]+-' <<<"$tags" || true)
newest=""
while IFS= read -r t; do
  if [ -z "$newest" ] || git merge-base --is-ancestor "$newest^{commit}" "$t^{commit}"; then newest="$t"; fi
done <<<"${stable:-$tags}"
{
  echo "released=true"
  echo "tag=$newest"
  echo "version=${newest#v}"
  echo "tags=$(jq -Rnc '[inputs]' <<<"$tags")"
} >> "$GITHUB_OUTPUT"
echo "Released: $(tr '\n' ' ' <<<"$tags")(newest: $newest)"
