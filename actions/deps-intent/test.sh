#!/usr/bin/env bash
# Assert when verification is skipped. The costly mistake is a skip that should
# not have happened, above all a `verified` on a red build, so those come first.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0

ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

H1=$(printf 'a%.0s' {1..64})
H2=$(printf 'b%.0s' {1..64})

# $1 name, $2 want judge, then env assignments for the run. Labels default to none.
decide() {
  local name="$1" want="$2" got; shift 2
  got="$(env VERDICT=green UPDATE=other LABELS='[]' ROUNDS=0 INTENT="$H1" PREVIOUS="$H1" "$@" \
         "$HERE/intent.sh" decide | sed -n 's/^judge=//p')"
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "$name" "$got")"
  else bad "$(printf '%-52s -> %s (wanted %s)' "$name" "$got" "$want")"; fi
}

VER='LABELS=["deps:verified"]'
FIX='LABELS=["deps:fixed"]'

# Never skip on anything but green.
decide "red build, verified label, same diff"      agent "$VER" VERDICT=red:build
decide "infra failure, verified label"             agent "$VER" VERDICT=red:infra
decide "build not known yet, verified label"       agent "$VER" VERDICT=
decide "red lock file maintenance"                 agent UPDATE=lockfile INTENT= PREVIOUS= VERDICT=red:test
decide "red build, fixed label, fixes on branch"   agent "$FIX" ROUNDS=1 VERDICT=red:test

# The skip itself.
decide "green, verified, same diff"                skip "$VER"
decide "green, fixed, fix commits still there"     skip "$FIX" ROUNDS=1
decide "green, fixed, fix commits gone"            agent "$FIX" ROUNDS=0
decide "green, same diff, no verdict label yet"    agent
decide "green, same diff, needs-manual label"      agent 'LABELS=["deps:needs-manual"]'
decide "green, same diff, unrelated labels only"   agent 'LABELS=["dependencies","deps:major"]'

# A new or unknown diff is judged.
decide "green, verified, diff changed"             agent "$VER" INTENT="$H2"
decide "green, verified, no earlier record"        agent "$VER" PREVIOUS=
decide "green, verified, empty diff never matches" agent "$VER" INTENT= PREVIOUS=

# Lock file maintenance has nothing to read.
decide "lock file maintenance, green"              lockfile UPDATE=lockfile INTENT= PREVIOUS=
decide "lock file maintenance, green, any label"   lockfile UPDATE=lockfile INTENT= "$FIX"
decide "lock file title but other files changed"   agent UPDATE=lockfile

# The hash, from compare payloads. file NAME PATCH builds one entry.
file() { jq -nc --arg f "$1" --arg p "$2" '{filename: $f, sha: "s1", patch: $p}'; }
page() { printf '{"files":[%s]}\n' "$(paste -sd, -)"; }
hash_of() { "$HERE/intent.sh" hash; }

# $1 name; the hash must be empty.
no_hash() { if [ -z "$(cat | hash_of)" ]; then ok "$1"; else bad "$1"; fi; }

UPDATE_PATCH=$'@@ -2,3 +2,3 @@\n   "a": "1",\n-  "dep1": "1.0.0",\n+  "dep1": "2.0.0",\n   "b": "1",'
MOVED_PATCH=$'@@ -40,3 +40,3 @@\n   "x": "9",\n-  "dep1": "1.0.0",\n+  "dep1": "2.0.0",\n   "y": "9",'
OTHER_PATCH=$'@@ -2,3 +2,3 @@\n-  "dep1": "1.0.0",\n+  "dep1": "3.0.0",'
LOCK_PATCH=$'@@ -1 +1 @@\n-{"lock":1}\n+{"lock":2}'

h_first="$(file package.json "$UPDATE_PATCH" | page | hash_of)"
if [ -n "$h_first" ]; then ok "a manifest change has a hash"; else bad "a manifest change has a hash"; fi

# A rebase onto a moved base changes the context and the hunk header only.
if [ "$(file package.json "$MOVED_PATCH" | page | hash_of)" = "$h_first" ]; then
  ok "a rebase onto a moved base keeps the hash"; else bad "a rebase onto a moved base keeps the hash"; fi

# The lockfile moves with the update and does not count.
if [ "$( { file package.json "$UPDATE_PATCH"; file package-lock.json "$LOCK_PATCH"; } | page | hash_of)" = "$h_first" ]; then
  ok "a lockfile beside the manifest does not change the hash"; else bad "a lockfile beside the manifest does not change the hash"; fi
file package-lock.json "$LOCK_PATCH" | page | no_hash "a lockfile-only change has no hash"
file crates/x/Cargo.lock "$LOCK_PATCH" | page | no_hash "a nested lockfile has no hash"
file gradle/verification.lockfile "$LOCK_PATCH" | page | no_hash "a .lockfile has no hash"
printf '{"files":[]}\n' | no_hash "an empty diff has no hash"
printf '{}\n' | no_hash "a payload with no files has no hash"

# A different version is a different intent.
h_other="$(file package.json "$OTHER_PATCH" | page | hash_of)"
if [ -n "$h_other" ] && [ "$h_other" != "$h_first" ]; then ok "another version has another hash"
else bad "another version has another hash"; fi

# Any other file counts, so an unknown stack is covered.
h_cat="$(file gradle/libs.versions.toml $'@@ -1 +1 @@\n-a = "1"\n+a = "2"' | page | hash_of)"
if [ -n "$h_cat" ]; then ok "a version catalog change has a hash"; else bad "a version catalog change has a hash"; fi
h_rb="$(file Gemfile $'@@ -1 +1 @@\n-gem "a", "1"\n+gem "a", "2"' | page | hash_of)"
if [ -n "$h_rb" ]; then ok "a manifest of an unlisted stack has a hash"; else bad "a manifest of an unlisted stack has a hash"; fi

# Same lines in another file is another intent.
if [ "$(file other/package.json "$UPDATE_PATCH" | page | hash_of)" != "$h_first" ]; then
  ok "the file name is part of the hash"; else bad "the file name is part of the hash"; fi

# No patch (binary, too large): the blob id stands in, so a change still shows.
a="$(jq -nc '{filename:"tool.jar", sha:"aaa"}' | page | hash_of)"
b="$(jq -nc '{filename:"tool.jar", sha:"bbb"}' | page | hash_of)"
if [ -n "$a" ] && [ "$a" != "$b" ]; then ok "a file with no patch hashes its blob id"; else bad "a file with no patch hashes its blob id"; fi

# Pages and their order do not matter.
p1="$(file package.json "$UPDATE_PATCH" | page)"; p2="$(file a.txt $'@@ -1 +1 @@\n-x\n+y' | page)"
one="$(printf '{"files":[%s,%s]}\n' "$(file package.json "$UPDATE_PATCH")" "$(file a.txt $'@@ -1 +1 @@\n-x\n+y')" | hash_of)"
two="$(printf '%s\n%s\n' "$p2" "$p1" | hash_of)"
if [ "$one" = "$two" ]; then ok "the hash is the same across pages"; else bad "the hash is the same across pages"; fi

# The API stops listing at 300 files: a cut-off list cannot prove anything.
many="$(for i in $(seq 1 300); do file "f$i.txt" $'@@ -1 +1 @@\n-x\n+y'; done | page)"
printf '%s' "$many" | no_hash "a diff cut off at 300 files has no hash"

# Fix commits are counted from the trailer, on any page.
count() {
  local name="$1" want="$2" json="$3" got
  got="$(printf '%s' "$json" | "$HERE/intent.sh" rounds)"
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "$name" "$got")"; else bad "$(printf '%-52s -> %s (wanted %s)' "$name" "$got" "$want")"; fi
}
c() { jq -nc --arg m "$1" '{commit:{message:$m}}'; }
count "no commits"                     0 '{}'
count "a renovate commit"              0 "{\"commits\":[$(c 'chore(deps): update x')]}"
count "a fix commit with the trailer"  1 "{\"commits\":[$(c $'chore(deps): adapt\n\nbody\n\nDeps-Verify-Round: 1')]}"
count "a trailer quoted mid-line"      0 "{\"commits\":[$(c 'notes about Deps-Verify-Round: 1')]}"
count "rounds on two pages"            2 "{\"commits\":[$(c $'a\n\nDeps-Verify-Round: 1')]} {\"commits\":[$(c $'b\n\nDeps-Verify-Round: 2')]}"

# The previous hash comes from the comment body sticky-comment hands back.
prev() {
  local name="$1" want="$2" body="$3" got
  got="$(printf '%s' "$body" | "$HERE/intent.sh" previous)"
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "$name" "${got:0:8}")"
  else bad "$(printf '%-52s -> %s (wanted %s)' "$name" "${got:-<none>}" "${want:-<none>}")"; fi
}
prev "no comment"                      ""    ""
prev "hash read from the comment"      "$H1" "$(printf '**deps:verified** ok\n<!-- deps-intent: %s -->' "$H1")"
prev "comment from before the marker"  ""    "**deps:verified** ok"
prev "a short or malformed hash"       ""    "<!-- deps-intent: abc -->"
prev "the job's line is the last one"  "$H1" "$(printf '<!-- deps-intent: %s -->\ntext\n<!-- deps-intent: %s -->' "$H2" "$H1")"
prev "a hash inside a held patch"      ""    "$(printf '+<!-- deps-intent: %s -->' "$H1")"

# A run reads the comment from comment-file when the caller names one, and
# never calls the API for it; without one it reads it through the API.
STUB=$(mktemp -d); trap 'rm -rf "$STUB"' EXIT
cat > "$STUB/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *labels*)   echo '[]' ;;
  *compare*)  [ -z "${GH_NO_COMPARE:-}" ] || exit 1
              echo '{"files":[{"filename":"src/a.ts","patch":"+x"}]}' ;;
  *comments*) [ -z "${GH_NO_COMMENTS:-}" ] || exit 1
              jq -nc --arg b "$COMMENT" --arg by "${STUB_LOGIN:-github-actions[bot]}" '[{id:1,user:{type:"Bot",login:$by},body:("<!-- dodi-sticky: deps-verify -->\n"+$b)}]' ;;
  *) exit 1 ;;
esac
GH
chmod +x "$STUB/gh"
run_prev() {
  local name="$1" want="$2" got; shift 2
  got=$(env PATH="$STUB:$PATH" GITHUB_OUTPUT=/dev/null REPO=o/r BASE_REF=main HEAD_SHA=abc NUMBER=1 VERDICT=green \
          COMMENT="$(printf '<!-- deps-intent: %s -->' "$H1")" "$@" "$HERE/intent.sh" run 2>&1 | sed -n 's/^diff hash: .* (previous: \(.*\))$/\1/p')
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "$name" "${got:0:8}")"
  else bad "$(printf '%-52s -> %s (wanted %s)' "$name" "${got:-<none>}" "$want")"; fi
}
printf '<!-- deps-intent: %s -->' "$H2" > "$STUB/prev.md"
run_prev "comment-file is read, the API never asked"  "$H2"   COMMENT_FILE="$STUB/prev.md" GH_NO_COMMENTS=1
run_prev "a named file that is missing is no comment" none    COMMENT_FILE="$STUB/missing.md" GH_NO_COMMENTS=1
run_prev "no comment-file reads it through the API"   "$H1"

# covers: merge-gate asks whether the verdict on the PR holds for this head.
HEAD_A=$(printf 'a%.0s' $(seq 40)) HEAD_B=$(printf 'b%.0s' $(seq 40))
NOW=$(printf '{"files":[{"filename":"src/a.ts","patch":"+x"}]}' | hash_of)
covers() {  # covers NAME WANT COMMENT [VAR=value ...]: WANT is head, no or fail
  local name="$1" want="$2" body="$3" got; shift 3
  got=$(env PATH="$STUB:$PATH" REPO=o/r BASE_REF=main HEAD_SHA="$HEAD_A" NUMBER=1 COMMENT="$body" "$@" "$HERE/intent.sh" covers 2>/dev/null) || got=fail
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "covers: $name" "$got")"
  else bad "$(printf '%-52s -> %s (wanted %s)' "covers: $name" "${got:-<none>}" "$want")"; fi
}
# said VERDICT HASH HEAD: a comment as deps-verify writes it; an empty part is left out.
said() { printf '**deps:%s** r\n\nbody\n' "$1"; [ -z "$2" ] || printf '\n<!-- deps-intent: %s -->\n' "$2"; [ -z "$3" ] || printf '\n<!-- deps-head: %s -->\n' "$3"; }
covers "the commit the comment judged"       head "$(said verified '' "$HEAD_A")"
covers "an older commit"                     no   "$(said verified '' "$HEAD_B")"
covers "a rebase of the same diff"           head "$(said verified "$NOW" "$HEAD_B")"
covers "an older commit with another diff"   no   "$(said verified "$H1" "$HEAD_B")"
covers "a comment from before the head line" head "$(said verified "$NOW" '')"
covers "a comment with neither"              no   "$(said verified '' '')"
covers "this commit, judged needs-manual"    no   "$(said needs-manual "$NOW" "$HEAD_A")"
covers "the job's verdict is the first one"  no   "$(said needs-manual "$NOW" "$HEAD_A" | sed 's/^body$/**deps:verified** x/')"
covers "the job's commit is the last one"    no   "$(said verified '' "$HEAD_A"; printf '<!-- deps-head: %s -->' "$HEAD_B")"
covers "a pushed round, not judged yet"      no   "**Fix round pushed.** The new head is verified next."
covers "another bot's comment"               no   "$(said verified '' "$HEAD_A")" STUB_LOGIN='other[bot]'
covers "a comment that cannot be read"       fail "$(said verified '' "$HEAD_A")" GH_NO_COMMENTS=1
covers "a diff that cannot be read"          fail "$(said verified "$NOW" '')" GH_NO_COMPARE=1


# The update kind, from labels first and a Dependabot title otherwise. Nothing
# merges on `unknown`, so a doubt must land there, never on minor or patch.
kind() {
  local name="$1" want="$2" got; shift 2
  got="$(env -i PATH="$PATH" LABELS='[]' TITLE='' "$@" "$HERE/intent.sh" kind)"
  if [ "$got" = "$want" ]; then ok "$(printf '%-52s -> %s' "$name" "$got")"
  else bad "$(printf '%-52s -> %s (wanted %s)' "$name" "$got" "$want")"; fi
}
kind "deps:major wins over everything"          major    'LABELS=["deps:minor","deps:major"]'
kind "deps:lockfile"                            lockfile 'LABELS=["deps:lockfile"]'
kind "the lock file maintenance title"          lockfile TITLE='chore(deps): Lock file maintenance'
kind "deps:minor beside deps:patch is minor"    minor    'LABELS=["deps:patch","deps:minor"]'
kind "deps:patch"                               patch    'LABELS=["deps:patch"]'
kind "Dependabot patch title"                   patch    TITLE='Bump lodash from 4.17.20 to 4.17.21'
kind "Dependabot minor title"                   minor    TITLE='Bump the npm group with 2 updates from 1.2.3 to 1.3.0'
kind "Dependabot major title, with a v prefix"  major    TITLE='Bump actions/checkout from v4 to v5'
kind "Dependabot title in a directory"          minor    TITLE='Bump react from 19.0.0 to 19.1.0 in /web'
kind "no labels and no versions"                unknown  TITLE='Update dependencies'
kind "a Renovate title without a kind label"    unknown  TITLE='chore(deps): update x to v1.3.0'

echo
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
