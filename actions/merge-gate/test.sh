#!/usr/bin/env bash
# Assert when the merge gate merges. The costly mistake is a merge that should
# not have happened, so every refusal comes before the merges. agent-gate's own
# rules (agent:no-touch, draft, author kind) are tested in actions/agent-gate.
# The stub bodies are single-quoted on purpose.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/merge-gate-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

# st CONTEXT STATE CREATOR ID is one status as the API lists it; sts STATUS...
# is the list of them, which decide picks from itself.
st() { jq -cn --arg c "$1" --arg s "$2" --arg by "$3" --argjson id "$4" '{context: $c, state: $s, creator: $by, id: $id}'; }
sts() { jq -cs . <<<"$(printf '%s\n' "$@")"; }

# gd [VAR=value ...]: gate.sh decide on a green check into the default branch,
# nothing else set. REVIEW, VERIFY, RENDER, EXACT and JUDGE become statuses the org App
# (app[bot]) posted, and AGE one Renovate posted; STATUSES replaces them all.
# A factory issue is a Chore unless ISSUE_TYPE says otherwise.
gd() { local a r='' v='' n='' g='' j='' x=''
  for a in "$@"; do  # the last assignment wins, as env would have it
    case "$a" in REVIEW=*) r=${a#*=} ;; VERIFY=*) v=${a#*=} ;; RENDER=*) n=${a#*=} ;; AGE=*) g=${a#*=} ;; JUDGE=*) j=${a#*=} ;; EXACT=*) x=${a#*=} ;; esac
  done
  env -i PATH="$PATH" LABELS='[]' TITLE='fix: x' CHECK=success FOREIGN='' KILL='' APP_BOT='app[bot]' ISSUE_TYPE=Chore \
    BASE_REF=develop DEFAULT_BRANCH=develop COVERS=head STATUSES="$(sts ${r:+"$(st 'review / verdict' "$r" 'app[bot]' 1)"} \
      ${v:+"$(st 'standards / verify' "$v" 'app[bot]' 2)"} ${n:+"$(st 'standards / render' "$n" 'app[bot]' 3)"} \
      ${g:+"$(st renovate/stability-days "$g" 'renovate[bot]' 4)"} ${j:+"$(st 'judge / verdict' "$j" 'app[bot]' 5)"} \
      ${x:+"$(st 'standards / exact' "$x" 'app[bot]' 6)"})" \
    "$@" "$HERE/gate.sh" decide; }

# $1 name, $2 want merge (true, false, or rebase), then env assignments. The default is a mergeable
# verified minor into the default branch with a green check and only allowed authors.
decide() {
  local name="$1" want="$2" got m r; shift 2
  got="$(gd POLICY=deps LABELS='["deps:verified","deps:minor"]' TITLE='chore(deps): update x' "$@")"
  m=$(sed -n 's/^merge=//p' <<<"$got"); r=$(sed -n 's/^reason=//p' <<<"$got")
  [ "$(sed -n 's/^rebase=//p' <<<"$got")" = true ] && m=rebase
  if [ "$m" = "$want" ]; then ok "$(printf '%-58s -> %s (%s)' "$name" "$m" "$r")"
  else bad "$(printf '%-58s -> %s (wanted %s: %s)' "$name" "$m" "$want" "$r")"; fi
}

decide "the kill switch is 'false'"                               false KILL=false
decide "a kill switch set to anything else does not stop it"      true  KILL=true
decide "an unknown policy"                                        false POLICY=nope

decide "a major, verified and green"                              false 'LABELS=["deps:verified","deps:major"]'
decide "a group with one major among minors"                      false 'LABELS=["deps:verified","deps:minor","deps:patch","deps:major"]'
decide "no kind label and an unreadable title"                    false 'LABELS=["deps:verified"]'

decide "no verdict label yet"                                     false 'LABELS=["deps:minor"]'
decide "deps:needs-manual"                                        false 'LABELS=["deps:needs-manual","deps:minor"]'
decide "needs-manual beside verified (a Renovate rule's label)"   false 'LABELS=["deps:verified","deps:needs-manual","deps:minor"]'
decide "deps:fixed with no review status"                         false 'LABELS=["deps:fixed","deps:patch"]'
decide "deps:fixed with the review asking for changes"            false 'LABELS=["deps:fixed","deps:patch"]' REVIEW=failure
decide "deps:fixed with a pending review status"                  false 'LABELS=["deps:fixed","deps:patch"]' REVIEW=pending
decide "fixed beside verified still waits for the review"         false 'LABELS=["deps:fixed","deps:verified","deps:patch"]'

decide "verified, but for an older commit"                        false COVERS=no
decide "verified, and which commit is not known"                  false COVERS=
decide "fixed and approved needs no commit from the comment"      true  COVERS=no 'LABELS=["deps:fixed","deps:patch"]' REVIEW=success
decide "verified, but the required check failed"                  false CHECK=failure
decide "verified, but the required check is still running"        false CHECK=in_progress
decide "verified, but the required check has not reported"        false CHECK=
decide "fixed and approved, but the required check failed"        false 'LABELS=["deps:fixed","deps:patch"]' REVIEW=success CHECK=failure
decide "a commit by an author the policy does not merge"          false FOREIGN='someone'

decide "minimum release age not met (stability-days pending)"     false AGE=pending
decide "release age pending on a conflicted PR waits, no rebase"  false AGE=pending MERGEABLE=dirty
decide "release age pending, deps:fixed and approved"             false AGE=pending 'LABELS=["deps:fixed","deps:patch"]' REVIEW=success
decide "a conflicted verified PR asks for a rebase"               rebase MERGEABLE=dirty
decide "a conflicted fixed PR asks for a rebase, not a review"    rebase MERGEABLE=dirty 'LABELS=["deps:fixed","deps:patch"]'
decide "a conflicted major is not rebased by the gate"            false MERGEABLE=dirty 'LABELS=["deps:verified","deps:major"]'
decide "a conflicted needs-manual is not rebased by the gate"     false MERGEABLE=dirty 'LABELS=["deps:needs-manual","deps:minor"]'
decide "the kill switch beats a rebase"                           false MERGEABLE=dirty KILL=false
decide "factory ignores the deps age and conflict rules"          true  POLICY=factory 'LABELS=["agent:iterate"]' TIER=merge REVIEW=success AGE=pending

# deps: only the default branch takes unattended dependency merges.
decide "deps into a non-default base (a security update to main)" false BASE_REF=main
decide "deps into a release branch, fixed and approved"           false BASE_REF=main 'LABELS=["deps:fixed","deps:patch"]' REVIEW=success
decide "deps with the base unreadable"                            false BASE_REF=
decide "deps with the default branch unreadable"                  false DEFAULT_BRANCH=
decide "deps into main when main is the default branch"           true  BASE_REF=main DEFAULT_BRANCH=main
decide "factory does not read the base"                           true  POLICY=factory 'LABELS=["agent:iterate"]' TIER=merge REVIEW=success BASE_REF=main

# backmerge: a clean merge of the release branch into the default branch.
B='POLICY=backmerge'; BL='LABELS=[]'
decide "backmerge: clean merge, both parents in place, green"     true  "$B" "$BL" HEAD_REF=chore/backmerge-v1.2.3 PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: parents equal to the branch heads"             true  "$B" "$BL" HEAD_REF=chore/backmerge-v1.2.3 PARENTS=2 P1_REL=identical P2_REL=identical
decide "backmerge: the kill switch is 'false'"                    false "$B" "$BL" HEAD_REF=chore/backmerge-v1.2.3 PARENTS=2 P1_REL=ahead P2_REL=ahead KILL=false
decide "backmerge: a head branch of another name"                 false "$B" "$BL" HEAD_REF=fix/security-x PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: a branch that only resembles the prefix"       false "$B" "$BL" HEAD_REF=chore/backmerges PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: the bare prefix with no tag"                   false "$B" "$BL" HEAD_REF=chore/backmerge- PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: no head branch"                                false "$B" "$BL" PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: the base is not the default branch"            false "$B" "$BL" HEAD_REF=chore/backmerge-v1 BASE_REF=main PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: the default branch unreadable"                 false "$B" "$BL" HEAD_REF=chore/backmerge-v1 DEFAULT_BRANCH= PARENTS=2 P1_REL=ahead P2_REL=ahead
decide "backmerge: the required check failed"                     false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead CHECK=failure
decide "backmerge: the required check is still running"           false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead CHECK=in_progress
decide "backmerge: the required check has not reported"           false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead CHECK=
decide "backmerge: the branch conflicts with its base"            false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead MERGEABLE=dirty
decide "backmerge: behind its base is not a conflict"             true  "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead MERGEABLE=behind
decide "backmerge: mergeable state not computed yet"              true  "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead MERGEABLE=unknown
decide "backmerge: a person pushed a commit on top (one parent)"  false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=1 P1_REL=ahead P2_REL=ahead
decide "backmerge: an octopus merge (three parents)"              false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=3 P1_REL=ahead P2_REL=ahead
decide "backmerge: the parents were not read"                     false "$B" "$BL" HEAD_REF=chore/backmerge-v1
decide "backmerge: the first parent is not in the base"           false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=diverged P2_REL=ahead
decide "backmerge: the first parent is ahead of the base"         false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=behind P2_REL=ahead
decide "backmerge: the second parent is not in the release"       false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=diverged
decide "backmerge: the second parent could not be compared"       false "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=
decide "backmerge: every author is allowed to have committed"     true  "$B" "$BL" HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead FOREIGN=someone

F='POLICY=factory'; FL='LABELS=["agent:iterate"]'
decide "factory: no agent:iterate"                                false "$F" 'LABELS=[]' TIER=merge REVIEW=success
decide "factory: agent:no-touch on the issue"                     false "$F" "$FL" TIER=merge REVIEW=success ISSUE_NO_TOUCH=true
decide "factory: tier ready"                                      false "$F" "$FL" TIER=ready REVIEW=success
decide "factory: tier draft"                                      false "$F" "$FL" TIER=draft REVIEW=success
decide "factory: no tier read"                                    false "$F" "$FL" TIER= REVIEW=success
decide "factory: review asks for changes"                         false "$F" "$FL" TIER=merge REVIEW=failure
decide "factory: no review status"                                false "$F" "$FL" TIER=merge REVIEW=
decide "factory: approved, but the check failed"                  false "$F" "$FL" TIER=merge REVIEW=success CHECK=failure
decide "factory: approved, but a person committed"                false "$F" "$FL" TIER=merge REVIEW=success FOREIGN=someone
decide "factory: merge tier, approved, green"                     true  "$F" "$FL" TIER=merge REVIEW=success
decide "factory: the branch conflicts with its base"              false "$F" "$FL" TIER=merge REVIEW=success MERGEABLE=dirty
decide "factory: behind its base is not a conflict"               true  "$F" "$FL" TIER=merge REVIEW=success MERGEABLE=behind
decide "factory: mergeable state not computed yet"                true  "$F" "$FL" TIER=merge REVIEW=success MERGEABLE=unknown
# Only a Chore lands on the review alone.
decide "factory: a Bug approved by the review alone"              false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Bug
decide "factory: an Improvement approved by the review alone"     false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Improvement
decide "factory: an untyped issue approved by the review alone"   false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=
decide "factory: a Bug the judge asks to change"                  false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Bug JUDGE=failure
decide "factory: a Bug the judge is still reading"                false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Bug JUDGE=pending
decide "factory: a Bug the judge timed out on"                    false "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Bug JUDGE=error
decide "factory: a Bug approved by the judge but not the review"  false "$F" "$FL" TIER=merge REVIEW=failure ISSUE_TYPE=Bug JUDGE=success
decide "factory: a Bug approved by the review and the judge"      true  "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Bug JUDGE=success
decide "factory: an Improvement approved by both"                 true  "$F" "$FL" TIER=merge REVIEW=success ISSUE_TYPE=Improvement JUDGE=success
decide "factory: a Chore ignores a judge that asks for changes"   true  "$F" "$FL" TIER=merge REVIEW=success JUDGE=failure

# The new policies' PR shapes, shared with the says and wants cases below: a
# security patch into main, the App's pure sync, a regenerated back-merge.
HF=(POLICY=hotfix 'LABELS=[]' BASE_REF=main)
SY=(POLICY=standards-sync 'LABELS=[]' HEAD_REF=chore/standards-sync APP_BOT='app[bot]' AUTHOR='app[bot]' VERIFY=success RENDER=success)
BR=(POLICY=backmerge 'LABELS=["backmerge:regenerated"]' HEAD_REF=chore/backmerge-v1 PARENTS=2 P1_REL=ahead P2_REL=ahead)

# backmerge:regenerated: the rebuilt lock file needs an approving review too.
decide "backmerge regenerated: approved, green"                   true  "${BR[@]}" REVIEW=success

# hotfix: a security patch on the lane into the release branch.
decide "hotfix: lane, approved, green"                            true  "${HF[@]}" LANE=lane REVIEW=success
decide "hotfix: a person wrote it (no author rule)"               true  "${HF[@]}" LANE=lane REVIEW=success FOREIGN=someone
decide "hotfix: another release branch name"                      true  "${HF[@]}" BASE_REF=release RELEASE_BRANCH=release LANE=lane REVIEW=success
decide "hotfix: the base unreadable"                              false "${HF[@]}" BASE_REF= LANE=lane REVIEW=success
decide "hotfix: verdict release"                                  false "${HF[@]}" LANE=release REVIEW=success
decide "hotfix: verdict reject"                                   false "${HF[@]}" LANE=reject REVIEW=success
decide "hotfix: a pending review"                                 false "${HF[@]}" LANE=lane REVIEW=pending
decide "hotfix: approved, but the check failed"                   false "${HF[@]}" LANE=lane REVIEW=success CHECK=failure
decide "hotfix: approved, but the check has not reported"         false "${HF[@]}" LANE=lane REVIEW=success CHECK=
decide "hotfix: the branch conflicts with its base"               false "${HF[@]}" LANE=lane REVIEW=success MERGEABLE=dirty

# standards-sync: the org App's pure sync into the default branch.
decide "sync: pure, verified, approved, green"                    true  "${SY[@]}" REVIEW=success
decide "sync: an exact copy, no review, green"                    true  "${SY[@]}" EXACT=success
decide "sync: an exact copy, approved, an optional check red"     true  "${SY[@]}" EXACT=success REVIEW=success RED_CHECKS=lint
decide "sync: an exact copy, but the check failed"                false "${SY[@]}" EXACT=success CHECK=failure
decide "sync: an exact copy, but the check has not reported"      false "${SY[@]}" EXACT=success CHECK=
decide "sync: an exact copy with a commit by someone else"        false "${SY[@]}" EXACT=success FOREIGN=someone
decide "sync: an exact copy that is not the App's PR"             false "${SY[@]}" EXACT=success AUTHOR=someone
decide "sync: an exact copy that conflicts with its base"         false "${SY[@]}" EXACT=success MERGEABLE=dirty
decide "sync: an exact copy, but a read failed"                   false "${SY[@]}" EXACT=success UNREAD='the check runs'
decide "sync: exact without a pure render"                        false "${SY[@]}" EXACT=success RENDER=failure
decide "sync: exact with new verify failures"                     false "${SY[@]}" EXACT=success VERIFY=failure
decide "sync: the App's login unreadable"                         false "${SY[@]}" APP_BOT= REVIEW=success
decide "sync: a commit by someone else"                           false "${SY[@]}" REVIEW=success FOREIGN=someone
decide "sync: no render status"                                   false "${SY[@]}" RENDER= REVIEW=success
decide "sync: no verify status"                                   false "${SY[@]}" VERIFY= REVIEW=success
decide "sync: approved, but the check failed"                     false "${SY[@]}" REVIEW=success CHECK=failure
decide "sync: the branch conflicts with its base"                 false "${SY[@]}" REVIEW=success MERGEABLE=dirty

decide "verified minor, green"                                    true
decide "verified minor, release age met, mergeable"               true  AGE=success MERGEABLE=clean
decide "verified minor, mergeable state not computed yet"         true  MERGEABLE=unknown
decide "verified patch, green"                                    true  'LABELS=["deps:verified","deps:patch"]'
decide "verified lock file maintenance, green"                    true  'LABELS=["deps:verified"]' TITLE='chore(deps): lock file maintenance'
decide "fixed patch, approved, green"                             true  'LABELS=["deps:fixed","deps:patch"]' REVIEW=success
decide "a Dependabot minor by title, verified, green"             true  'LABELS=["deps:verified"]' TITLE='Bump react from 19.0.0 to 19.1.0'

# A conflicted agent PR is held with the loop's own reason, and no rebase box.
got="$(gd POLICY=factory 'LABELS=["agent:iterate"]' TIER=merge REVIEW=success MERGEABLE=dirty)"
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
check "factory dirty: the reason says the loop brings it up to date" \
  grep -qx 'reason=the branch conflicts with its base; the fix loop brings it up to date' <<<"$got"
check "factory dirty: it is not a rebase request" grep -qx 'rebase=false' <<<"$got"

# Each refusal of the new rules says exactly why (these cases are not repeated
# above). says NAME REASON [VAR=value ...] asserts merge=false and that reason;
# wants NAME true|false [...] asserts review-wanted (a missing review on a
# candidate has merge-gate request one).
says() { local name="$1" want="$2" got; shift 2; got="$(gd "$@")"
  if grep -qx 'merge=false' <<<"$got" && grep -qxF "reason=$want" <<<"$got"; then ok "says: $name"
  else bad "says: $name (wanted '$want', got '$(sed -n 's/^reason=//p' <<<"$got")')"; fi; }
wants() { local name="$1" want="$2"; shift 2
  check "review-wanted=$want: $name" grep -qx "review-wanted=$want" <<<"$(gd "$@")"; }
says "hotfix, a non-lane verdict" "target-guard's verdict is skip, not lane: the base is not the release branch (main)" \
  "${HF[@]}" LANE=skip LANE_REASON='the base is not the release branch (main)' REVIEW=success
says "hotfix, no verdict read" "target-guard's verdict is unreadable, not lane" "${HF[@]}" REVIEW=success
says "hotfix, no review" "a security patch on the hotfix lane waits for review / verdict, which the head does not have yet" "${HF[@]}" LANE=lane
says "hotfix, a changes verdict" "a security patch on the hotfix lane: review / verdict asks for changes" "${HF[@]}" LANE=lane REVIEW=failure
says "hotfix, the kill switch off" "the kill switch is 'false'" "${HF[@]}" LANE=lane REVIEW=success KILL=false
says "hotfix, a wrong base" "the base is develop, not the release branch main" POLICY=hotfix LANE=lane REVIEW=success
says "sync, a non-pure render" "the render is not pure (standards / render is failure): an agent-touched sync waits for a person" \
  "${SY[@]}" RENDER=failure REVIEW=success
says "sync, new verify failures" "standards / verify is failure: the sync may add verify failures, so a person merges it" \
  "${SY[@]}" VERIFY=failure REVIEW=success
says "sync, the kill switch off" "the kill switch is 'false'" "${SY[@]}" REVIEW=success KILL=false
says "sync, a wrong head" "the head branch is chore/other, not chore/standards-sync" "${SY[@]}" HEAD_REF=chore/other REVIEW=success
says "sync, a wrong base" "the base is main, not the default branch develop" "${SY[@]}" BASE_REF=main REVIEW=success
says "sync, not the App's PR" "the PR is by someone, not the org App (app[bot])" "${SY[@]}" AUTHOR=someone REVIEW=success
says "sync, an exact copy with a changes verdict" \
  "an exact copy merges without a review only when nothing on its head is red, and this is: review / verdict" "${SY[@]}" EXACT=success REVIEW=failure
says "sync, an exact copy with a red check that is not required" \
  "an exact copy merges without a review only when nothing on its head is red, and this is: lint" "${SY[@]}" EXACT=success RED_CHECKS=lint
says "sync, exact posted by someone else" \
  "a standards sync waits for review / verdict, which the head does not have yet (not counted: standards / exact by someone; only app[bot] posts these)" \
  "${SY[@]}" STATUSES="$(sts "$(st 'standards / verify' success 'app[bot]' 1)" "$(st 'standards / render' success 'app[bot]' 2)" "$(st 'standards / exact' success someone 3)")"
says "sync, no review" "a standards sync waits for review / verdict, which the head does not have yet" "${SY[@]}"
says "backmerge regenerated, no review" \
  "a back-merge whose lock file was regenerated (backmerge:regenerated) waits for review / verdict, which the head does not have yet" "${BR[@]}"
says "backmerge regenerated, a changes verdict" \
  "a back-merge whose lock file was regenerated (backmerge:regenerated): review / verdict asks for changes" "${BR[@]}" REVIEW=failure
wants "a lane PR with no review"                    true  "${HF[@]}" LANE=lane
wants "a lane PR with no review and a red check"    true  "${HF[@]}" LANE=lane CHECK=failure
wants "a lane PR already reviewed"                  false "${HF[@]}" LANE=lane REVIEW=failure
wants "a lane PR whose review is in flight"         false "${HF[@]}" LANE=lane 'LABELS=["agent:review"]'
wants "a non-lane PR"                               false "${HF[@]}" LANE=skip
wants "a lane PR with the kill switch off"          false "${HF[@]}" LANE=lane KILL=false
wants "an agent-touched sync is still reviewed"     true  "${SY[@]}" RENDER=failure
wants "a pure sync with a cosmetic edit"            true  "${SY[@]}"
wants "an exact sync"                               false "${SY[@]}" EXACT=success
wants "an exact sync with new verify failures"      true  "${SY[@]}" EXACT=success VERIFY=failure
wants "a sync whose statuses are not posted yet"    false "${SY[@]}" VERIFY= RENDER=
wants "a sync with only the first status posted"    false "${SY[@]}" RENDER=
wants "a sync by someone else"                      false "${SY[@]}" AUTHOR=someone
wants "a regenerated back-merge with no review"     true  "${BR[@]}"
wants "a plain back-merge"                          false "${BR[@]}" 'LABELS=[]'
wants "a deps:fixed PR (deps-verify asks for it)"   false POLICY=deps 'LABELS=["deps:fixed","deps:patch"]' TITLE='chore(deps): update x'

# squash-body: the trailers of every commit on the PR, one base64 message per
# line (as the API step feeds it), each once, in the order first seen.
msgs() { local m; for m in "$@"; do printf '%s' "$m" | base64 | tr -d '\n'; echo; done; }
body="$(msgs $'feat: x\n\nFactory-Round: 0\nFactory-Issue: 4\nDecision: D-1' \
             $'fix: y\n\nnot: a trailer\n\nFactory-Round: 1\nDecision: D-1\nCo-Authored-By: A <a@example.com>' \
             $'Merge remote-tracking branch \'origin/main\' into feat/4-x\n\nFactory-Round: 2' \
             'chore: no trailers at all' | "$HERE/gate.sh" squash-body)"
check "squash-body keeps each round trailer, in order" \
  test "$body" = $'Factory-Round: 0\nFactory-Issue: 4\nDecision: D-1\nFactory-Round: 1\nCo-Authored-By: A <a@example.com>\nFactory-Round: 2'
check "squash-body of nothing is empty" test -z "$(: | "$HERE/gate.sh" squash-body)"

# change-request: the org App's change PR from the calling repository's
# change-requests workflow. Its statuses are given as STATUSES, the way the API lists them:
# `change / recomputed` (main's tools gave the PR's tree), `judge / verdict`
# and `change / judge-skipped` (the owner skipped the judge), each counted only
# when the org App (app[bot]) posted it.
RC=$(st 'change / recomputed' success 'app[bot]' 1)
JV=$(st 'judge / verdict' success 'app[bot]' 2)
JS=$(st 'change / judge-skipped' success 'app[bot]' 3)
CR=(POLICY=change-request 'LABELS=[]' HEAD_REF=change-request/0d1e AUTHOR='app[bot]' APP_BOT='app[bot]' "STATUSES=$(sts "$RC" "$JV")")
decide "change: the base unreadable"                              false "${CR[@]}" BASE_REF=
decide "change: the default branch unreadable"                    false "${CR[@]}" DEFAULT_BRANCH=
decide "change: a bare change-request/ head"                      false "${CR[@]}" HEAD_REF=change-request/
decide "change: the head ref unreadable"                          false "${CR[@]}" HEAD_REF=
decide "change: the App's login unreadable"                       false "${CR[@]}" APP_BOT=
decide "change: the required check failed"                        false "${CR[@]}" CHECK=failure
decide "change: the required check has not reported"              false "${CR[@]}" CHECK=
decide "change: no change / recomputed"                           false "${CR[@]}" "STATUSES=$(sts "$JV")"
decide "change: change / recomputed failed"                       false "${CR[@]}" "STATUSES=$(sts "$(st 'change / recomputed' failure 'app[bot]' 1)" "$JV")"
decide "change: change / recomputed pending"                      false "${CR[@]}" "STATUSES=$(sts "$(st 'change / recomputed' pending 'app[bot]' 1)" "$JV")"
decide "change: change / recomputed by another identity"          false "${CR[@]}" "STATUSES=$(sts "$(st 'change / recomputed' success mallory 1)" "$JV")"
decide "change: the App's newer recomputed failure wins"          false "${CR[@]}" "STATUSES=$(sts "$RC" "$JV" "$(st 'change / recomputed' failure 'app[bot]' 9)")"
decide "change: no judge / verdict"                               false "${CR[@]}" "STATUSES=$(sts "$RC")"
decide "change: the judge asks for changes"                       false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'judge / verdict' failure 'app[bot]' 2)")"
decide "change: the judge is still reading"                       false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'judge / verdict' pending 'app[bot]' 2)")"
decide "change: the judge timed out"                              false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'judge / verdict' error 'app[bot]' 2)")"
decide "change: judge / verdict by the judge's own login"         false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'judge / verdict' success 'dodi-judge[bot]' 2)")"
decide "change: judge skipped by someone else, no judge"          false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'change / judge-skipped' success mallory 3)")"
decide "change: judge skipped, but no change / recomputed"        false "${CR[@]}" "STATUSES=$(sts "$JS")"
decide "change: judge skipped, recomputed by another identity"    false "${CR[@]}" "STATUSES=$(sts "$(st 'change / recomputed' success mallory 1)" "$JS")"
decide "change: judge skipped pending"                            false "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'change / judge-skipped' pending 'app[bot]' 3)")"
decide "change: judge skipped, but the judge asks for changes"    false "${CR[@]}" "STATUSES=$(sts "$RC" "$JS" "$(st 'judge / verdict' failure 'app[bot]' 2)")"
decide "change: judge skipped, but the check failed"              false "${CR[@]}" "STATUSES=$(sts "$RC" "$JS")" CHECK=failure
decide "change: recomputed and judged, green"                     true  "${CR[@]}"
decide "change: recomputed, judge skipped by the App, green"      true  "${CR[@]}" "STATUSES=$(sts "$RC" "$JS")"
decide "change: recomputed, the judge pending, skipped by the App" true "${CR[@]}" "STATUSES=$(sts "$RC" "$JS" "$(st 'judge / verdict' pending 'app[bot]' 2)")"
says "change, frozen (the kill switch)" "the kill switch is 'false'" "${CR[@]}" KILL=false
says "change, a wrong head" "the head branch is feat/x, not a change-request/* branch" "${CR[@]}" HEAD_REF=feat/x
says "change, a wrong base" "the base is main, not the default branch develop" "${CR[@]}" BASE_REF=main
says "change, not the App's PR" "the PR is by someone, not the org App (app[bot])" "${CR[@]}" AUTHOR=someone
says "change, the login unreadable" \
  "the org App's login could not be read, so the author cannot be checked (not counted: change / recomputed by app[bot], judge / verdict by app[bot]; the org App's login could not be read)" \
  "${CR[@]}" APP_BOT=
says "change, a conflict" "the change conflicts with develop: the change-requests workflow returns it" "${CR[@]}" MERGEABLE=dirty
says "change, not recomputed" "change / recomputed is missing: the operation was not re-applied by main's tools" "${CR[@]}" "STATUSES=$(sts "$JV")"
says "change, a forged recomputed" \
  "change / recomputed is missing: the operation was not re-applied by main's tools (not counted: change / recomputed by mallory; only app[bot] posts these)" \
  "${CR[@]}" "STATUSES=$(sts "$(st 'change / recomputed' success mallory 1)" "$JV")"
says "change, the judge holds it" "judge / verdict asks for changes" "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'judge / verdict' failure 'app[bot]' 2)")"
says "change, no judge" "waits for judge / verdict to approve (it is missing), or change / judge-skipped from the org App" "${CR[@]}" "STATUSES=$(sts "$RC")"
says "change, a forged skip" \
  "waits for judge / verdict to approve (it is missing), or change / judge-skipped from the org App (not counted: change / judge-skipped by mallory; only app[bot] posts these)" \
  "${CR[@]}" "STATUSES=$(sts "$RC" "$(st 'change / judge-skipped' success mallory 3)")"
says "change, a commit by someone else" "a commit is by an author this policy does not merge: someone" "${CR[@]}" FOREIGN=someone
wants "a change PR never asks for a review"         false "${CR[@]}" "STATUSES=$(sts "$RC")"
check "change: a conflict is never a rebase request" grep -qx 'rebase=false' <<<"$(gd "${CR[@]}" MERGEABLE=dirty)"

# mirror-sync: the org App's mirror sync from the calling repository. Its one
# status, `mirror / recomputed`, counts only when the org App posted it.
MR=$(st 'mirror / recomputed' success 'app[bot]' 1)
MS=(POLICY=mirror-sync 'LABELS=[]' HEAD_REF=chore/mirror-sync AUTHOR='app[bot]' APP_BOT='app[bot]' "STATUSES=$(sts "$MR")")
decide "mirror: the base unreadable"                              false "${MS[@]}" BASE_REF=
decide "mirror: the default branch unreadable"                    false "${MS[@]}" DEFAULT_BRANCH=
decide "mirror: into a branch that is not the default"            false "${MS[@]}" BASE_REF=main
decide "mirror: another head branch"                              false "${MS[@]}" HEAD_REF=chore/mirror-sync-2
decide "mirror: the standards sync branch"                        false "${MS[@]}" HEAD_REF=chore/standards-sync
decide "mirror: the head ref unreadable"                          false "${MS[@]}" HEAD_REF=
decide "mirror: not the App's PR"                                 false "${MS[@]}" AUTHOR=someone
decide "mirror: the App's login unreadable"                       false "${MS[@]}" APP_BOT=
decide "mirror: a commit by someone else"                         false "${MS[@]}" FOREIGN=someone
decide "mirror: a conflict"                                       false "${MS[@]}" MERGEABLE=dirty
decide "mirror: the required check failed"                        false "${MS[@]}" CHECK=failure
decide "mirror: the required check has not reported"              false "${MS[@]}" CHECK=
decide "mirror: no mirror / recomputed"                           false "${MS[@]}" 'STATUSES=[]'
decide "mirror: recomputed failed (a widened label)"              false "${MS[@]}" "STATUSES=$(sts "$(st 'mirror / recomputed' failure 'app[bot]' 1)")"
decide "mirror: recomputed pending"                               false "${MS[@]}" "STATUSES=$(sts "$(st 'mirror / recomputed' pending 'app[bot]' 1)")"
decide "mirror: recomputed by another identity"                   false "${MS[@]}" "STATUSES=$(sts "$(st 'mirror / recomputed' success mallory 1)")"
decide "mirror: the App's newer failure wins"                     false "${MS[@]}" "STATUSES=$(sts "$MR" "$(st 'mirror / recomputed' failure 'app[bot]' 9)")"
decide "mirror: change / recomputed does not stand in"            false "${MS[@]}" "STATUSES=$(sts "$RC")"
decide "mirror: frozen (the kill switch)"                         false "${MS[@]}" KILL=false
decide "mirror: recomputed by the App, green"                     true  "${MS[@]}"
# A sync another repository pushes in names its own chore/ branch and may
# require the review (merge-gate's mirror-branch and mirror-review).
MP=("${MS[@]}" HEAD_REF=chore/sync-probe-catalog MIRROR_BRANCH=chore/sync-probe-catalog)
decide "mirror: a named branch, the default head"                 false "${MS[@]}" MIRROR_BRANCH=chore/sync-probe-catalog
decide "mirror: the default branch name, a named head"            false "${MP[@]}" MIRROR_BRANCH=
decide "mirror: a named branch outside chore/"                    false "${MS[@]}" HEAD_REF=feat/x MIRROR_BRANCH=feat/x
decide "mirror: a named branch, recomputed and green"             true  "${MP[@]}"
MV=$(st 'review / verdict' success 'app[bot]' 2)
decide "mirror: review required, none yet"                        false "${MP[@]}" MIRROR_REVIEW=true
decide "mirror: review required, changes asked"                   false "${MP[@]}" MIRROR_REVIEW=true "STATUSES=$(sts "$MR" "$(st 'review / verdict' failure 'app[bot]' 2)")"
decide "mirror: review required, approved by another identity"    false "${MP[@]}" MIRROR_REVIEW=true "STATUSES=$(sts "$MR" "$(st 'review / verdict' success mallory 2)")"
decide "mirror: review required, approved, not recomputed"        false "${MP[@]}" MIRROR_REVIEW=true "STATUSES=$(sts "$MV")"
decide "mirror: review required, approved and recomputed"         true  "${MP[@]}" MIRROR_REVIEW=true "STATUSES=$(sts "$MR" "$MV")"
decide "mirror: review not required, approval alone is not enough" false "${MP[@]}" "STATUSES=$(sts "$MV")"
says "mirror, a wrong head" "the head branch is feat/x, not chore/mirror-sync" "${MS[@]}" HEAD_REF=feat/x
says "mirror, a conflict" "the sync conflicts with develop: the next sync rebuilds the branch" "${MS[@]}" MERGEABLE=dirty
says "mirror, held for a person" "mirror / recomputed is failure: the sync waits for a person" \
  "${MS[@]}" "STATUSES=$(sts "$(st 'mirror / recomputed' failure 'app[bot]' 1)")"
says "mirror, a forged status" \
  "mirror / recomputed is missing: the sync waits for a person (not counted: mirror / recomputed by mallory; only app[bot] posts these)" \
  "${MS[@]}" "STATUSES=$(sts "$(st 'mirror / recomputed' success mallory 1)")"
wants "a mirror sync never asks for a review"       false "${MS[@]}"
wants "a mirror sync that requires one asks for it"  true  "${MP[@]}" MIRROR_REVIEW=true
wants "a required mirror review already in flight"    false "${MP[@]}" MIRROR_REVIEW=true 'LABELS=["agent:review"]'
says "mirror, a review required" "a mirror sync waits for review / verdict, which the head does not have yet" "${MP[@]}" MIRROR_REVIEW=true
says "mirror, a branch outside chore/" "the mirror branch is not a chore/ branch" "${MS[@]}" HEAD_REF=feat/x MIRROR_BRANCH=feat/x
check "mirror: a conflict is never a rebase request" grep -qx 'rebase=false' <<<"$(gd "${MS[@]}" MERGEABLE=dirty)"

# A status counts only from the identity that posts it.
APPV=$(st 'review / verdict' success 'app[bot]' 5)
FORGED=$(st 'review / verdict' success 'mallory' 6)
FX=(POLICY=factory 'LABELS=["agent:iterate"]' TIER=merge APP_BOT='app[bot]')
decide "status: the App's approval merges"                         true  "${FX[@]}" "STATUSES=$(sts "$APPV")"
decide "status: an approval from anyone else counts as missing"    false "${FX[@]}" "STATUSES=$(sts "$FORGED")"
says "a forged approval is named in the reason" \
  "waits for review / verdict to approve (it is missing) (not counted: review / verdict by mallory; only app[bot] posts these)" \
  "${FX[@]}" "STATUSES=$(sts "$FORGED")"
decide "status: a newer forged approval over the App's changes"    false "${FX[@]}" "STATUSES=$(sts "$(st 'review / verdict' failure 'app[bot]' 5)" "$FORGED")"
decide "status: the App's newest wins over its older changes"      true  "${FX[@]}" "STATUSES=$(sts "$(st 'review / verdict' failure 'app[bot]' 4)" "$APPV")"
decide "status: the App's newest changes beat its older approval"  false "${FX[@]}" "STATUSES=$(sts "$(st 'review / verdict' failure 'app[bot]' 7)" "$APPV")"
decide "status: listed newest first, still the highest id wins"    true  "${FX[@]}" "STATUSES=$(sts "$APPV" "$(st 'review / verdict' failure 'app[bot]' 2)")"
decide "status: with no App login no approval counts"              false "${FX[@]}" APP_BOT= "STATUSES=$(sts "$APPV")"
decide "status: a Bug's judge approval from anyone else is missing" false "${FX[@]}" ISSUE_TYPE=Bug "STATUSES=$(sts "$APPV" "$(st 'judge / verdict' success 'dodi-judge[bot]' 8)")"
decide "status: a Bug with the App's review and judge approvals"  true  "${FX[@]}" ISSUE_TYPE=Bug "STATUSES=$(sts "$APPV" "$(st 'judge / verdict' success 'app[bot]' 8)")"
says "and the reason says the login is missing" \
  "waits for review / verdict to approve (it is missing) (not counted: review / verdict by app[bot]; the org App's login could not be read)" \
  "${FX[@]}" APP_BOT= "STATUSES=$(sts "$APPV")"
wants "a forged approval still has merge-gate ask for a review" true "${HF[@]}" LANE=lane APP_BOT='app[bot]' "STATUSES=$(sts "$FORGED")"
SYS=(POLICY=standards-sync 'LABELS=[]' HEAD_REF=chore/standards-sync APP_BOT='app[bot]' AUTHOR='app[bot]')
decide "status: a sync with the App's verify, render and review"   true  "${SYS[@]}" "STATUSES=$(sts "$APPV" "$(st 'standards / verify' success 'app[bot]' 1)" "$(st 'standards / render' success 'app[bot]' 2)")"
decide "status: a sync whose verify someone else posted"           false "${SYS[@]}" "STATUSES=$(sts "$APPV" "$(st 'standards / verify' success 'mallory' 1)" "$(st 'standards / render' success 'app[bot]' 2)")"
decide "status: a sync whose render someone else posted"           false "${SYS[@]}" "STATUSES=$(sts "$APPV" "$(st 'standards / verify' success 'app[bot]' 1)" "$(st 'standards / render' success 'mallory' 2)")"
# renovate/stability-days: any poster may hold, none may lift another's hold.
AGEP=$(st renovate/stability-days pending 'renovate[bot]' 3)
decide "status: Renovate's pending release age holds"              false "STATUSES=$(sts "$AGEP")"
decide "status: a newer success from someone else does not lift it" false "STATUSES=$(sts "$AGEP" "$(st renovate/stability-days success mallory 9)")"
decide "status: Renovate's own newer success lifts it"             true  "STATUSES=$(sts "$AGEP" "$(st renovate/stability-days success 'renovate[bot]' 9)")"
decide "status: a pending from anyone holds"                       false "STATUSES=$(sts "$(st renovate/stability-days success 'renovate[bot]' 3)" "$(st renovate/stability-days pending mallory 4)")"

# `run` reads the check, the authors and the review only when a verdict label
# makes them matter. `gh` is a stub that records its calls.
HEAD=abc$(printf '0%.0s' $(seq 37))
mkdir -p "$WORK/bin"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >> "$STUB_CALLS"' '[ -z "${STUB_FAIL:-}" ] || [[ "$*" != *"$STUB_FAIL"* ]] || exit 1' 'case "$*" in' \
  '  *"/pulls/7 --jq"*) echo "Closes #1" ;;' \
  '  *check-runs?per_page*) printf "%s\n" "${STUB_RUNS:-}" ;;' \
  '  *check-runs*) echo "$STUB_CHECK" ;;' \
  '  *custom_properties*) echo "$STUB_HOTFIX" ;;' \
  '  *commit.message*) echo "$STUB_MESSAGES" ;;' \
  '  */compare/p1...*) echo "$STUB_P1" ;;' \
  '  */compare/p2...*) echo "$STUB_P2" ;;' \
  "  */commits/$HEAD\\ --jq*)"' printf "%s\n" $STUB_PARENTS ;;' \
  '  "api /repos/o/r --jq"*) echo "$STUB_DEFAULT" ;;' \
  '  *"/commits?"*) printf "%s\n" $STUB_AUTHORS ;;' \
  '  */issues/7/comments*) jq -nc --arg b "$STUB_COMMENT" "[{id: 1, user: {type: \"Bot\", login: \"github-actions[bot]\"}, body: (\"<!-- dodi-sticky: deps-verify -->\\n\" + \$b)}]" ;;' \
  '  */compare/develop...*) echo "{\"files\":[]}" ;;' \
  '  */statuses*) jq -c ".[]" <<<"$STUB_STATUSES" ;;' 'esac' > "$WORK/bin/gh"
chmod +x "$WORK/bin/gh"
# run LABELS AUTHORS CHECK REVIEW AGE [VAR=value ...]. The defaults are a
# mergeable deps PR into develop (the default branch), whose head has parents p1
# and p2 that sit in place; trailing assignments override them, as in decide.
# REVIEW is posted by the org App (app[bot]), AGE by Renovate.
run() {
  : > "$WORK/calls"; : > "$WORK/out"
  local labels="$1" authors="$2" check="$3"
  local statuses; statuses=$(sts ${4:+"$(st 'review / verdict' "$4" 'app[bot]' 1)"} ${5:+"$(st renovate/stability-days "$5" 'renovate[bot]' 2)"})
  shift 5
  env -i PATH="$WORK/bin:$PATH" STUB_CALLS="$WORK/calls" STUB_CHECK="$check" STUB_STATUSES="$statuses" STUB_AUTHORS="$authors" \
    STUB_DEFAULT=develop STUB_PARENTS='p1 p2' STUB_P1=ahead STUB_P2=ahead STUB_COMMENT="**deps:verified** r"$'\n'"<!-- deps-head: $HEAD -->" \
    MERGEABLE=clean BASE_REF=develop DEFAULT_BRANCH=develop \
    POLICY=deps REPO=o/r PR=7 SHA="$HEAD" LABELS="$labels" TITLE='chore(deps): update x' KILL='' APP_BOT='app[bot]' \
    REQUIRED_CHECK='checks / PR Checks' ALLOWED_AUTHORS='renovate[bot],dependabot[bot],github-actions[bot]' \
    GITHUB_OUTPUT="$WORK/out" "$@" "$HERE/gate.sh" run > /dev/null 2>&1
}
run '["deps:fixed","deps:patch"]' 'renovate[bot] github-actions[bot]' success success ''
check "run: a fixed, approved patch by allowed authors merges"   grep -qx 'merge=true' "$WORK/out"
check "run: the check name is URL-encoded"                       grep -qF 'check_name=checks%20%2F%20PR%20Checks' "$WORK/calls"
run '["deps:verified","deps:minor"]' 'renovate[bot] someone' success '' ''
check "run: a stranger's commit stops it"                        grep -qx 'reason=a commit is by an author this policy does not merge: someone' "$WORK/out"
run '["deps:minor"]' 'renovate[bot]' success success ''
check "run: no verdict label reads nothing else"                 bash -c '! grep -qE "check-runs|commits|status" "$1"' _ "$WORK/calls"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' ''
check "run: verified reads the check and the statuses once"     bash -c 'grep -q check-runs "$1" && [ "$(grep -c "/status" "$1")" = 1 ]' _ "$WORK/calls"
check "run: and merges"                                          grep -qx 'merge=true' "$WORK/out"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' '' STUB_COMMENT="**deps:verified** r"$'\n'"<!-- deps-head: ${HEAD/abc/abd} -->"
check "run: a verdict on an older commit holds"                  bash -c 'grep -qx merge=false "$1" && grep -q "^reason=deps-verify has no verified verdict for this commit yet" "$1"' _ "$WORK/out"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' '' STUB_COMMENT="**deps:needs-manual** r"$'\n'"<!-- deps-head: $HEAD -->"
check "run: a needs-manual verdict holds beside an old label"    grep -qx merge=false "$WORK/out"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' '' STUB_FAIL=/issues/7/comments
check "run: and so does a verdict that cannot be read"           bash -c 'grep -qx merge=false "$1" && grep -q "^reason=could not read which commit" "$1"' _ "$WORK/out"
run '["deps:verified","deps:minor"]' 'renovate[bot]' failure '' ''
check "run: the comment is not read for a red check"             bash -c '! grep -q comments "$1"' _ "$WORK/calls"
run '["deps:verified","deps:patch"]' 'renovate[bot]' success '' pending
check "run: a pending stability-days status holds the merge"     grep -qx 'merge=false' "$WORK/out"
# A read that fails holds: a hold, an author or a kill switch may be behind it.
run '["deps:verified","deps:patch"]' 'renovate[bot]' success '' pending STUB_FAIL=/statuses
check "run: unread statuses hold the merge"                      bash -c 'grep -qx merge=false "$1" && grep -q "^reason=could not read the commit statuses" "$1"' _ "$WORK/out"
run '["deps:verified","deps:patch"]' 'someone' success '' '' 'STUB_FAIL=/commits?'
check "run: unread commit authors hold it"                       bash -c 'grep -qx merge=false "$1" && grep -q "^reason=could not read the commit authors" "$1"' _ "$WORK/out"
run '["deps:verified","deps:patch"]' '' success '' ''
check "run: and so does an empty list of them"                   grep -qx merge=false "$WORK/out"
run '["agent:iterate"]' 'app[bot]' success success '' POLICY=factory STUB_FAIL=/issues/1/labels
check "run: an issue whose labels cannot be read holds"          bash -c 'grep -qx merge=false "$1" && grep -q "^reason=could not read the labels of issue #1" "$1"' _ "$WORK/out"
run '["deps:verified","deps:patch"]' 'renovate[bot]' success '' '' KILL=False
check "run: the kill switch works whatever its case"             grep -qx "reason=the kill switch is 'false'" "$WORK/out"
run '["deps:verified","deps:patch"]' 'renovate[bot]' success '' success MERGEABLE=dirty
check "run: a conflicted PR asks for a rebase"                   grep -qx 'rebase=true' "$WORK/out"
run '["deps:fixed","deps:patch"]' 'renovate[bot]' success success success
check "run: the review is read from the same status read"        grep -qx 'merge=true' "$WORK/out"
check "run: from the statuses list, which names each creator"    grep -q "/commits/$HEAD/statuses" "$WORK/calls"
run '["deps:fixed","deps:patch"]' 'renovate[bot]' success success '' APP_BOT='other[bot]'
check "run: an approval the App did not post is held"            grep -q '^reason=deps:fixed waits for review / verdict to approve (it is missing) (not counted: review / verdict by app\[bot\]; only other\[bot\] posts these)$' "$WORK/out"

# The default branch arrives from pr-facts, and is read only when it is empty.
# backmerge reads the head's parents and compares each, and no commit authors.
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' ''
check "run: deps takes the default branch it is given"           bash -c '! grep -q -- "^api /repos/o/r --jq" "$1"' _ "$WORK/calls"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' '' DEFAULT_BRANCH=
check "run: an empty default branch is read from the API"        grep -q -- '^api /repos/o/r --jq' "$WORK/calls"
check "run: and then merges"                                     grep -qx 'merge=true' "$WORK/out"
run '["deps:verified","deps:minor"]' 'renovate[bot]' success '' '' BASE_REF=main
check "run: deps into main (not the default) is held"            grep -qx 'merge=false' "$WORK/out"
check "run: and says why"                                        grep -q '^reason=a dependency update into main waits for a person' "$WORK/out"

# bm [VAR=value ...]: a back-merge from chore/backmerge-v1.2.3, no labels or statuses.
bm() { run '[]' '' success '' '' POLICY=backmerge HEAD_REF=chore/backmerge-v1.2.3 "$@"; }
bm
check "run: a clean back-merge merges"                           grep -qx 'merge=true' "$WORK/out"
check "run: it compares each parent with its branch"             bash -c 'grep -q "compare/p1...develop" "$1" && grep -q "compare/p2...main" "$1"' _ "$WORK/calls"
check "run: it reads the check but no commit authors"            bash -c 'grep -q check-runs "$1" && ! grep -q "pulls/7/commits" "$1"' _ "$WORK/calls"
bm STUB_P1=identical STUB_P2=identical
check "run: parents equal to the branch heads merge"             grep -qx 'merge=true' "$WORK/out"
bm STUB_P1=diverged
check "run: a first parent outside the base is held"             grep -qx 'merge=false' "$WORK/out"
bm STUB_P2=diverged
check "run: a second parent outside the release is held"         grep -qx 'merge=false' "$WORK/out"
bm STUB_PARENTS=p1
check "run: a one-parent head is held"                           grep -qx 'merge=false' "$WORK/out"
bm STUB_CHECK=failure
check "run: a failed check holds it"                             grep -qx 'merge=false' "$WORK/out"
bm HEAD_REF=fix/security-x
check "run: another head branch reads no parents"                bash -c '! grep -q "commits/abc --jq" "$1"' _ "$WORK/calls"
check "run: and is held"                                         grep -qx 'merge=false' "$WORK/out"
bm BASE_REF=main
check "run: a base that is not the default reads no parents"     bash -c '! grep -q "commits/abc --jq" "$1"' _ "$WORK/calls"
check "run: and is held too"                                     grep -qx 'merge=false' "$WORK/out"

# hf [VAR=value ...]: a security patch from fix/security-x into main, on a repo
# with the lane enabled, a fix commit and an approving review.
APPROVED=$(sts "$(st 'review / verdict' success 'app[bot]' 1)")
hf() { run '[]' 'someone' success '' '' POLICY=hotfix BASE_REF=main HEAD_REF=fix/security-x TITLE='fix: patch x' \
         STUB_HOTFIX=enabled STUB_MESSAGES='["fix: patch x"]' STUB_STATUSES="$APPROVED" "$@"; }
hf
check "run: an approved lane PR merges"                          grep -qx 'merge=true' "$WORK/out"
check "run: it derives the lane verdict from the live PR"        bash -c 'grep -q custom_properties "$1" && grep -q "commit.message" "$1"' _ "$WORK/calls"
check "run: and reads no commit authors"                         bash -c '! grep -q "author.login" "$1"' _ "$WORK/calls"
hf STUB_HOTFIX=disabled
check "run: a repo without the lane is held"                     grep -q "^reason=target-guard's verdict is reject, not lane: a security patch cannot target" "$WORK/out"
hf STUB_MESSAGES='["feat: x"]'
check "run: a feature commit on the patch is held"               grep -q "^reason=target-guard's verdict is reject, not lane: .*a commit is a feature" "$WORK/out"
hf TITLE='chore: x'
check "run: a non-fix title is held"                             grep -qx 'merge=false' "$WORK/out"
hf STUB_STATUSES='[]'
check "run: an unreviewed lane PR asks for a review"             bash -c 'grep -qx merge=false "$1" && grep -qx review-wanted=true "$1"' _ "$WORK/out"
hf MERGEABLE=dirty
check "run: a conflicted lane PR is held for the conflict"       grep -qx 'reason=the security patch conflicts with main: a person resolves it' "$WORK/out"
hf KILL=false
check "run: the kill switch off reads nothing"                   test ! -s "$WORK/calls"
check "run: and the switch holds it"                            grep -qx "reason=the kill switch is 'false'" "$WORK/out"
hf BASE_REF=develop
check "run: a patch into develop reads no lane property"         bash -c '! grep -q custom_properties "$1"' _ "$WORK/calls"
check "run: and is held"                                         grep -qx 'merge=false' "$WORK/out"

# sy [VAR=value ...]: the App's pure, approved sync into develop.
PURE=$(sts "$(st 'review / verdict' success 'app[bot]' 1)" "$(st 'standards / verify' success 'app[bot]' 2)" "$(st 'standards / render' success 'app[bot]' 3)")
sy() { run '[]' 'app[bot]' success '' '' POLICY=standards-sync HEAD_REF=chore/standards-sync AUTHOR='app[bot]' APP_BOT='app[bot]' \
         STUB_STATUSES="$PURE" "$@"; }
sy
check "run: a pure, approved sync merges"                        grep -qx 'merge=true' "$WORK/out"
sy STUB_AUTHORS='app[bot] github-actions[bot]'
check "run: a sync allows the App alone as a commit author"      grep -qxF 'reason=a commit is by an author this policy does not merge: github-actions[bot]' "$WORK/out"
sy STUB_STATUSES="$(sts "$(st 'standards / verify' success 'app[bot]' 1)" "$(st 'standards / render' failure 'app[bot]' 2)")"
check "run: an agent-touched sync is held, and asks for a review" bash -c 'grep -qx merge=false "$1" && grep -qx review-wanted=true "$1"' _ "$WORK/out"

# ex STATUSES RUNS [VAR=value ...]: an exact copy, whose head carries those statuses
# and check runs. Only an exact copy reads all of the runs.
run_json() { jq -cn --argjson id "$1" --arg n "$2" --arg c "$3" '{id: $id, name: $n, conclusion: (if $c == "" then null else $c end)}'; }
EXACT=$(sts "$(st 'standards / exact' success 'app[bot]' 1)" "$(st 'standards / verify' success 'app[bot]' 2)" "$(st 'standards / render' success 'app[bot]' 3)")
GREEN=$(run_json 1 test success; run_json 2 docs skipped; run_json 3 merge '')
LINT_RED=$(run_json 4 lint failure)
ex() { local s="$1" r="$2"; shift 2; sy STUB_STATUSES="$s" STUB_RUNS="$r" "$@"; }
ex "$EXACT" "$GREEN"
check "run: an exact sync with green checks merges"              grep -qx 'merge=true' "$WORK/out"
check "run: and asks for no review"                              grep -qx 'review-wanted=false' "$WORK/out"
ex "$EXACT" "$GREEN$LINT_RED"
check "run: a red check that is not required holds it"           grep -qx 'reason=an exact copy merges without a review only when nothing on its head is red, and this is: lint' "$WORK/out"
ex "$EXACT" "$GREEN$LINT_RED$(run_json 5 lint success)"
check "run: a red run that a newer one replaced does not"        grep -qx 'merge=true' "$WORK/out"
ex "$(jq -c --argjson s "$(st 'evidence / gate' failure someone 9)" '. + [$s]' <<<"$EXACT")" "$GREEN"
check "run: a red status holds it, whoever posted it"            bash -c 'grep -qx merge=false "$1" && grep -q "evidence / gate$" "$1"' _ "$WORK/out"
ex "$EXACT" "$GREEN" 'STUB_FAIL=check-runs?per_page'
check "run: unread check runs hold it"                           bash -c 'grep -qx merge=false "$1" && grep -q "^reason=could not read the check runs" "$1"' _ "$WORK/out"
ex "$(jq -c '.[1:]' <<<"$EXACT")" "$GREEN"
check "run: a pure sync that is not exact asks for a review"     bash -c 'grep -qx merge=false "$1" && grep -qx review-wanted=true "$1"' _ "$WORK/out"
check "run: and reads the required check alone"                  bash -c '! grep -q "check-runs?per_page" "$1"' _ "$WORK/calls"

# cr [VAR=value ...]: the App's change PR into develop, recomputed and judged.
JUDGED=$(sts "$(st 'change / recomputed' success 'app[bot]' 1)" "$(st 'judge / verdict' success 'app[bot]' 2)")
cr() { run '[]' 'app[bot]' success '' '' POLICY=change-request HEAD_REF=change-request/0d1e AUTHOR='app[bot]' APP_BOT='app[bot]' \
         STUB_STATUSES="$JUDGED" "$@"; }
cr
check "run: a recomputed, judged change merges"                  grep -qx 'merge=true' "$WORK/out"
check "run: it reads the check, the authors and the statuses"    bash -c 'grep -q check-runs "$1" && grep -q "pulls/7/commits" "$1" && grep -q "/statuses" "$1"' _ "$WORK/calls"
cr STUB_AUTHORS='app[bot] github-actions[bot]'
check "run: a change allows the App alone as a commit author"    grep -qxF 'reason=a commit is by an author this policy does not merge: github-actions[bot]' "$WORK/out"
cr STUB_STATUSES="$(sts "$(st 'change / recomputed' success 'app[bot]' 1)" "$(st 'change / judge-skipped' success 'app[bot]' 3)")"
check "run: a change the owner let skip the judge merges"        grep -qx 'merge=true' "$WORK/out"
cr KILL=false
check "run: frozen reads nothing"                                test ! -s "$WORK/calls"
check "run: and holds it"                                        grep -qx "reason=the kill switch is 'false'" "$WORK/out"
cr HEAD_REF=feat/x
check "run: another head reads no evidence"                      bash -c '! grep -qE "check-runs|statuses" "$1"' _ "$WORK/calls"
cr AUTHOR=someone
check "run: someone else's PR reads no evidence"                 bash -c '! grep -qE "check-runs|statuses" "$1"' _ "$WORK/calls"
cr APP_BOT=
check "run: no App login reads no evidence and is held"          bash -c '! grep -qE "check-runs|statuses" "$1" && grep -qx merge=false "$2"' _ "$WORK/calls" "$WORK/out"

run '["backmerge:regenerated"]' '' success success '' POLICY=backmerge HEAD_REF=chore/backmerge-v1.2.3
check "run: an approved regenerated back-merge merges"           grep -qx 'merge=true' "$WORK/out"
run '["backmerge:regenerated"]' '' success '' '' POLICY=backmerge HEAD_REF=chore/backmerge-v1.2.3
check "run: an unreviewed one is held, and asks for a review"    bash -c 'grep -qx merge=false "$1" && grep -qx review-wanted=true "$1"' _ "$WORK/out"

# tick: the rebase request's edit to Renovate's PR body.
tick() { printf '%b' "$1" | "$HERE/gate.sh" tick; }
got=$(tick 'notes\n - [ ] <!-- rebase-check -->If you want to rebase\nend'); rc=$?
check "tick: an empty box is ticked, nothing else changes"       test "$rc:$got" = "0:notes
 - [x] <!-- rebase-check -->If you want to rebase
end"
tick ' - [x] <!-- rebase-check -->' > /dev/null; rc=$?
check "tick: a ticked box is left, exit 3"                       test "$rc" = 3
tick 'a Dependabot body' > /dev/null; rc=$?
check "tick: no box, exit 4"                                     test "$rc" = 4

# statuses.sh: the one reader merge-gate, the fix loop and request-review share.
S="$HERE/statuses.sh"
app() { "$S" app "$1" "$2" <<<"$3"; }
check "statuses: the newest the App posted wins, whatever the list order" \
  test "$(app 'review / verdict' 'app[bot]' "$(sts "$(st 'review / verdict' success 'app[bot]' 5)" "$(st 'review / verdict' failure 'app[bot]' 2)")")" = success
check "statuses: anyone else's is not read, newer or not" \
  test "$(app 'review / verdict' 'app[bot]' "$(sts "$(st 'review / verdict' success mallory 9)" "$(st 'review / verdict' failure 'app[bot]' 2)")")" = failure
check "statuses: only anyone else's is nothing" \
  test -z "$(app 'review / verdict' 'app[bot]' "$(sts "$(st 'review / verdict' success mallory 9)")")"
check "statuses: with no login nothing counts" \
  test -z "$(app 'review / verdict' '' "$(sts "$(st 'review / verdict' success 'app[bot]' 1)")")"
check "statuses: another context is not read" \
  test -z "$(app 'review / verdict' 'app[bot]' "$(sts "$(st 'judge / verdict' success 'app[bot]' 1)")")"
# read: a stub that answers the raw API page through gh's --jq, or fails.
mkdir -p "$WORK/rbin"
printf '%s\n' '#!/usr/bin/env bash' '[ -n "${RAW:-}" ] || exit 1' \
  'while [ $# -gt 0 ]; do [ "$1" = --jq ] && { jq -c "$2" <<<"$RAW"; exit; }; shift; done' > "$WORK/rbin/gh"
chmod +x "$WORK/rbin/gh"
check "statuses: read lists context, state, creator login and id" \
  test "$(PATH="$WORK/rbin:$PATH" RAW='[{"context":"c","state":"success","creator":{"login":"app[bot]"},"id":3,"url":"u"}]' "$S" read o/r abc)" \
       = '[{"context":"c","state":"success","creator":"app[bot]","id":3}]'
got=$(PATH="$WORK/rbin:$PATH" RAW='' "$S" read o/r abc); rc=$?
check "statuses: a failed read is no statuses, and says so"      test "$rc:$got" = '1:[]'

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
