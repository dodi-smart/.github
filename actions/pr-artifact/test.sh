#!/usr/bin/env bash
# Assert publish.sh: one PUT with the dated API version and commit_oid, never a
# PATCH or a list; the URL from the returned number; retries with backoff on
# any 5xx and 429 only; the size, name, commit and token refusals; and exit 0 on
# every path. `gh` is a stub that answers from a queue of exit codes.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-artifact-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }

# The stub pops one answer per call from $STUB_QUEUE: `ok` prints 42, a number
# fails with that HTTP code the way gh does.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_CALLS"
answer=$(sed -n 1p "$STUB_QUEUE"); sed -i.bak 1d "$STUB_QUEUE"
case "${answer:-ok}" in
  ok) echo 42 ;;
  *)  echo "gh: something went wrong (HTTP $answer)" >&2; exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/gh"
SHA=0123456789abcdef0123456789abcdef01234567
printf '<p>hi</p>\n' > "$WORK/guide.html"
printf '# hi\n' > "$WORK/record.md"

# run QUEUE [VAR=value ...]: outputs in $WORK/out, calls in $WORK/calls, exit code in $rc.
run() {
  : > "$WORK/calls"; : > "$WORK/out"; printf '%s' "$1" | tr ' ' '\n' > "$WORK/queue"; shift
  env -i PATH="$WORK/bin:$PATH" STUB_CALLS="$WORK/calls" STUB_QUEUE="$WORK/queue" GITHUB_OUTPUT="$WORK/out" \
    GH_TOKEN=t REPO=o/r PR=7 NAME=review-guide FILE="$WORK/guide.html" COMMIT="$SHA" BACKOFF=0 \
    GITHUB_SERVER_URL=https://github.com "$@" "$HERE/publish.sh" > "$WORK/log" 2>&1
  rc=$?
}
got() { sed -n "s/^$1=//p" "$WORK/out"; }
calls() { wc -l < "$WORK/calls" | tr -d ' '; }

echo "publish"
run ok
same "published"                          "$(got published)" true
same "the number from the PUT"            "$(got number)" 42
same "the url is built from the number"   "$(got url)" https://github.com/o/r/pull/7/artifacts/42
same "one call"                           "$(calls)" 1
same "a PUT by name"                      "$(grep -c '^api -X PUT .*/repos/o/r/pulls/7/artifacts/review-guide' "$WORK/calls")" 1
same "with the dated API version"         "$(grep -c 'X-GitHub-Api-Version: 2026-03-10' "$WORK/calls")" 1
same "bound to the head commit"           "$(grep -c "commit_oid=$SHA" "$WORK/calls")" 1
same "HTML is embedded_html"              "$(grep -c 'type=embedded_html' "$WORK/calls")" 1
same "never a PATCH"                      "$(grep -c PATCH "$WORK/calls")" 0
same "exit 0"                             "$rc" 0
run ok NAME=merge-record FILE="$WORK/record.md"
same "Markdown is generic"                "$(grep -c 'type=generic' "$WORK/calls")" 1
run ok TYPE=generic
same "an explicit type wins"              "$(grep -c 'type=generic' "$WORK/calls")" 1

echo "retries"
run '503 503 ok'
same "two 503s, then published"           "$(got published)" true
same "three calls"                        "$(calls)" 3
run '429 ok'
same "a 429 is retried"                   "$(got published) $(calls)" 'true 2'
run '503 503 503 503'
same "a 503 on every try gives up"        "$(got published)" false
same "after the first try and 3 retries"  "$(calls)" 4
same "and says so"                        "$(got why | grep -c 'HTTP 503 after 3 retries')" 1
same "exit 0 still"                       "$rc" 0
run '503 503' RETRIES=1
same "RETRIES caps the retries"           "$(calls)" 2
run '422'
same "a 422 is not retried"               "$(got published) $(calls)" 'false 1'
same "and names the size or format"       "$(got why | grep -c '422')" 1
run '403'
same "a 403 names the permission"         "$(got why | grep -c 'pull-requests: write')" 1
run '500 502 ok'
same "a 500 and a 502 are retried"        "$(got published) $(calls)" 'true 3'

echo "refusals, with no call"
head -c 2048 /dev/zero > "$WORK/big.html"
run ok FILE="$WORK/big.html" MAX_BYTES=1024
same "over the size limit"                "$(got published) $(calls)" 'false 0'
same "says the size"                      "$(got why | grep -c '2048 bytes, over the 1024-byte limit')" 1
run ok COMMIT=''
same "no commit"                          "$(got published) $(calls)" 'false 0'
run ok COMMIT=abc
same "a short sha is no commit"           "$(got published) $(calls)" 'false 0'
run ok GH_TOKEN=''
same "no token"                           "$(got published) $(calls)" 'false 0'
run ok NAME='a/b'
same "a name with a slash"                "$(got published) $(calls)" 'false 0'
run ok FILE="$WORK/missing.html"
same "a missing file"                     "$(got published) $(calls)" 'false 0'
run ok TYPE=pdf
same "an unknown type"                    "$(got published) $(calls)" 'false 0'
same "exit 0 on every refusal"            "$rc" 0
run '-'
same "an answer with no number"           "$(got published)" false

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
