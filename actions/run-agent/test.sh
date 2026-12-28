#!/usr/bin/env bash
# Assert what deps-verify's fix commits depend on: run-agent forwards the git
# identity it is given, and the push and publish steps behave as documented once
# claude-code-action has replaced the identity the job configured.
#
# The steps are lifted out of the workflow and run for real, in throwaway git
# repos, so the test reads the same script production runs. `gh` is a stub that
# records its calls. The push is never reached: with no App token the step
# refuses after it has written the commit, which is the part asserted here.
#
# The bot emails are single-quoted on purpose.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/run-agent-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() {
  local name="$1"; shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

# 1. run-agent forwards the identity, and defaults to the action's own.
identity_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
root = sys.argv[1]
doc = yaml.safe_load(open(root + '/actions/run-agent/action.yml'))
ins = doc['inputs']
assert ins['bot-name']['default'] == 'claude[bot]', ins['bot-name']
assert ins['bot-id']['default'] == '41898282', ins['bot-id']
call = [s for s in doc['runs']['steps'] if 'claude-code-action@' in str(s.get('uses', ''))][0]['with']
assert call['bot_name'] == '${{ inputs.bot-name }}', call.get('bot_name')
assert call['bot_id'] == '${{ inputs.bot-id }}', call.get('bot_id')
wf = yaml.safe_load(open(root + '/.github/workflows/deps-verify.yml'))
agent = [s for s in wf['jobs']['verify']['steps'] if 'run-agent@' in str(s.get('uses', ''))][0]['with']
assert agent['bot-name'] == '${{ env.FIX_NAME }}', agent.get('bot-name')
assert agent['bot-id'] == '${{ env.FIX_ID }}', agent.get('bot-id')
env = wf['env']
assert env['FIX_EMAIL'] == '%s+%s@users.noreply.github.com' % (env['FIX_ID'], env['FIX_NAME']), env
EOF
}
expect "run-agent forwards bot-name and bot-id, defaulting to claude-code-action's own" identity_wired

# claude-code-action names a tag-mode branch claude/issue-<n>-<ts> unless given a
# prefix, so run-agent always forwards one, and its default is conventional.
prefix_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))
default = doc['inputs']['branch-prefix']['default']
assert default.endswith('/') and not default.startswith('claude'), default
call = [s for s in doc['runs']['steps'] if 'claude-code-action@' in str(s.get('uses', ''))][0]['with']
assert call['branch_prefix'] == '${{ inputs.branch-prefix }}', call.get('branch_prefix')
EOF
}
expect "run-agent forwards branch-prefix, defaulting to a conventional one, never claude/" prefix_wired

# The model comes from pick-model, never from a literal or straight from inputs.
model_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))
assert doc['inputs']['model']['default'] == '', doc['inputs']['model']
steps = doc['runs']['steps']
pick = [s for s in steps if s.get('id') == 'model'][0]
assert 'pick-model/pick.sh' in pick['run'], pick
assert steps.index(pick) == 0, 'the model step runs first'
call = [s for s in steps if 'claude-code-action@' in str(s.get('uses', ''))][0]['with']
assert '--model ${{ steps.model.outputs.model }}' in call['claude_args'], call['claude_args']
assert 'steps.model.outputs.max-turns' in call['claude_args'] and 'inputs.max-turns' not in call['claude_args'], call['claude_args']
EOF
}
expect "run-agent runs on the model and cap pick-model chose" model_wired

# The org's plugins and env reach the action, and the settings file is removed.
org_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))['runs']['steps']
call = [s for s in steps if 'claude-code-action@' in str(s.get('uses', ''))][0]['with']
assert call['plugins'] == '${{ steps.org.outputs.plugins }}', call['plugins']
assert call['plugin_marketplaces'] == '${{ steps.org.outputs.marketplaces }}', call['plugin_marketplaces']
assert call['settings'] == '${{ steps.org.outputs.settings }}', call.get('settings')
assert any('rm -f "$SETTINGS"' in str(s.get('run', '')) and 'always()' in str(s.get('if', '')) for s in steps), 'no cleanup'
EOF
}
expect "run-agent passes the org's plugins and the agent env, and removes the file after" org_wired

# A repo's own hooks never run in an agent run, and no subagent runs in the
# background. Through the flag, because the `settings` input is user settings and
# a project's value overrides those. Quoted 1: Claude Code's env takes strings.
flag_settings() {
python3 - "$ROOT" <<'EOF'
import json, shlex, sys, yaml
steps = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))['runs']['steps']
call = [s for s in steps if 'claude-code-action@' in str(s.get('uses', ''))][0]['with']
args = shlex.split(call['claude_args'].split('--allowed-tools')[0])
assert json.loads(args[args.index('--settings') + 1]) == {
    'disableAllHooks': True, 'env': {'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS': '1'}}, args
EOF
}
expect "run-agent turns the repo's hooks and background tasks off with --settings" flag_settings

# Tag mode compares an issues/labeled label to `label_trigger` (default `claude`),
# so `agent:triage` skipped itself green. One parse of both files for the wiring.
self_skip_wired() {
python3 - "$ROOT" "$WORK" <<'EOF'
import sys, yaml
root = sys.argv[1]
doc = yaml.safe_load(open(root + '/actions/run-agent/action.yml'))
steps = doc['runs']['steps']
lt = [s for s in steps if 'claude-code-action@' in str(s.get('uses', ''))][0]['with'].get('label_trigger', '')
for part in ("inputs.prompt != ''", "github.event.action == 'labeled'", 'github.event.label.name', "|| 'claude'"):
    assert part in lt, (part, lt)
assert doc['inputs']['fail-on-self-skip']['default'] == 'false', doc['inputs'].get('fail-on-self-skip')
fail = steps[-1]
assert "inputs.fail-on-self-skip == 'true'" in fail['if'] and 'steps.outcome.outputs.self-skipped' in fail['if'], fail
assert 'exit 1' in fail['run'], fail
jobs = yaml.safe_load(open(root + '/.github/workflows/issue-triage.yml'))['jobs']
agent = [s for s in jobs['triage']['steps'] if 'run-agent@' in str(s.get('uses', ''))][0]['with']
assert agent.get('fail-on-self-skip') == 'true', agent.get('fail-on-self-skip')
publish, release = jobs['publish'], jobs['release']
clear = publish['steps'][-1]
assert clear.get('name') == 'Clear the request label', 'the label is cleared last'
# Not on a cancel: the run that cancelled this one may be the one the label asked
# for. The release job clears it then, and only for a run the label started.
assert clear.get('if') == '${{ !cancelled() }}', clear.get('if')
for part in ('always()', "github.event.action == 'labeled'", "needs.publish.result != 'success'"):
    assert part in release['if'], (part, release['if'])
# Through the shared action, whose own test covers the 404 and warning paths.
for step in (clear, release['steps'][-1]):
    assert 'actions/clear-request-label@' in step.get('uses', ''), step
    assert step['with'].get('label') == 'agent:triage', step['with']
EOF
}
expect "a routed label reaches label_trigger, triage fails on a self-skip, and clears agent:triage last" self_skip_wired

# The agent's one output directory reaches the tool list, on every path. That
# the callers keep their files in it is a Self test check.
out_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))
steps = doc['runs']['steps']
ids = [s.get('id') for s in steps]
o = steps[ids.index('out')]
assert ids.index('out') < ids.index('agent'), ids
assert 'if' not in o, o.get('if')
call = steps[ids.index('agent')]['with']
assert '--allowed-tools ${{ inputs.allowed-tools }} ${{ steps.out.outputs.rules }}' in call['claude_args'], call['claude_args']
assert doc['outputs']['output-dir']['value'] == '${{ steps.out.outputs.dir }}', doc['outputs'].get('output-dir')
assert 'deprecated' in doc['inputs']['write-files']['description'].lower(), doc['inputs']['write-files']
rep = steps[ids.index('report')]
assert "steps.out.outcome == 'success'" in rep['if'], rep['if']
EOF
}
expect "run-agent allows one output directory, before the agent, with write-files only deprecated" out_wired

# 2. Lift the steps out of the workflow. The push itself is actions/push-round,
# tested there.
python3 - "$ROOT" "$WORK" <<'EOF' || { echo 'cannot read the deps-verify steps'; exit 1; }
import sys, yaml
root, work = sys.argv[1:3]
wf = yaml.safe_load(open(root + '/.github/workflows/deps-verify.yml'))
steps = {s.get('id'): s for j in ('verify', 'publish') for s in wf['jobs'][j]['steps'] if s.get('id')}
fix = wf['env']
for sid in ('verdict', 'publish', 'actor'):
    open('%s/%s.sh' % (work, sid), 'w').write(steps[sid]['run'])
ra = {s.get('id'): s for s in yaml.safe_load(open(root + '/actions/run-agent/action.yml'))['runs']['steps']}
for sid in ('outcome', 'validate', 'report', 'out'):
    open('%s/%s.sh' % (work, sid), 'w').write(ra[sid]['run'])
open(work + '/fix.env', 'w').write('FIX_NAME=%r\nFIX_EMAIL=%r\n' % (fix['FIX_NAME'], fix['FIX_EMAIL']))
push = steps['push']['with']
assert push['author-email'] == '${{ env.FIX_EMAIL }}' and push['trailer-key'] == 'Deps-Verify-Round', push
assert 'deps-verify' not in push.get('refuse-paths', ''), push
EOF
# shellcheck disable=SC1091
. "$WORK/fix.env"

# A repo with Renovate's commit on a branch, for the actor step below.
repo() {
  local r="$WORK/r"
  rm -rf "$r" "$WORK/origin.git"
  git init -q --bare -b main "$WORK/origin.git"
  git clone -q "$WORK/origin.git" "$r" 2>/dev/null
  git -C "$r" config user.name t; git -C "$r" config user.email t@example.com
  git -C "$r" commit -q --allow-empty -m init
  git -C "$r" push -q origin main
  git -C "$r" checkout -q -b renovate/x
  echo '{"x":"2"}' > "$r/package.json"
  git -C "$r" add -A
  git -C "$r" -c user.name=renovate -c user.email=renovate@example.com commit -q -m 'chore(deps): bump x'
}
# fix_round: a round as push-round writes it.
fix_round() {
  echo "$RANDOM" > "$WORK/r/a.ts"; git -C "$WORK/r" add -A
  git -C "$WORK/r" -c user.name="$FIX_NAME" -c user.email="$FIX_EMAIL" commit -q -m 'fix: adapt' -m 'Deps-Verify-Round: 1'
}

# The comment goes up between the verdict and its label: the label starts the
# merge gate, which reads the comment. pub.sh runs the two scripts as the job does.
order=$(python3 - "$ROOT" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1] + '/.github/workflows/deps-verify.yml'))['jobs']['publish']['steps']
at = {s['id']: n for n, s in enumerate(steps) if s.get('id') in ('verdict', 'publish')}
at['comment'] = [n for n, s in enumerate(steps) if (s.get('with') or {}).get('key') == 'deps-verify'][0]
print(' '.join(sorted(at, key=at.get)))
EOF
)
expect "the comment is written before the label" test "$order" = "verdict comment publish"
cat > "$WORK/pub.sh" <<'EOF'
bash "$WORK/verdict.sh" || exit 1
label=$(sed -n 's/^label=//p' "$GITHUB_OUTPUT")
[ -z "$label" ] || label="$label" bash "$WORK/publish.sh"
EOF

# 7. Publish. `gh` is a stub: it records the call and answers the events read.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_CALLS"
case "$*" in
  *"/events"*)  [ -n "${STUB_SETTER:-}" ] && echo "$STUB_SETTER" ;;
esac
exit 0
EOF
chmod +x "$WORK/bin/gh"

HEAD=$(printf 'a%.0s' $(seq 40))
# publish VERDICT: no report files exist unless REPORT is set. STUB_SETTER
# names who last applied needs-manual.
publish() {
  : > "$WORK/calls"; : > "$WORK/out"; rm -f "$WORK/deps-verdict.json" "$WORK/deps-verdict.md"
  if [ -n "${REPORT:-}" ]; then
    echo "{\"verdict\": \"$REPORT\", \"reason\": \"r\"}" > "$WORK/deps-verdict.json"; echo body > "$WORK/deps-verdict.md"
  fi
  ( cd "$WORK" && env -i PATH="$WORK/bin:$PATH" HOME="$WORK" GH_TOKEN=t STUB_CALLS="$WORK/calls" \
      STUB_SETTER="${STUB_SETTER:-}" PR_AUTHOR='renovate[bot]' \
      REPO=o/r PR=7 VERDICT="$1" INTENT='' ROUNDS="${ROUNDS_IS-0}" REFUSED='' REPORT_SOURCE=agent AGENT_SKIPPED='' \
      JSON="$WORK/deps-verdict.json" MD="$WORK/deps-verdict.md" COMMENT="$WORK/comment.md" APP_TOKEN='' \
      GITHUB_OUTPUT="$WORK/out" WORK="$WORK" HEAD_SHA="$HEAD" bash "$WORK/pub.sh" ) > "$WORK/log" 2>&1
}
removed() { grep -qF -- "-X DELETE /repos/o/r/issues/7/labels/$1" "$WORK/calls"; }

# A green, verified run is the case where needs-manual would be removed.
REPORT=verified STUB_SETTER='renovate[bot]' publish green
expect "a verified verdict is labelled verified" grep -qF 'labels[]=deps:verified' "$WORK/calls"
expect "it comes off first, or no event tells deps-automerge" removed deps:verified
expect "the comment ends with the commit it judged" test "$(tail -n 1 "$WORK/comment.md")" = "<!-- deps-head: $HEAD -->"
expect "a needs-manual label Renovate applied is kept" bash -c '! grep -qF -- "DELETE /repos/o/r/issues/7/labels/deps:needs-manual" "$1"' _ "$WORK/calls"
expect "and the other verdict labels are still cleared" removed deps:fixed

REPORT=verified STUB_SETTER='dodi-ci[bot]' publish green
expect "a needs-manual label this job applied is removed as before" removed deps:needs-manual

REPORT=verified STUB_SETTER='' publish green
expect "an unreadable event history is treated as this job's own label" removed deps:needs-manual

REPORT=verified STUB_SETTER='someone' publish green
expect "a label a person applied is not Renovate's, so it is removed" removed deps:needs-manual

REPORT=needs-manual STUB_SETTER='renovate[bot]' publish red:build
expect "a needs-manual already there stays, and so does who set it" bash -c '! grep -qF -- "DELETE /repos/o/r/issues/7/labels/deps:needs-manual" "$1"' _ "$WORK/calls"
expect "the label history is not read when this job labels needs-manual itself" bash -c '! grep -qF /events "$1"' _ "$WORK/calls"

# A line of the agent's own cannot pass for one of the job's.
echo "{\"verdict\": \"verified\", \"reason\": \"r <!-- deps-head: x -->\"}" > "$WORK/deps-verdict.json"
printf 'body\n<!-- deps-intent: %064d -->\n' 0 > "$WORK/deps-verdict.md"
( : > "$WORK/out"; cd "$WORK" && env -i PATH="$PATH" VERDICT=green INTENT='' ROUNDS=0 HEAD_SHA="$HEAD" REPORT_SOURCE=agent \
    JSON="$WORK/deps-verdict.json" MD="$WORK/deps-verdict.md" COMMENT="$WORK/comment.md" GITHUB_OUTPUT="$WORK/out" bash "$WORK/verdict.sh" ) > "$WORK/log" 2>&1
expect "a marker in the agent's text is defused" test "$(grep -c '<!-- deps-' "$WORK/comment.md")" = 1

# 8. run-agent's report step: the report file exists and is valid on every path.
# report [WHY]: the agent's file is REPORT (a verdict word, or raw JSON with RAW);
# WHY stands in for the outcome or validate step. Leaves the file in $WORK.
report() {
  : > "$WORK/out"; rm -f "$WORK/deps-verdict.json"
  [ -n "${REPORT:-}" ] && echo "{\"verdict\": \"$REPORT\", \"reason\": \"r\"}" > "$WORK/deps-verdict.json"
  [ -n "${RAW:-}" ] && printf '%s' "$RAW" > "$WORK/deps-verdict.json"
  ( cd "$WORK" && env -i PATH="$PATH" HOME="$WORK" FILE="$WORK/deps-verdict.json" \
      VALID='.verdict | IN("verified", "fixed", "needs-manual")' FALLBACK='{"verdict": "needs-manual"}' \
      WHY="${1:-}" TURNS="${TURNS:-}" DENIED="${DENIED:-}" GITHUB_OUTPUT="$WORK/out" bash "$WORK/report.sh" ) > "$WORK/log" 2>&1
}
field() { jq -r ".$1" "$WORK/deps-verdict.json"; }

REPORT=verified report
expect "a valid report is the agent's" grep -qx 'source=agent' "$WORK/out"
expect "and is left as written" test "$(field reason)" = r
report 'The agent reached its turn cap after 41 turns.'
expect "a missing report becomes the fallback" test "$(field verdict)" = needs-manual
expect "with the reason as why" test "$(field why)" = 'The agent reached its turn cap after 41 turns.'
expect "and says it is the fallback" grep -qx 'source=fallback' "$WORK/out"
REPORT=bogus report
expect "an invalid verdict word is replaced" test "$(field verdict)" = needs-manual
RAW='not json' TURNS=12 report
expect "unreadable JSON is replaced, naming the turns" grep -q 'finished after 12 turn(s) without writing a valid deps-verdict.json' <(field why)
TURNS=11 DENIED='Write /x/_temp/deps-verdict.json' report
expect "a missing report names the writes Claude Code refused" test "$(field why)" = 'The agent finished after 11 turn(s) without writing a valid deps-verdict.json. Claude Code refused: Write /x/_temp/deps-verdict.json.'
REPORT=verified DENIED='Write /x/other.md' report
expect "a refusal beside a valid report changes nothing" grep -qx 'source=agent' "$WORK/out"

# 8a. Gate files push-round held back: shown as a suggested patch, and only a
# red build makes the PR needs-manual. A round that pushed sets no label.
printf -- '--- a/biome.json\n+++ b/biome.json\n@@ -1 +1 @@\n-{"a":1}\n+{"a":2}\n' > "$WORK/held.patch"
pub_held() {  # pub_held VERDICT AGENT PUSHED
  : > "$WORK/calls"; : > "$WORK/out"
  echo "{\"verdict\": \"$2\", \"reason\": \"r\"}" > "$WORK/deps-verdict.json"; echo body > "$WORK/deps-verdict.md"
  ( cd "$WORK" && env -i PATH="$WORK/bin:$PATH" HOME="$WORK" GH_TOKEN=t STUB_CALLS="$WORK/calls" PR_AUTHOR='renovate[bot]' \
      REPO=o/r PR=7 VERDICT="$1" INTENT='h' ROUNDS=0 REFUSED="${PUB_REFUSED:-}" REPORT_SOURCE=agent AGENT_SKIPPED='' \
      PUSHED="$3" HELD=biome.json HELD_PATCH="$WORK/held.patch" \
      JSON="$WORK/deps-verdict.json" MD="$WORK/deps-verdict.md" COMMENT="$WORK/comment.md" APP_TOKEN='' \
      GITHUB_OUTPUT="$WORK/out" WORK="$WORK" HEAD_SHA="$HEAD" bash "$WORK/pub.sh" ) > "$WORK/log" 2>&1
}
pub_held green fixed ''
expect "held: a green build whose only fix was held is verified, not needs-manual" grep -qF 'labels[]=deps:verified' "$WORK/calls"
expect "held: the comment carries the patch between its markers" \
  bash -c 'grep -qx "<!-- deps-verify:held -->" "$1" && grep -qxF "+{\"a\":2}" "$1" && grep -qx "<!-- /deps-verify:held -->" "$1"' _ "$WORK/comment.md"
pub_held red:build fixed ''
expect "held: a build still red without it is needs-manual" grep -qF 'labels[]=deps:needs-manual' "$WORK/calls"
PUB_REFUSED='the branch moved since checkout' pub_held green fixed ''
expect "held: but a round whose push was refused never reached the branch: needs-manual" grep -qF 'labels[]=deps:needs-manual' "$WORK/calls"
pub_held red:build fixed true
expect "held: a round that pushed sets no label" bash -c '! grep -q labels "$1"' _ "$WORK/calls"
expect "held: but shows the held patch at once" grep -qxF '+{"a":2}' "$WORK/comment.md"
expect "held: with no intent hash and no commit, so the next run is not skipped" bash -c '! grep -qE "deps-(intent|head)" "$1"' _ "$WORK/comment.md"

# 8b. Publish words what run-agent wrote, and fails only on a real failure.
printf '{"verdict":"needs-manual","why":"claude-code-action refuses to run while x.yml differs"}' > "$WORK/mismatch.json"
pub_fallback() {
  : > "$WORK/calls"; : > "$WORK/out"; rm -f "$WORK/deps-verdict.md"; cp "$WORK/mismatch.json" "$WORK/deps-verdict.json"
  ( cd "$WORK" && env -i PATH="$WORK/bin:$PATH" HOME="$WORK" GH_TOKEN=t STUB_CALLS="$WORK/calls" PR_AUTHOR='renovate[bot]' \
      REPO=o/r PR=7 VERDICT=green INTENT='' ROUNDS=0 REFUSED='' REPORT_SOURCE=fallback AGENT_SKIPPED="$1" \
      JSON="$WORK/deps-verdict.json" MD="$WORK/deps-verdict.md" COMMENT="$WORK/comment.md" APP_TOKEN='' \
      GITHUB_OUTPUT="$WORK/out" WORK="$WORK" HEAD_SHA="$HEAD" bash "$WORK/pub.sh" ) > "$WORK/log" 2>&1
}
pub_fallback workflow-mismatch
expect "the fallback's why is the comment's reason" grep -q 'refuses to run while x.yml' "$WORK/comment.md"
expect "with the build named, never an empty code span" grep -qF 'Build: `green`' "$WORK/comment.md"
expect "a deliberate skip does not fail the run" bash -c '! grep -q failed= "$1"' _ "$WORK/out"
pub_fallback ''
expect "any other fallback fails the run" grep -qx 'failed=true' "$WORK/out"
publish red:build
expect "no report at all is needs-manual" grep -qF 'labels[]=deps:needs-manual' "$WORK/calls"
expect "saying the agent's job left none" grep -q 'left no verdict that can be read' "$WORK/comment.md"
expect "and fails the run" grep -qx 'failed=true' "$WORK/out"

REPORT=verified ROUNDS_IS='' publish green
expect "a branch whose fix rounds are unknown is never verified" grep -qF 'labels[]=deps:needs-manual' "$WORK/calls"

# 8d. run-agent's outcome step reads what claude-code-action keeps out of the log.
# outcome OUTCOME [EXECUTION-FILE-JSON]: prints the step's outputs.
outcome() {
  : > "$WORK/out"; rm -f "$WORK/exe.json"
  [ -n "${2:-}" ] && printf '%s' "$2" > "$WORK/exe.json"
  ( cd "$WORK" && env -i PATH="$PATH" HOME="$WORK" RUNNER_TEMP="$WORK/none" OUTCOME="$1" \
      GITHUB_ACTION_PATH="$ROOT/actions/run-agent" STARTED="${STARTED:-}" STAGE=review MODEL=m ROUTE=r PR="${PR:-}" ISSUE="${ISSUE:-}" \
      EVENT="${EVENT:-issues}" ACTION="${ACTION:-labeled}" \
      EXECUTION_FILE="${2:+$WORK/exe.json}" GITHUB_OUTPUT="$WORK/out" bash "$WORK/outcome.sh" ) > "$WORK/log" 2>&1
}
out_why() { sed -n 's/^why=//p' "$WORK/out"; }
outcome failure '[{"type":"system"},{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":41}]'
expect "the turn cap is named" test "$(out_why)" = 'The agent reached its turn cap after 41 turns.'
outcome failure '[{"type":"result","subtype":"success","is_error":true,"num_turns":1,"result":"Invalid API key\nPlease run /login"}]'
expect "the hidden error text is read from the execution file" test "$(out_why)" = 'The agent stopped with an error after 1 turn(s): Invalid API key Please run /login.'
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":12,"result":"done"}]'
expect "a normal finish has no why" test -z "$(out_why)"
expect "and reports its turns" grep -qx 'turns=12' "$WORK/out"
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":3,"total_cost_usd":0.42,"result":""}]'
expect "the cost is read, an empty result text does not shift it" bash -c 'grep -qx "cost=0.42" "$1" && grep -qx "turns=3" "$1"' _ "$WORK/out"
expect "and one Agent run notice carries it" grep -q '::notice title=Agent run::.*turns=3 cost=0.42' "$WORK/log"
outcome failure '[{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":2,"errors":[{"m":"x"}]}]'
expect "structured errors do not break the step" grep -q 'error after 2 turn(s)' <(out_why)
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":0,"modelUsage":{},"result":""}]'
expect "0 turns and no model usage is a blocked prompt" test "$(out_why)" = 'The session ended before the first turn; a hook or setting blocked the prompt.'
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":"UserPromptSubmit operation blocked by hook"}]'
expect "with the text the session left, if any" grep -q 'blocked the prompt. It said: UserPromptSubmit operation blocked' <(out_why)
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":0,"modelUsage":{"m":{"inputTokens":9}},"result":"done"}]'
expect "0 turns with model usage is a normal finish" test -z "$(out_why)"
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":11,"result":"merge","permission_denials":[
  {"tool_name":"Write","tool_input":{"file_path":"/w/_temp/review-body.md","content":"s3cret"}},
  {"tool_name":"Write","tool_input":{"file_path":"/w/_temp/review-verdict.json","content":"{}"}},
  {"tool_name":"Bash","tool_input":{"command":"echo s3cret > /w/_temp/x"}}]}]'
expect "refused tool calls are named by tool and file" grep -qx 'denied=Bash, Write /w/_temp/review-body.md, Write /w/_temp/review-verdict.json' "$WORK/out"
expect "and warned about, without content or command text" bash -c 'grep -q "::warning title=Agent tool calls refused::" "$1" && ! grep -q s3cret "$1" "$2"' _ "$WORK/log" "$WORK/out"
expect "a refusal alone is not a why" test -z "$(out_why)"
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":3,"result":"ok"}]'
expect "no refusals, no warning" bash -c 'grep -qx "denied=" "$1" && ! grep -q "calls refused" "$2"' _ "$WORK/out" "$WORK/log"
outcome success
expect "no result after a success is the action skipping itself" grep -q 'skipped itself' <(out_why)
expect "which is not a run, so it writes no notice" bash -c '! grep -q "title=Agent run" "$1"' _ "$WORK/log"
expect "but says so in a warning, so the green job does not read as a run" grep -q '::warning title=Agent never ran::' "$WORK/log"
expect "and marks it for the caller" grep -qx 'self-skipped=true' "$WORK/out"
EVENT=issue_comment ACTION=edited outcome success
expect "an edited comment is refused by design, not a self-skip" bash -c '! grep -q "^self-skipped=" "$1" && ! grep -q "never ran" "$2"' _ "$WORK/out" "$WORK/log"
EVENT=issue_comment ACTION=created outcome success
expect "a new comment that skipped is one" grep -qx 'self-skipped=true' "$WORK/out"
STARTED=$(( $(date +%s) - 7 )) outcome failure
expect "no result after a failure says the action failed first" grep -q 'failed before the agent produced a result' <(out_why)
expect "a failure is not a self-skip" bash -c '! grep -q "^self-skipped=" "$1"' _ "$WORK/out"
expect "and is still a run: counted unpriced, timed by the step's clock" \
  grep -Eq '::notice title=Agent run::stage=review model=m turns=\? cost=\? priced=none wall=(7|8) \(r\)$' "$WORK/log"
expect "with cost ? and priced none in the outputs" bash -c 'grep -qx "cost=?" "$1" && grep -qx "priced=none" "$1"' _ "$WORK/out"

# 8d0. The cost comes from the tokens and actions/pick-model/prices.tsv, not from
# what the CLI reported, so every run is priced from one list.
usage='"modelUsage":{"claude-opus-5-5":{"inputTokens":40,"outputTokens":9000,"cacheReadInputTokens":900000,"cacheCreationInputTokens":60000},"claude-haiku-5-5[1m]":{"inputTokens":2000,"outputTokens":300}}'
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":14,"duration_ms":312400,"total_cost_usd":0.57,'"$usage"',"result":"ok"}]'
expect "tokens times the table, every model summed, a [1m] suffix ignored" grep -qx 'cost=0.66051' "$WORK/out"
expect "priced by the table, timed by the session" bash -c 'grep -qx "priced=table" "$1" && grep -qx "wall=312" "$1"' _ "$WORK/out"
expect "the notice carries cost, priced and wall" grep -q '::notice title=Agent run::stage=review model=m turns=14 cost=0.66051 priced=table wall=312 (r)' "$WORK/log"
expect "and notice.jq, the reader the factory's breakers use, reads it back" \
  test "$(sed -n 's/^::notice title=Agent run:://p' "$WORK/log" | jq -Rc -f "$HERE/notice.jq")" = '{"cost":0.66051,"issue":null,"pr":null}'
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":2,"total_cost_usd":0.42,"modelUsage":{"claude-sonnet-4-5-20250929":{"outputTokens":100000},"claude-new-9":{"inputTokens":9}},"result":"ok"}]'
expect "a model with no row falls back to the reported cost" bash -c 'grep -qx "cost=0.42" "$1" && grep -qx "priced=reported" "$1"' _ "$WORK/out"
expect "and warns, naming the model and the table" grep -q '::warning title=Model not in the price table::claude-new-9 has no row in actions/pick-model/prices.tsv' "$WORK/log"
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":2,"modelUsage":{"claude-new-9":{"inputTokens":9}},"result":"ok"}]'
expect "with no reported cost either, the run is unpriced, not free" bash -c 'grep -qx "cost=?" "$1" && grep -qx "priced=none" "$1" && grep -q "cost=? priced=none" "$2"' _ "$WORK/out" "$WORK/log"
outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":0,"modelUsage":{},"result":""}]'
expect "a session that reached no model cost nothing" bash -c 'grep -qx "cost=0" "$1" && grep -qx "priced=table" "$1"' _ "$WORK/out"
PR=42 outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":1,"total_cost_usd":0.1,"result":"ok"}]'
expect "a run on a PR names it, before the rule" grep -q 'wall=? pr=42 (r)$' "$WORK/log"
ISSUE=7 outcome failure
expect "a run on an issue names it, a resultless one too" grep -q 'cost=? priced=none wall=? issue=7 (r)$' "$WORK/log"
pr_expr() {
python3 - "$ROOT" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))['runs']['steps']
env = [s for s in steps if s.get('id') == 'outcome'][0]['env']
assert env['PR'].startswith('${{ inputs.pr || ') and env['ISSUE'].startswith('${{ inputs.issue || '), env
for want in ('github.event.pull_request.number', 'github.event.workflow_run.pull_requests[0].number',
             'github.event.issue.pull_request && github.event.issue.number'):
    assert want in env['PR'], (want, env['PR'])
assert '!github.event.issue.pull_request && github.event.issue.number' in env['ISSUE'], env['ISSUE']
PY
}
expect "the caller's pr and issue win; else the PR comes from a pull_request, a workflow_run or a PR comment, the issue from an issue alone" pr_expr
STARTED=$(( $(date +%s) - 3 )) outcome success '[{"type":"result","subtype":"success","is_error":false,"num_turns":1,"total_cost_usd":0.1,"result":"ok"}]'
expect "with no duration_ms, the wall is the step's clock" grep -Eqx 'wall=(3|4)' "$WORK/out"

# 8d1. run-agent's out step: one private agent-out under RUNNER_TEMP, wherever
# that is. A self-hosted slot keeps RUNNER_TEMP under its own work root, beside
# the workspace rather than inside it, and the rule must not care.
# outdir RUNNER_TEMP [REPORT] [WRITE_FILES]: prints the rules, exit status is
# the step's. Runs from a separate workspace, as on a runner.
outdir() {
  : > "$WORK/out"; mkdir -p "$1" "$WORK/ws"
  ( cd "$WORK/ws" && env -i PATH="$PATH" HOME="$WORK" RUNNER_TEMP="$1" REPORT="${2:-}" WRITE_FILES="${3:-}" \
      GITHUB_OUTPUT="$WORK/out" bash "$WORK/out.sh" ) > "$WORK/log" 2>&1
  local rc=$?; sed -n 's/^rules=//p' "$WORK/out"; return $rc
}
# The tool list as claude-code-action splits it: shell words.
tools() { python3 -c 'import shlex, sys; print("\n".join(shlex.split(sys.argv[1])))' "$1"; }
P="$(cd "$WORK" && pwd -P)"
rt="$P/slot/work/_temp"
rules=$(outdir "$rt")
expect "a RUNNER_TEMP outside the workspace gets one rule for agent-out" test "$rules" = "\"Edit(/$rt/agent-out/**)\""
expect "and it splits into a tool-list entry of its own" test "$(tools "Bash \"Bash(gh:*)\" Read $rules" | tail -1)" = "Edit(/$rt/agent-out/**)"
expect "the directory is the output" grep -qx "dir=$rt/agent-out" "$WORK/out"
expect "created empty, for the runner user only" bash -c '[ -d "$1" ] && [ -z "$(ls -A "$1")" ] && [ "$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1")" = 700 ]' _ "$rt/agent-out"
hosted="$P/home/runner/work/_temp"
expect "a hosted RUNNER_TEMP the same way" test "$(outdir "$hosted")" = "\"Edit(/$hosted/agent-out/**)\""
echo '{"verdict":"approve"}' > "$rt/agent-out/review-verdict.json"
outdir "$rt" > /dev/null
expect "an earlier job's report is gone" test ! -e "$rt/agent-out/review-verdict.json"
mkdir -p "$P/victim"; echo keep > "$P/victim/keep"; rm -rf "$rt/agent-out"; ln -s "$P/victim" "$rt/agent-out"
outdir "$rt" > /dev/null
expect "a planted symlink is replaced by a real directory, its target untouched" \
  bash -c '[ -d "$1" ] && [ ! -L "$1" ] && [ "$(cat "$2")" = keep ]' _ "$rt/agent-out" "$P/victim/keep"
mkdir -p "$P/real-temp"; ln -s "$P/real-temp" "$P/link-temp"
expect "a symlinked RUNNER_TEMP gets a rule for both spellings" \
  test "$(outdir "$P/link-temp")" = "\"Edit(/$P/link-temp/agent-out/**)\" \"Edit(/$P/real-temp/agent-out/**)\""
for r in "$P/link-temp/agent-out/a.json" "$P/real-temp/agent-out/a.json"; do
  outdir "$P/link-temp" "$r" > /dev/null; rc=$?
  expect "a report at ${r#"$P"/} is accepted" test "$rc" = 0
done
for r in "$rt/agent-out/a.json" "$rt/agent-out/sub/a.json"; do
  outdir "$rt" "$r" > /dev/null; rc=$?
  expect "a report at ${r#"$P"/} is accepted" test "$rc" = 0
done
for r in "$rt/a.json" "$rt/agent-settings.json" "$rt/agent-out-x/a.json" "$rt/agent-out/../agent-settings.json" \
         "$rt/agent-out/./a" "$rt/agent-out/" "$rt/agent-out" "$WORK/ws/a.json" 'review.json' \
         "$rt/agent-out/*.md" "$rt/agent-out/a)b" "$rt/agent-out/a\"b" "$rt/agent-out/[ab]"; do
  outdir "$rt" "$r" > /dev/null; rc=$?
  expect "a report at ${r#"$P"/} is refused, and fails the step" \
    bash -c '[ "$1" != 0 ] && grep -q "Agent report path refused" "$2" && ! grep -q "^rules=" "$3"' _ "$rc" "$WORK/log" "$WORK/out"
done
outdir "$P/with space" > /dev/null; rc=$?
expect "a RUNNER_TEMP no rule can name warns and runs without one" \
  bash -c '[ "$1" = 0 ] && grep -q "::warning title=Agent output directory refused" "$2" && grep -qx "rules=" "$3"' _ "$rc" "$WORK/log" "$WORK/out"
outdir "$P/with space" "$P/with space/agent-out/a.json" > /dev/null; rc=$?
expect "but fails when a report has to be written there" \
  bash -c '[ "$1" != 0 ] && grep -q "::error title=Agent output directory refused" "$2"' _ "$rc" "$WORK/log"
rules=$(outdir "$rt" '' "$rt/x.md")
expect "write-files only warns that it is deprecated" \
  bash -c '[ "$1" = "\"Edit(/$2/agent-out/**)\"" ] && grep -q "::warning title=write-files is deprecated" "$3"' _ "$rules" "$rt" "$WORK/log"

# The report step replaces a symlink the agent left, never writes through it.
echo 'not json' > "$WORK/victim.json"; rm -f "$WORK/deps-verdict.json"; ln -s "$WORK/victim.json" "$WORK/deps-verdict.json"
( cd "$WORK" && env -i PATH="$PATH" HOME="$WORK" FILE="$WORK/deps-verdict.json" VALID='.verdict' \
    FALLBACK='{"verdict": "needs-manual"}' WHY=x GITHUB_OUTPUT="$WORK/out" bash "$WORK/report.sh" ) > "$WORK/log" 2>&1
expect "a symlinked report is replaced by the fallback, its target untouched" \
  bash -c '[ ! -L "$1" ] && [ "$(jq -r .verdict "$1")" = needs-manual ] && [ "$(cat "$2")" = "not json" ]' _ "$WORK/deps-verdict.json" "$WORK/victim.json"

# 8d2. agent-env.sh: the org's plugins on top of the caller's, and env for the agent alone.
# agent_env [ENV=value ...]: runs it, outputs in $WORK/out, log in $WORK/log.
agent_env() {
  : > "$WORK/out"; rm -rf "$WORK/rt"; mkdir -p "$WORK/rt"
  env -i PATH="$PATH" HOME="$WORK" RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/out" "$@" \
    bash "$ROOT/actions/run-agent/agent-env.sh" > "$WORK/log" 2>&1
}
multi_out() { sed -n "/^$1<<__AGENT_ENV_EOF__$/,/^__AGENT_ENV_EOF__$/p" "$WORK/out" | sed '1d;$d'; }
agent_env PLUGINS='code-review@claude-code-plugins' ORG_PLUGINS=$'knowledge@org\ncode-review@claude-code-plugins' \
  MARKETPLACES='https://x/a.git' ORG_MARKETPLACES='https://x/b.git'
expect "org plugins are added to the caller's, once each" test "$(multi_out plugins)" = $'code-review@claude-code-plugins\nknowledge@org'
expect "and their marketplaces too" test "$(multi_out marketplaces)" = $'https://x/a.git\nhttps://x/b.git'
expect "no env means no settings file" grep -qx 'settings=' "$WORK/out"
agent_env
expect "nothing set at all gives empty lists" test -z "$(multi_out plugins)$(multi_out marketplaces)"
agent_env AGENT_ENV=$'# a comment\nTOOL_RUNTIME=github-actions\nTOOL_EMAIL=a@b.c\nTOOL_TOKEN=plain' AGENT_ENV_SECRET=$'TOOL_TOKEN=s3cret\r'
expect "env lines become the agent's settings file, the secret's line winning without its CR" test "$(jq -c .env "$WORK/rt/agent-settings.json")" = '{"TOOL_RUNTIME":"github-actions","TOOL_EMAIL":"a@b.c","TOOL_TOKEN":"s3cret"}'
expect "and its value is masked" grep -qx '::add-mask::s3cret' "$WORK/log"
expect "the settings file sits beside agent-out, outside the agent's rule" grep -qx "settings=$WORK/rt/agent-settings.json" "$WORK/out"
expect "a plain value is not masked" bash -c '! grep -q "add-mask::github-actions" "$1"' _ "$WORK/log"
expect "the log names keys, never values" bash -c 'grep -q "agent env: TOOL_EMAIL TOOL_RUNTIME TOOL_TOKEN" "$1" && ! grep -q "s3cret$" <(grep -v add-mask "$1")' _ "$WORK/log"
expect "the file is readable by the runner user only" test "$(stat -c %a "$WORK/rt/agent-settings.json" 2>/dev/null || stat -f %Lp "$WORK/rt/agent-settings.json")" = 600
for k in GH_TOKEN PATH ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN GITHUB_TOKEN LD_PRELOAD NODE_OPTIONS GIT_SSH_COMMAND; do
  agent_env AGENT_ENV_SECRET="$k=x"; rc=$?
  expect "$k is refused, and fails the step" bash -c '[ "$1" != 0 ] && grep -q "Agent env key refused" "$2"' _ "$rc" "$WORK/log"
done
agent_env AGENT_ENV='not a key value line'
expect "a line that is not KEY=VALUE fails" grep -q 'Agent env line refused' "$WORK/log"

# 8d'. run-agent's org hooks: a managed drop-in that holds the hooks and nothing else.
org_hooks() {
  : > "$WORK/out"; rm -rf "$WORK/managed"
  env -i PATH="$PATH" HOME="$WORK" GITHUB_OUTPUT="$WORK/out" MANAGED_DIR="$WORK/managed" "$@" \
    bash "$ROOT/actions/run-agent/org-hooks.sh" > "$WORK/log" 2>&1
}
org_hooks
expect "no org hooks write no drop-in" bash -c 'grep -qx "file=" "$1" && [ ! -e "$2" ]' _ "$WORK/out" "$WORK/managed"
org_hooks AGENT_HOOKS='{"SessionStart":[{"hooks":[{"type":"command","command":"true"}]}],"Stop":[]}'
expect "org hooks become a managed drop-in under hooks, and its path is the output" test "$(jq -c . "$WORK/managed/50-agent-hooks.json")" = '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"true"}]}],"Stop":[]}}'
expect "and the output names it" grep -qx "file=$WORK/managed/50-agent-hooks.json" "$WORK/out"
expect "the drop-in is readable by everyone, since Claude Code reads it as the runner user" test "$(stat -c %a "$WORK/managed/50-agent-hooks.json" 2>/dev/null || stat -f %Lp "$WORK/managed/50-agent-hooks.json")" = 644
for bad in '[]' '"x"' '{"permissions":{"allow":["Bash"]}}' 'not json'; do
  org_hooks AGENT_HOOKS="$bad"; rc=$?
  expect "AGENT_HOOKS $bad is refused, and fails the step" bash -c '[ "$1" != 0 ] && grep -q "Agent hooks refused" "$2" && [ ! -e "$3" ]' _ "$rc" "$WORK/log" "$WORK/managed"
done

# 8e. run-agent's validate step: only a differing file stops the agent.
# validate HERE DEFAULT: the two copies gh returns; empty means unreadable.
validate() {
  : > "$WORK/out"
  ( cd "$WORK" && env -i PATH="$WORK/val-bin:$PATH" HOME="$WORK" RUNNER_TEMP="$WORK" REPO=o/r \
      WORKFLOW_REF='o/r/.github/workflows/deps.yml@refs/pull/7/merge' SHA=abc DEFAULT_BRANCH=develop \
      STUB_HERE="$1" STUB_DEFAULT="$2" GITHUB_OUTPUT="$WORK/out" bash "$WORK/validate.sh" ) > "$WORK/log" 2>&1
}
mkdir -p "$WORK/val-bin"
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in' \
  '  *"ref=abc"*)     [ -n "$STUB_HERE" ] && echo "$STUB_HERE" ;;' \
  '  *"ref=develop"*) [ -n "$STUB_DEFAULT" ] && echo "$STUB_DEFAULT" ;;' 'esac' > "$WORK/val-bin/gh"
chmod +x "$WORK/val-bin/gh"
validate same same
expect "an identical file starts the agent" bash -c '! grep -q skipped= "$1"' _ "$WORK/out"
validate new old
expect "a differing file does not" grep -qx 'skipped=workflow-mismatch' "$WORK/out"
expect "and names the file and the branch" grep -qF 'why=claude-code-action refuses to run while .github/workflows/deps.yml at this run' "$WORK/out"
validate '' old
expect "an unreadable copy starts the agent as before" bash -c '! grep -q skipped= "$1"' _ "$WORK/out"

# 8f. The pinned Claude Code: its path when it installs, no path and a warning when not.
CLI_PIN=$(sed -n 's/^CLAUDE_CODE_VERSION=//p' "$HERE/claude-code.sh")
mkdir -p "$WORK/cli-bin"
# The fake installer writes a `claude` that reports STUB_VERSION, or fails.
cat > "$WORK/cli-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo x >> "$STUB_TRIES"
[ "$STUB_VERSION" != none ] || exit 22
printf '%s\n' 'mkdir -p "$HOME/.local/bin"; echo "$1" > "$HOME/asked"' \
  "printf '#!/bin/sh\necho \"$STUB_VERSION (Claude Code)\"\n' > \"\$HOME/.local/bin/claude\"; chmod +x \"\$HOME/.local/bin/claude\""
EOF
chmod +x "$WORK/cli-bin/curl"
# cli VERSION [LEFTOVER]: the version the installer delivers, and one already there.
cli() {
  rm -rf "$WORK/cli-home"; mkdir -p "$WORK/cli-home/.local/bin"; : > "$WORK/out"; : > "$WORK/tries"
  if [ -n "${2:-}" ]; then
    printf '#!/bin/sh\necho "%s (Claude Code)"\n' "$2" > "$WORK/cli-home/.local/bin/claude"; chmod +x "$WORK/cli-home/.local/bin/claude"
  fi
  env -i PATH="$WORK/cli-bin:$PATH" HOME="$WORK/cli-home" RETRY_SECONDS=0 STUB_VERSION="$1" STUB_TRIES="$WORK/tries" \
    GITHUB_OUTPUT="$WORK/out" bash "$HERE/claude-code.sh" > "$WORK/log" 2>&1
}
cli "$CLI_PIN"
expect "the pinned Claude Code is installed and its path is out" grep -qx "path=$WORK/cli-home/.local/bin/claude" "$WORK/out"
expect "and the installer was asked for the pinned version" test "$(cat "$WORK/cli-home/asked")" = "$CLI_PIN"
cli "$CLI_PIN" "$CLI_PIN"
expect "a copy already there is installed again, not trusted" test -s "$WORK/tries"
cli none; rc=$?
expect "a failed install does not fail the step" test "$rc" = 0
expect "it is tried 3 times, gives no path and warns" bash -c '[ "$(wc -l < "$1")" -eq 3 ] && [ ! -s "$2" ] && grep -q "::warning title=Claude Code not pinned" "$3"' _ "$WORK/tries" "$WORK/out" "$WORK/log"
cli 2.0.1
expect "another version than the pinned one gives no path" bash -c '[ ! -s "$1" ]' _ "$WORK/out"
cli_wired() {
python3 - "$ROOT" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1] + '/actions/run-agent/action.yml'))['runs']['steps']
at = {s.get('id'): i for i, s in enumerate(steps)}
assert at['cli'] < at['agent'] and steps[at['cli']]['if'] == steps[at['agent']]['if']
assert 'claude-code.sh' in steps[at['cli']]['run']
assert steps[at['agent']]['with']['path_to_claude_code_executable'] == '${{ steps.cli.outputs.path }}'
EOF
}
expect "run-agent installs it before the agent and passes the path" cli_wired

# 9. The actor step: the App that pushed a fix round may start the agent on it.
# actor ACTOR: runs the step in $WORK/r; prints its fix-pusher output.
actor() {
  : > "$WORK/out"
  ( cd "$WORK/r" && env -i PATH="$PATH" HOME="$WORK" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      FIX_EMAIL="$FIX_EMAIL" ACTOR="$1" GITHUB_OUTPUT="$WORK/out" bash "$WORK/actor.sh" ) > "$WORK/log" 2>&1
  sed -n 's/^fix-pusher=//p' "$WORK/out"
}
# A fix round as the push step writes it, on top of Renovate's commit.
repo; fix_round
expect "a fix round's pusher is allowed when it is a bot" test "$(actor 'some-app[bot]')" = ',some-app[bot]'
expect "a person needs no allowance (the action checks people itself)" test "$(actor 'someone')" = ''
repo
expect "a bot that pushed anything but a fix round is not allowed" test "$(actor 'some-app[bot]')" = ''
repo; echo x > "$WORK/r/a.ts"; git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name="$FIX_NAME" -c user.email="$FIX_EMAIL" commit -q -m 'fix: no trailer'
expect "the fix author without the round trailer is not a fix round" test "$(actor 'some-app[bot]')" = ''

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
