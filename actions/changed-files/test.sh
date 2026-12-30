#!/usr/bin/env bash
# Assert the two claims a skip rests on: which paths match, and that every doubt
# comes out as `matched=true`. The API is faked with a `gh` on PATH that prints
# a fixture, so nothing here needs a network.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/changed-files.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/changed-files-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export RUNNER_TEMP="$WORK"   # where changed-files.sh writes files-path
pass=0; fail=0

mkdir "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
[ -z "${FAKE_GH_FAIL:-}" ] || { echo "HTTP 403" >&2; exit 1; }
[ -z "${FAKE_GH_LOG:-}" ] || printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$*" in
  */compare/*)
    # The real endpoint answers with JSON, so the script's own filter runs on it.
    while [ $# -gt 0 ]; do [ "$1" != --jq ] || { filter="$2"; break; }; shift; done
    jq -r "$filter" "$FAKE_GH_FILE" ;;
  *) cat "$FAKE_GH_FILE" ;;
esac
GH
chmod +x "$WORK/bin/gh"

ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }

# $1 name, $2 patterns, $3 want, paths on stdin
match() {
  local got
  got="$("$SCRIPT" --match "$2")"
  if [ "$got" = "$3" ]; then ok "$1"; else bad "$1" "got $got, wanted $3"; fi
}

# $1 name, $2 patterns, $3 want, paths on stdin: every path must match.
allmatch() {
  local got
  got="$("$SCRIPT" --all "$2")"
  if [ "$got" = "$3" ]; then ok "$1"; else bad "$1" "got $got, wanted $3"; fi
}

P=$'supabase/migrations\nsupabase/seed.sql'
printf 'supabase/migrations/a/b.sql\n'           | match "a directory covers what is under it" $'supabase/migrations/\n' true
printf 'supabase/migrations-old/a.sql\n'         | match "a directory is not a name prefix" "$P" false
printf 'src/a.ts\nsupabase/migrations/1_x.sql\n' | match "a migration matches"        "$P" true
printf 'src/a.ts\nREADME.md\n'                   | match "nothing relevant"           "$P" false
printf 'supabase/migrations/a/b/c.sql\n'         | match "a star crosses a slash"     "$P" true
printf 'supabase/seed.sql\n'                     | match "an exact path matches"      "$P" true
printf 'supabase/seed.sql.bak\n'                 | match "an exact path is not a prefix" "$P" false
printf 'docs/a/b.md\n'                           | match "the docs-only shape"        $'**.md\ndocs/**' true
printf '\n'                                      | match "no files"                   "$P" false
printf 'supabase/migrations/1.sql\n'             | match "blank pattern lines ignored" $'\n  \nsupabase/migrations/*\n' true

D=$'**.md\ndocs/**'
printf 'README.md\ndocs/a/b.png\n'  | allmatch "every file docs-only"          "$D" true
printf 'README.md\nsrc/a.ts\n'      | allmatch "one file outside is not docs-only" "$D" false
printf 'docs/a.md\n'                | allmatch "a single docs file"            "$D" true
printf '\n'                          | allmatch "no files is never all-matched" "$D" false
printf 'README.md\n'                | allmatch "no patterns is never all-matched" $'\n  \n' false
printf 'a/b/CHANGELOG.md\n'         | allmatch "a star crosses a slash"        "$D" true
printf 'README.md.bak\n'            | allmatch "the extension must be the end" "$D" false

# $1 name, $2 want matched, $3 fixture file, extra env in $4.. as VAR=val.
# WANT_ALL, when set in the caller, is the all-matched value to assert too, and
# WANT_COMPLETE the complete value.
run() {
  local name="$1" want="$2" fixture="$3" out; shift 3
  out="$WORK/out"; : > "$out"
  env PATH="$WORK/bin:$PATH" FAKE_GH_FILE="$fixture" GITHUB_OUTPUT="$out" REPO=o/r "$@" \
    "$SCRIPT" > "$WORK/log" 2>&1
  local got; got="$(sed -n 's/^matched=//p' "$out")"
  local gotall; gotall="$(sed -n 's/^all-matched=//p' "$out")"
  local gotcomplete; gotcomplete="$(sed -n 's/^complete=//p' "$out")"
  if [ "$got" != "$want" ]; then bad "$name" "got ${got:-<none>}, wanted $want"
  elif [ -n "${WANT_ALL:-}" ] && [ "$gotall" != "$WANT_ALL" ]; then
    bad "$name (all-matched)" "got ${gotall:-<none>}, wanted $WANT_ALL"
  elif [ -n "${WANT_COMPLETE:-}" ] && [ "$gotcomplete" != "$WANT_COMPLETE" ]; then
    bad "$name (complete)" "got ${gotcomplete:-<none>}, wanted $WANT_COMPLETE"
  else ok "$name"; fi
}

printf 'src/a.ts\t\nREADME.md\t\n' > "$WORK/irrelevant"
printf 'supabase/migrations/1.sql\t\n' > "$WORK/relevant"
printf 'src/a.ts\tsupabase/migrations/1.sql\n' > "$WORK/renamed-out"
: > "$WORK/empty"
for i in $(seq 1 2999); do printf 'src/f%s.ts\t\n' "$i"; done > "$WORK/just-under"
for i in $(seq 1 3000); do printf 'src/f%s.ts\t\n' "$i"; done > "$WORK/at-cap"

printf 'README.md\t\ndocs/a.md\t\n' > "$WORK/docs-only"
printf 'README.md\t\nsrc/a.ts\t\n' > "$WORK/docs-and-code"
for i in $(seq 1 3000); do printf 'docs/f%s.md\t\n' "$i"; done > "$WORK/docs-at-cap"

# Only a fully read, fully matching list is all-matched. Every doubt is false.
WANT_ALL=true  run "all-matched: a docs-only diff"          true  "$WORK/docs-only"     NUMBER=1 PATTERNS="$D"
WANT_ALL=false run "all-matched: docs plus code"            true  "$WORK/docs-and-code" NUMBER=1 PATTERNS="$D"
WANT_ALL=false run "all-matched: no pull request number"    true  "$WORK/docs-only"     NUMBER= PATTERNS="$D"
WANT_ALL=false run "all-matched: no patterns"               true  "$WORK/docs-only"     NUMBER=1 PATTERNS=
WANT_ALL=false run "all-matched: an empty diff"             true  "$WORK/empty"         NUMBER=1 PATTERNS="$D"
WANT_ALL=false run "all-matched: an unreadable diff"        true  "$WORK/docs-only"     NUMBER=1 PATTERNS="$D" FAKE_GH_FAIL=1
WANT_ALL=false run "all-matched: the cap, even if every file matches" true "$WORK/docs-at-cap" NUMBER=1 PATTERNS="$D"
printf 'docs/a.md\tsrc/a.ts\n' > "$WORK/renamed-out-of-docs"
WANT_ALL=false run "all-matched: a file renamed out of docs" true "$WORK/renamed-out-of-docs" NUMBER=1 PATTERNS="$D"

# `complete` says the list is the whole diff, whatever the patterns: only a read,
# non-empty list below the cap qualifies, and a caller that lints from `files`
# alone relies on that.
WANT_COMPLETE=true  run "complete: a read list"                true  "$WORK/relevant"   NUMBER=1 PATTERNS="$P"
WANT_COMPLETE=true  run "complete: a read list, no patterns"   true  "$WORK/relevant"   NUMBER=1 PATTERNS=
WANT_COMPLETE=true  run "complete: one under the cap"          false "$WORK/just-under" NUMBER=1 PATTERNS="$P"
WANT_COMPLETE=false run "complete: no pull request number"     true  "$WORK/relevant"   NUMBER= PATTERNS="$P"
WANT_COMPLETE=false run "complete: an empty diff"              true  "$WORK/empty"      NUMBER=1 PATTERNS="$P"
WANT_COMPLETE=false run "complete: an unreadable diff"         true  "$WORK/relevant"   NUMBER=1 PATTERNS="$P" FAKE_GH_FAIL=1
WANT_COMPLETE=false run "complete: the cap"                    true  "$WORK/at-cap"     NUMBER=1 PATTERNS="$P"
WANT_COMPLETE=false run "complete: the cap, no patterns"       true  "$WORK/at-cap"     NUMBER=1 PATTERNS=

run "irrelevant files skip"            false "$WORK/irrelevant" NUMBER=1 PATTERNS="$P"
run "a relevant file runs"             true  "$WORK/relevant"   NUMBER=1 PATTERNS="$P"
run "a file renamed out of a directory runs" true "$WORK/renamed-out" NUMBER=1 PATTERNS="$P"
run "no pull request number runs"      true  "$WORK/irrelevant" NUMBER= PATTERNS="$P"
run "no patterns runs"                 true  "$WORK/irrelevant" NUMBER=1 PATTERNS=
run "an empty diff runs"               true  "$WORK/empty"      NUMBER=1 PATTERNS="$P"
run "an unreadable diff runs"          true  "$WORK/irrelevant" NUMBER=1 PATTERNS="$P" FAKE_GH_FAIL=1
run "one under the cap still skips"    false "$WORK/just-under" NUMBER=1 PATTERNS="$P"
run "the cap counts as matched"        true  "$WORK/at-cap"     NUMBER=1 PATTERNS="$P"

# --- a push, opt-in through `on-push`. Same rule: every doubt is `matched=true`
# and `all-matched=false`, so the work runs.
A=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
Z=0000000000000000000000000000000000000000
# $1 fixture, $2 compare status, then one `name` or `name<TAB>old name` per file.
compare() {
  local file="$1" status="$2"; shift 2
  printf '%s\n' "$@" | jq -Rn --arg s "$status" '{status: $s, files: [inputs | select(. != "") | split("\t")
    | {filename: .[0]} + (if .[1] then {previous_filename: .[1]} else {} end)]}' > "$WORK/$file"
}
# $1 name, $2 matched, $3 all-matched, $4 complete, $5 fixture, extra env after.
push() {
  local name="push: $1" m="$2" a="$3" c="$4" f="$5"; shift 5
  WANT_ALL="$a" WANT_COMPLETE="$c" run "$name" "$m" "$WORK/$f" \
    EVENT=push ON_PUSH=true NUMBER= BEFORE="$A" AFTER="$B" PATTERNS="$D" "$@"
}
compare c-docs       ahead     README.md docs/a.png
compare c-mixed      ahead     README.md src/a.ts
compare c-code       ahead     src/a.ts
compare c-into-docs  ahead     $'docs/a.ts\tsrc/a.ts'
compare c-out-docs   ahead     $'src/a.ts\tdocs/a.md'
compare c-empty      ahead
compare c-diverged   diverged  README.md
compare c-behind     behind    README.md
compare c-identical  identical README.md
many=(); for i in $(seq 1 300); do many+=("docs/$i.md"); done
compare c-at-cap     ahead     "${many[@]}"
compare c-under-cap  ahead     "${many[@]:1}"
echo '{"status": "ahead"}' > "$WORK/c-no-files"
echo 'not json'            > "$WORK/c-garbage"

: > "$WORK/calls"
push "every file inside the paths"         true  true  true  c-docs FAKE_GH_LOG="$WORK/calls"
# The files are on the first page only, whatever the page size, so one call has them all.
if [ "$(grep -c . "$WORK/calls")" = 1 ] && grep -qF "repos/o/r/compare/$A...$B" "$WORK/calls" && ! grep -q -- '--paginate' "$WORK/calls"; then
  ok "push: one compare call, before...after, unpaged"
else
  bad "push: one compare call, before...after, unpaged" "$(cat "$WORK/calls")"
fi
push "one file outside"                    true  false true  c-mixed
push "no file inside"                      false false true  c-code
push "a file renamed into the paths"       true  false true  c-into-docs
push "a file renamed out of the paths"     true  false true  c-out-docs
push "one under the cap still skips"       true  true  true  c-under-cap
push "no patterns"                         true  false true  c-docs PATTERNS=
push "the file cap is a doubt"             true  false false c-at-cap
push "an empty list is a doubt"            true  false false c-empty
push "no file list is a doubt"             true  false false c-no-files
push "a diverged compare (force push)"     true  false false c-diverged
push "a push back to an older commit"      true  false false c-behind
push "an identical compare"                true  false false c-identical
push "an API error is a doubt"             true  false false c-docs FAKE_GH_FAIL=1
push "an answer that is not JSON"          true  false false c-garbage
push "an all-zero before (new branch)"     true  false false c-docs BEFORE="$Z"
push "an all-zero after (deleted branch)"  true  false false c-docs AFTER="$Z"
push "no before"                           true  false false c-docs BEFORE=
push "a before that is not a commit id"    true  false false c-docs BEFORE=main
push "off by default"                      true  false false c-docs ON_PUSH=false
# `before` and `after` are also in a pull request's `synchronize` payload.
push "another event is not a push"         true  false false c-docs EVENT=workflow_dispatch

# A pull request number wins, so the input changes nothing on a pull request.
printf 'README.md\t\n' > "$WORK/pr-docs"
WANT_ALL=true WANT_COMPLETE=true run "on-push leaves a pull request alone" true "$WORK/pr-docs" \
  EVENT=pull_request ON_PUSH=true NUMBER=1 BEFORE="$A" AFTER="$B" PATTERNS="$D"

# The list a caller reads: both names of a rename, once each, sorted.
out="$WORK/out"; : > "$out"
env PATH="$WORK/bin:$PATH" FAKE_GH_FILE="$WORK/renamed-out" GITHUB_OUTPUT="$out" REPO=o/r NUMBER=1 PATTERNS="$P" \
  "$SCRIPT" > /dev/null 2>&1
end="$(sed -n 's/^files<<//p' "$out")"
want="files<<$end"$'\nsrc/a.ts\nsupabase/migrations/1.sql\n'"$end"
if grep -qxF 'matched=true' "$out" && [ "$(sed -n '/^files</,$p' "$out")" = "$want" ]; then
  ok "files output lists both names of a rename"
else
  bad "files output lists both names of a rename" "$(cat "$out")"
fi
# A file can be named like an end marker, or like an output.
printf 'CHANGED_FILES_EOF\t\nall-matched=true\t\nz<<CHANGED_FILES_EOF\t\n' > "$WORK/forged"
f2="$WORK/out2"; : > "$f2"
env PATH="$WORK/bin:$PATH" LC_ALL=C FAKE_GH_FILE="$WORK/forged" GITHUB_OUTPUT="$f2" REPO=o/r NUMBER=1 PATTERNS="$P" "$SCRIPT" > /dev/null 2>&1
end2="$(sed -n 's/^files<<//p' "$f2" | sed -n 1p)"
if [ "$end2" != "$end" ] && [ "${#end2}" -ge 40 ] && [ "$(grep -cxF "$end2" "$f2")" = 1 ] && [ "$(tail -n 1 "$f2")" = "$end2" ]; then
  ok "a file name cannot end the list early"
else
  bad "a file name cannot end the list early" "$(cat "$f2")"
fi
fpath="$(sed -n 's/^files-path=//p' "$out")"
if [ -f "$fpath" ] && [ "$(cat "$fpath")" = $'src/a.ts\nsupabase/migrations/1.sql' ]; then
  ok "files-path holds the same list"
else
  bad "files-path holds the same list" "${fpath:-<none>}"
fi
: > "$out"
env PATH="$WORK/bin:$PATH" FAKE_GH_FILE="$WORK/irrelevant" GITHUB_OUTPUT="$out" REPO=o/r NUMBER=1 FAKE_GH_FAIL=1 \
  "$SCRIPT" > /dev/null 2>&1
fpath="$(sed -n 's/^files-path=//p' "$out")"
if [ -f "$fpath" ] && [ ! -s "$fpath" ]; then ok "files-path is an empty file when the list was not read"
else bad "files-path is an empty file when the list was not read" "${fpath:-<none>}"; fi

# The gate jobs run on an image that guarantees bash, gh and jq only.
if grep -q 'python' "$SCRIPT"; then bad "no python3 dependency" "changed-files.sh mentions python"; else ok "no python3 dependency"; fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
