#!/usr/bin/env bash
# Assert every row of the level table, the declared level, and that `elevated`
# never drops below pr-review's own rule. `gh` is a stub for the `run` cases.
# The stub's body is single-quoted on purpose, and `ok` never fails.
# shellcheck disable=SC2016,SC2015
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/level.sh"
ROOT="$HERE/../.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-level-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export RUNNER_TEMP="$WORK"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }

# The action's defaults, read from action.yml so the tests run what ships.
default() { yq -r ".inputs.\"$1\".default" "$HERE/action.yml"; }
SENS=$("$SCRIPT" sensitive-default); MIGR=$(default migration-paths); DOCSP=$(default docs-paths)
LANESP=$(default lane-branches)

# level NAME WANT_LEVEL WANT_ELEVATED [VAR=VALUE...]: decide with the defaults,
# a human author, a complete list, and nothing else unless given.
level() {
  local name="$1" want="$2" wantel="$3"; shift 3
  : > "$WORK/out"
  env -i PATH="$PATH" GITHUB_OUTPUT="$WORK/out" SENSITIVE="$SENS" MIGRATIONS="$MIGR" DOCS="$DOCSP" \
    LANES="$LANESP" SMALL=150 LARGE=800 COMPLETE=true AUTHOR_KIND=human LABELS='[]' FILES='src/app.ts' \
    "$@" "$SCRIPT" decide > /dev/null 2>&1
  local got el
  got=$(sed -n 's/^level=//p' "$WORK/out"); el=$(sed -n 's/^elevated=//p' "$WORK/out")
  if [ "$got/$el" = "$want/$wantel" ]; then ok "$name"; else bad "$name" "got $got/$el, wanted $want/$wantel; $(sed -n 's/^reasons=//p' "$WORK/out")"; fi
}
reasons() { sed -n 's/^reasons=//p' "$WORK/out"; }

LOW=(RISK=Low EFFORT=Low LINES=40)

echo "L0"
level "docs only"                                     L0 false FILES=$'README.md\ndocs/guide/x.png'
level "docs only, even with a sensitive name"         L0 false FILES='docs/auth.md' RISK=High
level "docs only needs the whole list"                L2 false FILES='README.md' COMPLETE=false
level "a dependency bot's PR"                         L0 false AUTHOR_KIND=dependency FILES='package.json' LINES=4000
level "an automation back-merge"                      L0 false AUTHOR_KIND=automation HEAD_REF=chore/backmerge-v1.2.3 LINES=5000
level "an automation standards sync"                  L0 false AUTHOR_KIND=automation HEAD_REF=chore/standards-sync
level "an automation mirror sync"                     L0 false AUTHOR_KIND=automation HEAD_REF=chore/mirror-sync
level "a person on a lane branch is no lane"          L2 false HEAD_REF=chore/backmerge-v1
level "the agent on a lane branch is no lane"         L2 false AUTHOR_KIND=agent HEAD_REF=chore/standards-sync
level "an automation PR off the lanes is no lane"     L2 false AUTHOR_KIND=automation HEAD_REF=chore/backmerges
level "Chore type"                                    L0 false TYPE=Chore LINES=500
level "a Chore whose files were not read in full"     L2 false TYPE=Chore LINES=500 COMPLETE=false

echo "L3"
level "Risk High"                                     L3 true  RISK=High EFFORT=Low LINES=10
level "Risk Critical"                                 L3 true  RISK=Critical
level "Effort High"                                   L3 true  EFFORT=High RISK=Low
level "a sensitive path"                              L3 true  "${LOW[@]}" FILES='src/auth/login.ts'
level "a sensitive path, any case"                    L3 true  "${LOW[@]}" FILES='src/OAuthClient.kt'
level "a sec: label"                                  L3 true  "${LOW[@]}" LABELS='["area:api","sec:review"]'
level "a migration with sensitive-paths narrowed"     L3 true  "${LOW[@]}" SENSITIVE='nothing-matches' FILES='supabase/migrations/1_x.sql'
level "a migrations directory anywhere"               L3 true  "${LOW[@]}" SENSITIVE='nothing-matches' FILES='db/migration/V1__x.sql'
level "over 800 lines"                                L3 true  RISK=Low EFFORT=Low LINES=801
level "800 lines is not over"                         L2 false RISK=Low EFFORT=Low LINES=800
level "a Chore that touches a sensitive path"         L3 true  TYPE=Chore FILES='infra/Dockerfile'
level "a sensitive path wins over a low issue"        L3 true  "${LOW[@]}" FILES=$'README.md\nsrc/billing/x.ts'
grep -q 'sensitive path src/billing/x.ts' <(reasons) && ok "the reason names the file" || bad "the reason names the file" "$(reasons)"
level "every L3 reason is listed"                     L3 true  RISK=High EFFORT=High LABELS='["sec:x"]' LINES=900
[ "$(reasons)" = 'Risk High; Effort High; sec: label; 900 changed lines, over 800' ] && ok "in order" || bad "in order" "$(reasons)"

echo "L1 and L2"
level "Risk Low, Effort Low, small"                   L1 false "${LOW[@]}"
level "149 lines is under the threshold"              L1 false RISK=Low EFFORT=Low LINES=149
level "150 lines is not"                              L2 false RISK=Low EFFORT=Low LINES=150
level "Risk unset"                                    L2 false EFFORT=Low LINES=10
level "Effort Medium"                                 L2 false RISK=Low EFFORT=Medium LINES=10
level "Risk Medium"                                   L2 false RISK=Medium EFFORT=Low LINES=10
level "line count unknown"                            L2 false RISK=Low EFFORT=Low
level "file list cut off"                             L2 false "${LOW[@]}" COMPLETE=false
level "nothing known at all"                          L2 false
[ "$(reasons)" = 'Risk unset; Effort unset; changed lines unknown' ] && ok "L2 says why it is not L1" || bad "L2 says why it is not L1" "$(reasons)"

echo "declared"
level "the description raises L1 to L3"               L3 true  "${LOW[@]}" BODY=$'## Level\n\nL3\n'
level "the description raises L0 to L2"               L2 false TYPE=Chore BODY=$'## Level\nL2 because it reaches the API\n'
level "a lower declared level is ignored"             L3 true  RISK=High BODY=$'## Level\nL1'
grep -q 'declares L1, below the computed L3' <(reasons) && ok "and says so" || bad "and says so" "$(reasons)"
level "a Level: line works anywhere"                  L2 false "${LOW[@]}" BODY=$'Why\n\nLevel: L2\n'
level "the template's hint declares nothing"          L1 false "${LOW[@]}" BODY=$'## Level\n\n<!-- L0 docs, L1 light, L2, L3\n  deep -->\n\n## How to review\nL3 here is not under Level\n'
level "a token inside a word is no level"             L1 false "${LOW[@]}" BODY=$'## Level\nXL3 HL2\n'
level "a lane PR can be raised too"                   L3 true  AUTHOR_KIND=dependency BODY=$'## Level\nL3'

echo "elevated agrees with pr-review"
level "a lane PR on a sensitive path stays L0, review elevated" L0 true AUTHOR_KIND=automation HEAD_REF=chore/standards-sync FILES='.github/workflows/deploy.yml'
level "a dependency PR with a sec: label stays L0, review elevated" L0 true AUTHOR_KIND=dependency LABELS='["sec:cve"]'

# The rule pr-review's gate applied before it took `elevated` from here: what
# it called elevated must still be, for every file list a person's PR can have.
pr_review_elevated() {
  local files="$1" labels="$2" pattern el=false
  pattern=$(printf '%s' "$SENS" | tr -d '[:space:]')
  if printf '%s\n' "$files" | grep -qiE "$pattern"; then el=true; fi
  if printf '%s' "$labels" | grep -q '"sec:'; then el=true; fi
  echo "$el"
}
agree=true
for files in 'src/app.ts' 'src/auth/x.ts' 'lib/Session.kt' 'supabase/migrations/1.sql' 'ios/Keychain/TokenStore.swift' \
             'deploy/x.yaml' 'docs/x.md' 'web/middleware.ts' 'package.json' $'a.ts\nb/Dockerfile'; do
  for labels in '[]' '["sec:x"]' '["area:sec"]'; do
    want=$(pr_review_elevated "$files" "$labels")
    : > "$WORK/out"
    env -i PATH="$PATH" GITHUB_OUTPUT="$WORK/out" SENSITIVE="$SENS" MIGRATIONS="$MIGR" DOCS="$DOCSP" LANES="$LANESP" \
      COMPLETE=true AUTHOR_KIND=human LABELS="$labels" FILES="$files" RISK=Low EFFORT=Low LINES=10 "$SCRIPT" decide >/dev/null 2>&1
    got=$(sed -n 's/^elevated=//p' "$WORK/out")
    # docs only is never reviewed by pr-review, so it has nothing to agree with.
    case "$files" in docs/*) continue ;; esac
    if [ "$want" = true ] && [ "$got" != true ]; then agree=false; bad "pr-review elevates [$files] $labels" "pr-level says $got"; fi
  done
done
[ "$agree" = false ] || ok "pr-review's elevated is always elevated here"

rr_default=$(yq -r '.on.workflow_call.inputs."sensitive-paths".default' "$ROOT/.github/workflows/pr-review.yml")
[ "$(printf '%s' "$rr_default" | tr -d '[:space:]')" = "$SENS" ] && ok "sensitive-paths default is pr-review's, whitespace aside" \
  || bad "sensitive-paths default is pr-review's" "they differ"

echo "declared parser"
got=$(printf '## Level\n<!-- pick one: L0 L1 L2 L3 -->\nL2\n' | "$SCRIPT" declared)
[ "$got" = L2 ] && ok "a one-line comment is dropped" || bad "a one-line comment is dropped" "$got"
got=$(printf '## What changed\nL3 talk\n## Level\n\n' | "$SCRIPT" declared)
[ -z "$got" ] && ok "only the Level section counts" || bad "only the Level section counts" "$got"
got=$(printf '### level\n- L1\n' | "$SCRIPT" declared)
[ "$got" = L1 ] && ok "any heading depth and case" || bad "any heading depth and case" "$got"

echo "run"
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$STUB_CALLS"
case "$*" in
  *graphql*) printf '%s' "${STUB_FIELDS:-{\}}" ;;
  *"/pulls/7"*) jq -n '{number: 7, body: "Closes #12\n\n## Level\nL2", additions: 30, deletions: 5,
                        labels: [{name: "area:web"}], user: {login: "someone"}, head: {ref: "feat/x"}}' ;;
  *) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"
printf 'src/app.ts\n' > "$WORK/files"

# runit EVENT_JSON [VAR=VALUE...]
runit() {
  local event="$1"; shift
  : > "$WORK/out"; : > "$WORK/calls"; printf '%s' "$event" > "$WORK/event.json"
  env -i PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK" STUB_CALLS="$WORK/calls" GITHUB_OUTPUT="$WORK/out" \
    GITHUB_EVENT_PATH="$WORK/event.json" REPO=o/r NUMBER=7 FILES_PATH="$WORK/files" COMPLETE=true \
    SENSITIVE="$SENS" MIGRATIONS="$MIGR" DOCS="$DOCSP" LANES="$LANESP" SMALL=150 LARGE=800 \
    "$@" "$SCRIPT" run > /dev/null 2>&1
}
got() { sed -n "s/^$1=//p" "$WORK/out"; }

runit '{"issue":{"number":7}}' STUB_FIELDS='{"fields":{"Risk":"Low","Effort":"Low","Issue type":"Feature"}}'
[ "$(got level)/$(got computed)/$(got declared)" = L2/L1/L2 ] && ok "an issue_comment event reads the PR, the issue and the declared level" \
  || bad "an issue_comment event reads the PR" "$(got level)/$(got computed)/$(got declared): $(got reasons)"
[ "$(got issue) $(got risk) $(got effort) $(got type) $(got lines)" = '12 Low Low Feature 35' ] && ok "and outputs the facts it used" \
  || bad "and outputs the facts it used" "$(got issue) $(got risk) $(got effort) $(got type) $(got lines)"
[ -s "$(got pr-path)" ] && ok "and keeps the pull request for the next step" || bad "pr-path" "$(got pr-path)"
[ "$(grep -c "^api " "$WORK/calls")" = 2 ] && ok "in two API calls" || bad "in two API calls" "$(cat "$WORK/calls")"

runit '{"pull_request":{"number":7,"body":"no issue","additions":1,"deletions":1,"labels":[],"user":{"login":"renovate[bot]"},"head":{"ref":"renovate/x"}}}'
[ "$(got level)" = L0 ] && ok "a pull_request event is read from the payload" || bad "payload" "$(got level): $(got reasons)"
[ ! -s "$WORK/calls" ] && ok "with no API call at all" || bad "with no API call at all" "$(cat "$WORK/calls")"

runit '{"issue":{"number":7}}' RISK_IN=High
[ "$(got level)" = L3 ] && [ "$(grep -c graphql "$WORK/calls")" = 0 ] && ok "given fields win, and the issue is not read" \
  || bad "given fields win" "$(got level) $(cat "$WORK/calls")"

runit '{"issue":{"number":7}}' STUB_FIELDS=''
[ "$(got level)" = L2 ] && [ -z "$(got risk)" ] && ok "unreadable fields are unset, which is L2" || bad "unreadable fields" "$(got level) $(got risk)"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
