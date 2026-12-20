#!/usr/bin/env bash
# Post one comment per key, and edit it in place on every later run.
#
# claude-code-action's own sticky comment is tag-mode only, and tag mode is
# closed to both workflows that want one here. It rewrites the prompt, so a
# slash command never expands, and it sets up its own branch and push tooling,
# where deps-verify pushes only from a deterministic step that checks the
# commits first.
#
# The comment is found by a hidden marker in the body, never by author or
# position: `gh pr comment --edit-last` edits the last comment by the token,
# which is the wrong one as soon as anything else comments in between.
#
# With DELETE=true it removes that comment instead, or does nothing when there
# is none, so a report that has gone clean can retract itself.
#
# With READ=true it changes nothing: it finds that comment and hands its body
# back, as the `body` output and in BODY_FILE when one is named, so a caller
# that stores a value in its comment reads it through this one pick. deps-verify
# reads its previous comment this way once per run.
#
# With ID set (the `id` a READ step returned), it writes or deletes that
# comment without listing the comments again.
#
# Reads its inputs from the environment and writes action/id/url to
# $GITHUB_OUTPUT. action.yml is a thin wrapper; test.sh runs `--pick` and `--body`
# directly. `--body` is how deps-verify reads back a value it stored in a comment.
set -euo pipefail

marker() { printf '<!-- dodi-sticky: %s -->' "$1"; }

# Pick the sticky comment for a key from comments payloads on stdin (one JSON
# array per page) and print jq EXPR of it (`.id`, `.body`), or nothing when
# there is none. Bot-authored only: the marker is visible in any raw body, so
# a person quoting one back would otherwise capture the key. With AUTHOR set
# (a bot's login, `[bot]` optional), only that bot's: any workflow can post as
# github-actions[bot], marker and all.
pick() {
  jq -rs --arg m "$(marker "$1")" --arg a "${AUTHOR:-}" \
    "def login: (. // \"\") | ascii_downcase | sub(\"\\\\[bot\\\\]\$\"; \"\");
     [.[][] | select((.body // \"\") | contains(\$m))
            | select(.user.type == \"Bot\")
            | select(\$a == \"\" or (.user.login | login) == (\$a | login))]
     | first // empty | $2"
}

case "${1:-}" in
  --pick) pick "${2:?--pick needs a key}" .id;   exit 0 ;;
  --body) pick "${2:?--body needs a key}" .body; exit 0 ;;
esac

: "${KEY:?}" "${REPO:?}" "${NUMBER:?}"
delete="${DELETE:-false}"

if [ "${READ:-false}" = "true" ]; then
  # The id and the node id on the first two lines, the body after them: one
  # pass over the pages.
  found="$(gh api "/repos/$REPO/issues/$NUMBER/comments?per_page=100" --paginate | pick "$KEY" '"\(.id)\n\(.node_id)\n\(.body)"')"
  id="${found%%$'\n'*}"
  rest="${found#*$'\n'}"
  node="${rest%%$'\n'*}"
  body="${rest#*$'\n'}"
  [ -n "$id" ] || node=
  [ -z "${BODY_FILE:-}" ] || printf '%s' "$body" > "$BODY_FILE"
  # A delimiter no body can contain, so the body cannot end the output early.
  delim="END_BODY_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  {
    echo "action=$([ -n "$id" ] && echo found || echo none)"
    echo "id=$id"
    echo "node-id=$node"
    printf 'body<<%s\n%s\n%s\n' "$delim" "$body" "$delim"
  } >> "$GITHUB_OUTPUT"
  echo "sticky comment '$KEY' $([ -n "$id" ] && echo "read: $id" || echo 'not found')"
  exit 0
fi

if [ "$delete" != "true" ]; then
  : "${BODY_FILE:?}"
  if [ ! -f "$BODY_FILE" ]; then
    echo "::error::sticky-comment: $BODY_FILE does not exist. The step that was meant to write it did not."
    exit 1
  fi
  if [ ! -s "$BODY_FILE" ]; then
    echo "::error::sticky-comment: $BODY_FILE is empty. Refusing to post a blank comment."
    exit 1
  fi
  # A marker line in the body would let this comment pass for another key's.
  # The body is often an agent's text, so it is dropped rather than trusted.
  body="$(printf '%s\n\n%s\n' "$(marker "$KEY")" "$(grep -v '<!-- *dodi-sticky:' "$BODY_FILE" || :)")"
fi

# ID is the comment a READ in the same job already found: no second lookup.
existing="${ID:-}"
[ -n "$existing" ] || existing="$(gh api "/repos/$REPO/issues/$NUMBER/comments?per_page=100" --paginate | pick "$KEY" .id)"

if [ "$delete" = "true" ]; then
  if [ -n "$existing" ]; then
    gh api -X DELETE "/repos/$REPO/issues/comments/$existing" >/dev/null
    verb=deleted
  else
    verb=none
  fi
  echo "action=$verb" >> "$GITHUB_OUTPUT"
  echo "sticky comment '$KEY' $verb"
  exit 0
fi

if [ -n "$existing" ]; then
  verb=updated
  written="$(gh api -X PATCH "/repos/$REPO/issues/comments/$existing" \
             -f body="$body" --jq '"\(.id) \(.html_url)"')"
else
  verb=created
  written="$(gh api "/repos/$REPO/issues/$NUMBER/comments" \
             -f body="$body" --jq '"\(.id) \(.html_url)"')"
fi
read -r id url <<< "$written"

{
  echo "action=$verb"
  echo "id=$id"
  echo "url=$url"
} >> "$GITHUB_OUTPUT"
echo "sticky comment '$KEY' $verb: $url"
