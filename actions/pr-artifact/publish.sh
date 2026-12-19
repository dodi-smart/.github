#!/usr/bin/env bash
# Publish one file as a pull request artifact, upserted by name, bound to the
# head commit. An artifact is a view: a failed publish never fails the job, it
# says why, and the caller's sticky comment carries the summary either way.
#
# How the endpoint behaves, measured rather than read:
#   - PUT by name appends a version. It matches only artifacts this token's
#     identity published; a PUT on a name someone else owns makes a second
#     artifact. So one identity publishes each name, and no gate reads one.
#   - Every PUT carries commit_oid. Without it the version is unbound, and a
#     PATCH without it drops the binding, so this never PATCHes. A push leaves
#     the old versions marked outdated, which is the point.
#   - The body limit is 16,776,000 bytes; above it the PUT is a 422. Large
#     writes sometimes answer 503, and the API rate limit answers 429: both
#     are retried with backoff. Nothing else is.
#   - The list endpoint returns every body, so it is never called. The URL is
#     built from the number the PUT returns.
#   - The org App's token publishes HTML and Markdown but cannot attach media,
#     so an image in an HTML artifact is a data: URI.
#
# env: GH_TOKEN, REPO (owner/repo), PR, NAME, FILE, COMMIT (the head sha),
#      TYPE (embedded_html | generic; empty: .html/.htm is embedded_html, the
#      rest generic), RETRIES (default 3), BACKOFF (first wait in seconds,
#      default 5, doubled per retry), MAX_BYTES (default 16776000),
#      GITHUB_SERVER_URL.
# Writes published, number, url and why to $GITHUB_OUTPUT. Always exits 0.
set -uo pipefail

API_VERSION='2026-03-10'
: "${GITHUB_OUTPUT:=/dev/null}"
out() { printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; }
finish() { # published number url why
  out published "$1"; out number "$2"; out url "$3"; out why "$4"
  if [ "$1" = true ]; then
    echo "artifact ${NAME:-?} published: $3"
  else
    echo "::warning title=Artifact not published::${NAME:-?}: $4"
  fi
  exit 0
}
fail() { finish false '' '' "$1"; }

name="${NAME:-}"; file="${FILE:-}"; commit="${COMMIT:-}"; type="${TYPE:-}"
retries="${RETRIES:-3}"; wait="${BACKOFF:-5}"; max="${MAX_BYTES:-16776000}"

[ -n "${GH_TOKEN:-}" ] || fail 'no token: the org App is not configured, or it could not mint one'
[ -n "${REPO:-}" ] && [ -n "${PR:-}" ] || fail 'no repository or pull request number'
[[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || fail "the name '$name' is not letters, digits, dot, dash or underscore"
# A version without a commit is unbound and never shows as outdated.
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail 'no head commit: every version is bound to one'
[ -s "$file" ] || fail "the file '$file' is missing or empty"
if [ -z "$type" ]; then
  case "$file" in *.html|*.htm) type=embedded_html ;; *) type=generic ;; esac
fi
case "$type" in embedded_html|generic) ;; *) fail "the type '$type' is neither embedded_html nor generic" ;; esac
size=$(wc -c < "$file" | tr -d ' ')
[ "$size" -le "$max" ] || fail "the file is $size bytes, over the $max-byte limit"

try=0
while :; do
  try=$((try + 1))
  # stderr joins stdout: on success it is the number alone, on failure the
  # message that carries the HTTP code.
  if res=$(gh api -X PUT -H "X-GitHub-Api-Version: $API_VERSION" \
        "/repos/$REPO/pulls/$PR/artifacts/$name" \
        -f type="$type" -F body=@"$file" -f commit_oid="$commit" --jq '.number' 2>&1); then
    [[ "$res" =~ ^[0-9]+$ ]] || fail "the PUT answered without an artifact number"
    finish true "$res" "${GITHUB_SERVER_URL:-https://github.com}/$REPO/pull/$PR/artifacts/$res" ''
  fi
  code=$(grep -oE 'HTTP [0-9]{3}' <<<"$res" | tail -n 1 | cut -d' ' -f2)
  msg=$(tr '\n' ' ' <<<"$res" | cut -c1-200)
  case "$code" in
    5[0-9][0-9]|429)
      if [ "$try" -le "$retries" ]; then
        echo "artifact $name: HTTP $code, retry $try of $retries in ${wait}s"
        sleep "$wait"; wait=$((wait * 2)); continue
      fi
      fail "HTTP $code after $retries retries: $msg" ;;
    422) fail "HTTP 422, the body was refused (size or format): $msg" ;;
    403) fail "HTTP 403: the token needs pull-requests: write" ;;
    404) fail "HTTP 404: no such pull request, or artifacts are not enabled for this repository" ;;
    *)   fail "${code:+HTTP $code: }$msg" ;;
  esac
done
