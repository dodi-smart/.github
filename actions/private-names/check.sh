#!/usr/bin/env bash
# Fail a pull request whose commit messages, title or body hold a private name.
# This repo is public, and commit text also ends up in the changelog and the
# release notes, where an edit no longer takes it back. For this repo alone, so
# there is no action.yml: callers could pin one.
#
# NAMES holds the list, one name per line, from a secret. Nothing here prints a
# name, a commit subject or a tool's own error: the log is as public as the
# text, so a hit says only which commit or field to look at.
#
# A name matches in any case, across a line wrap, and only as a whole word: not
# beside another letter or digit, so a short name does not hit a longer word. An
# underscore, a dash, a dot or a slash is an edge. A side of a name that is itself
# punctuation needs no edge, so `@host` is found in an address. Another spelling
# of a name is another line in the list.
#
# The title and body come from the event file, not the environment: Linux caps
# one variable at 128 KiB, which a long body can pass.
#
# Exit 1 on a hit and on anything that could not be read. An empty list is a
# warning that says nothing was checked.
set -euo pipefail
# Upper and lower case of every script, whatever the runner's locale is.
export LC_ALL=C.UTF-8

: "${GITHUB_EVENT_PATH:?}"
cannot() { echo "::error title=Private names::$1, so a private name cannot be ruled out"; exit 1; }
event() { jq -er ".pull_request | $1" "$GITHUB_EVENT_PATH" 2>/dev/null; }

if ! { base=$(event .base.sha) && head=$(event .head.sha) && title=$(event .title) && body=$(event '.body // ""'); }; then
  cannot "the pull request could not be read from the event"
fi

# One extended regular expression per name, with its own special characters
# escaped. Blank lines go: an empty pattern matches everything. The list goes to
# grep as a file, never an argument, which any process list shows.
patterns=$(sed -E \
  -e 's/[[:space:]]+/ /g' -e 's/^ //' -e 's/ $//' -e '/^$/d' \
  -e 's/[][\\.^$*+?(){}|]/\\&/g' \
  -e 's/^[[:alnum:]]/(^|[^[:alnum:]])&/' -e 's/[[:alnum:]]$/&($|[^[:alnum:]])/' <<<"${NAMES:-}")

if [ -z "$patterns" ]; then
  if [ "$(event .head.repo.fork || true)" = true ]; then
    why="a pull request from a fork gets no secret"
  else
    why="the list of names is empty, or this repository cannot read the secret that holds it"
  fi
  echo "::warning title=Private names not checked::$why. Nothing looked for a private name here: read the commit messages, the title and the body before you merge."
  exit 0
fi

failed=0
# $1 where the text is, $2 the text. The text is one string, not a pipe: grep -q
# stops at the first match, and under pipefail a cut pipe would read as no match.
look() {
  local rc=0
  grep -qiE -f <(printf '%s\n' "$patterns") <<<"$(tr -s '[:space:]' ' ' <<<"$2")" 2>/dev/null || rc=$?
  case "$rc" in
    0) failed=1
       echo "::error title=Private name::$1 holds a name from the private list. This repository is public: write \"a consuming repo\" or the like instead." ;;
    1) ;;
    *) cannot "$1 could not be searched" ;;
  esac
}

look "the pull request title" "$title"
look "the pull request body" "$body"
commits=$(git rev-list --reverse "$base..$head" 2>/dev/null) || cannot "the commits of the pull request could not be read"
for sha in $commits; do
  message=$(git log -1 --format=%B "$sha" 2>/dev/null) || cannot "commit ${sha:0:10} could not be read"
  look "the message of commit ${sha:0:10}" "$message"
done

[ "$failed" -eq 0 ] || exit 1
# The count shows a list saved in the wrong shape: commas on one line are one name.
echo "no private name in the title, the body or any commit message (looked for $(wc -l <<<"$patterns" | tr -d ' ') name(s))"
