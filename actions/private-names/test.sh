#!/usr/bin/env bash
# Assert that a private name is caught in every field it could be published
# from, that the log never repeats it, and that a missing list never reads as a
# pass. Each case runs check.sh on a real repository and an event file. Every
# name here is made up.
# `A && B || C` is a report, not control flow.
# shellcheck disable=SC2015
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/check.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/private-names-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK" GIT_CONFIG_NOSYSTEM=1
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; sed 's/^/       /' "$WORK/log"; fail=$((fail + 1)); }

LIST=$'zorblax\nBlue Heron\nquux.example\nСиня Чапла'

git init -q "$WORK/repo"
cd "$WORK/repo" || exit 1
git config user.name t; git config user.email t@example.invalid; git config commit.gpgsign false
commit() { git commit -q --allow-empty --no-verify -m "$1"; git rev-parse HEAD; }
# The base already holds a name: history is not this pull request's doing.
BASE=$(commit 'fix: old zorblax leftovers')

# $1 name, $2 want exit code, $3 text the log must hold, then assignments:
# TITLE, BODY, NAMES, FORK, HEAD (a commit; default a clean one).
CLEAN=$(commit $'feat: add a check\n\nIt reads text.')
run() {
  local name="$1" want="$2" text="$3" rc; shift 3
  local TITLE='feat: add a check' BODY='Adds a check.' NAMES="$LIST" FORK=false HEAD="$CLEAN" kv
  for kv in "$@"; do local "${kv?}"; done
  printf '%s' "$BODY" > "$WORK/body"
  jq -n --arg t "$TITLE" --rawfile b "$WORK/body" --arg base "$BASE" --arg head "$HEAD" --argjson fork "$FORK" \
    '{pull_request: {title: $t, body: (if $b == "" then null else $b end), base: {sha: $base}, head: {sha: $head, repo: {fork: $fork}}}}' \
    > "$WORK/event.json"
  NAMES="$NAMES" GITHUB_EVENT_PATH="$WORK/event.json" "$SCRIPT" > "$WORK/log" 2>&1
  rc=$?
  if [ "$rc" -ne "$want" ]; then bad "$name: exit $rc, wanted $want"
  elif ! grep -qF -- "$text" "$WORK/log"; then bad "$name: the log does not say '$text'"
  elif grep -qiE 'zorblax|heron|quux|Чапла' "$WORK/log"; then bad "$name: the log repeats a name"
  else ok "$name"; fi
}
at() { git checkout -q --detach "$CLEAN"; }

run "a clean pull request passes"                 0 'no private name'
run "an empty body passes"                        0 'no private name' BODY=

# A hit in each field.
run "a name in the title"                         1 '::error title=Private name::the pull request title' TITLE='fix: zorblax login'
run "a name in the body"                          1 '::error title=Private name::the pull request body' BODY=$'Why\n\nSeen in zorblax.'
at; H=$(commit 'fix: zorblax login')
run "a name in a commit subject"                  1 "commit ${H:0:10}" HEAD="$H"
at; H=$(commit $'fix: login\n\nReported by Blue Heron.')
run "a name in a commit body"                     1 "commit ${H:0:10}" HEAD="$H"
at; H=$(commit 'fix: zorblax'); L=$(commit 'fix: tidy')
run "a name in a commit that is not the last"     1 "commit ${H:0:10}" HEAD="$L"
grep -q "${L:0:10}" "$WORK/log" && bad "a clean commit is reported too" || ok "only the commit with the name is reported"
run "every field with a name is reported"         1 'the pull request title' HEAD="$H" TITLE='zorblax' BODY='zorblax'
[ "$(grep -c '^::error' "$WORK/log")" = 3 ] && ok "three fields, three errors" || bad "three fields, three errors"

# How a name is written.
run "another case"                                1 'title' TITLE='fix: ZorBlax login'
run "inside a path"                               1 'body'  BODY='see https://git.example/org/zorblax#12'
run "beside an underscore"                        1 'body'  BODY='set ZORBLAX_API_KEY'
run "at the very start and end"                   1 'title' TITLE='zorblax'
run "two words wrapped over a line"               1 'body'  BODY=$'reported by Blue\nHeron today'
run "a script other than Latin, another case"     1 'body'  BODY='за СИНЯ чапла.'
run "part of a longer word is no hit"             0 'no private name' TITLE='fix: zorblaxian login'
run "a dot in a name is a dot"                    0 'no private name' BODY='quux-example'
run "a name with a dot"                           1 'body'  BODY='on quux.example now'
run "a mail domain listed with its @"              1 'body'  NAMES='@quux.example' BODY='ask joe@quux.example today'
run "a host suffix listed with its dot"           1 'body'  NAMES='.quux.example' BODY='on shop.quux.example'
run "its other end is still a whole word"         0 'no private name' NAMES='.quux.example' BODY='on shop.quux.examples'
run "a list with CRLF, blanks and spaces"         1 'title' NAMES=$'\r\n  zorblax  \r\n\r\n' TITLE='zorblax'
run "a pass says how many names it looked for"     0 'looked for 4 name(s)'
run "so a list with commas stands out"            0 'looked for 1 name(s)' NAMES='zorblax, Blue Heron, quux.example' TITLE='zorblax'
run "blank lines in a list match nothing"         0 'no private name' NAMES=$'\n\nzorblax\n\n'
run "regex characters in a name are plain text"   0 'no private name' NAMES=$'a.*[b\n(c|d)+\\e$^{2}'
run "a name made of regex characters is found"    1 'body'  NAMES='c++(x)[y]' BODY='uses c++(x)[y] here'
# Long enough that a reader which stops at the first match would cut a pipe.
LONG="zorblax $(printf 'word %.0s' {1..50000})"
run "a name at the start of a very long body"     1 'body'  BODY="$LONG"

# A list that is not there must not look like a pass.
run "no list warns"                               0 '::warning title=Private names not checked::' NAMES=
grep -q 'no private name' "$WORK/log" && bad "no list still claims a pass" || ok "no list claims no pass"
run "a blank list warns"                          0 '::warning title=Private names not checked::' NAMES=$' \r\n\n '
run "a fork without a list warns and says so"     0 'from a fork' NAMES= FORK=true

# What cannot be read is a failure, never a pass.
run "commits that are not in the checkout"        1 'could not be read' HEAD=1111111111111111111111111111111111111111
echo '{}' > "$WORK/event.json"
NAMES="$LIST" GITHUB_EVENT_PATH="$WORK/event.json" "$SCRIPT" > "$WORK/log" 2>&1 \
  && bad "an event without a pull request passes" || ok "an event without a pull request fails"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
