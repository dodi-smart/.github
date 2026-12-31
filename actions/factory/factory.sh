#!/usr/bin/env bash
# The deterministic half of the agent factory: everything that decides, pushes,
# marks ready or merges. Agents only write files and local commits. This script
# reads fields and statuses and acts on them, and test.sh runs it without a
# runner, with `gh` stubbed.
#
#   factory.sh tier     MODE RISK EFFORT        -> tier=merge|ready|draft
#   factory.sh branch   TYPE NUM TITLE          -> branch=<feat|fix|chore>/<n>-<slug>
#   factory.sh fields   (REPO, ISSUE)           -> state, mode, risk, effort, priority, severity, tier
#   factory.sh state    (REPO, ISSUE, STATE)    -> written: Triage state set to STATE, or why not
#   factory.sh push     (env, see push())       -> pushed, refused, record, sha (round 0)
#   factory.sh holdout  (BASE_SHA, ISSUE)       -> refuse-paths for a fix round,
#                                                  merge-refuse-paths for a merge round
#   factory.sh decide   (env, see decide())     -> action and the facts behind it
#   factory.sh sweep    (REPO)                  -> dirty=<numbers of agent PRs that conflict>,
#                                                  deps=<JSON of fixed dependency PRs gone stale>
#   factory.sh generated < PATHS                -> the paths a dependency update may take from the base
#   factory.sh merge    (BASE_REF, TAKE_GENERATED, TRAILER_KEY or ROUNDS)
#                                               -> base-sha, rounds, refuse-paths, refused, record:
#                                                  merge the base into a PR's checkout
#   factory.sh handoff  REASON... (REPO, PR, APP_TOKEN, REBASE_BOX, RECORD)
#                                               -> a "Branch not updated" comment, and with
#                                                  REBASE_BOX=true Renovate's rebase box ticked
#   factory.sh deps-merge, deps-handoff         -> merge with TAKE_GENERATED=true, handoff with REBASE_BOX=true
#   factory.sh next     (env, see next())       -> action=dispatch|hold, issue, reason
#   factory.sh pick     < FACTS                 -> next's decision from facts already read
#   factory.sh closes   < BODY                  -> the issue number a PR body closes, or nothing
#   factory.sh blockers < BODY                  -> the newest ```blocked-by block, checked, as JSON
#   factory.sh blocker-repos (env, see blocker_repos())
#                                               -> repos: the repos those blockers are in, looked up
#   factory.sh link     (env, see link())       -> linked: the cross-repo blockers triage named, applied
#
# Outputs go to $GITHUB_OUTPUT as key=value lines, and are echoed for the log.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The identity every factory commit carries. claude-code-action commits as this
# by default, and the push step writes each round as it whatever the agent used.
FACTORY_NAME='claude[bot]'
FACTORY_EMAIL='41898282+claude[bot]@users.noreply.github.com'
HOLDOUT_DIR='.factory/holdout.d'   # one list per issue
HOLDOUT='.factory/holdout'         # the old shared list, read only
# The commit status pr-review writes its verdict to: success approve, failure changes.
REVIEW_CONTEXT='review / verdict'
JUDGE_CONTEXT='judge / verdict'
# Which status counts is merge-gate's rule, shared: see statuses.sh.
STATUSES_SH="$HERE/../merge-gate/statuses.sh"
# As in push-round: what git reads and runs does not depend on the checkout.
# shellcheck source=/dev/null  # hk lints the files in batches
. "$HERE/../push-round/clean-git.sh"

out() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; printf '%s=%s\n' "$1" "$2"; }

# ---------------------------------------------------------------------------
# tier: the autonomy ladder. The first row that matches wins, and anything
# unset or unknown is `draft`, the tier that changes nothing.
#   Autonomous, Risk Low, Effort Low                       -> merge
#   Autonomous, Risk Low|Medium, Effort Low|Medium         -> ready
#   everything else                                        -> draft
# ---------------------------------------------------------------------------
tier_of() {
  local mode="$1" risk="$2" effort="$3"
  if [ "$mode" != Autonomous ]; then echo draft; return; fi
  if [ "$risk" = Low ] && [ "$effort" = Low ]; then echo merge; return; fi
  case "$risk/$effort" in
    Low/Medium|Medium/Low|Medium/Medium) echo ready ;;
    *) echo draft ;;
  esac
}

# ---------------------------------------------------------------------------
# branch: a conventional name from the issue type and title. A bug is fix/,
# a feature or improvement is feat/, anything else chore/.
# ---------------------------------------------------------------------------
branch_of() {
  local type="$1" num="$2" title="$3" prefix slug
  case "$type" in
    Bug) prefix=fix ;;
    Feature|Improvement) prefix=feat ;;
    *) prefix=chore ;;
  esac
  slug=$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-40 | sed -E 's/-+$//')
  [ -n "$slug" ] || slug=issue
  echo "$prefix/$num-$slug"
}

# ---------------------------------------------------------------------------
# fields: read the issue's single-select fields, repo-scoped (the App has no
# org permission). A read that fails leaves every field unset. `next` reads the
# same fields for every open issue, through the same fragment and mapping.
# ---------------------------------------------------------------------------
FIELDS_GQL='issueFieldValues(first:50){ nodes{
  ... on IssueFieldSingleSelectValue { name field { ... on IssueFieldSingleSelect { name } } } } }'
# fields: the node's field values as {"Triage state": "Plan ready", ...}
FIELDS_JQ='def fields: [.issueFieldValues.nodes[] | select(.field.name? != null) | {key: .field.name, value: .name}] | from_entries;'
read_fields() {
  local owner="${REPO%%/*}" name="${REPO##*/}" values
  # shellcheck disable=SC2016  # $o/$r/$n are GraphQL variables, not shell
  if values=$(gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){
    repository(owner:$o,name:$r){ issue(number:$n){ createdAt title issueType{ name } '"$FIELDS_GQL"' } } }' \
    -f o="$owner" -f r="$name" -F n="$ISSUE" \
    --jq "$FIELDS_JQ .data.repository.issue | {fields: (fields + {\"Issue type\": (.issueType.name // null)}), created: .createdAt, title} | tojson" 2>/dev/null); then
    F_READ=true
  else
    values='{}'; F_READ=false
  fi
  get() { jq -r --arg f "$1" '.fields[$f] // empty' <<<"$values"; }
  F_STATE=$(get "Triage state"); F_MODE=$(get "Agent mode"); F_RISK=$(get "Risk"); F_EFFORT=$(get "Effort")
  F_PRIORITY=$(get "Priority"); F_SEVERITY=$(get "Severity"); F_TYPE=$(get "Issue type")
  F_CREATED=$(jq -r '.created // empty' <<<"$values"); F_TITLE=$(jq -r '.title // empty' <<<"$values")
}

# ---------------------------------------------------------------------------
# lint_only: true when every job that failed in the PR Checks run failed only
# in `hk check --all`, so the fix is lint or format. The aggregate job named
# PR Checks fails whenever another job does, so it is left out. A failed job
# with no failed step (a timeout, a cancel) is not lint.
# ---------------------------------------------------------------------------
lint_only() {
  [ -n "${1:-}" ] || { echo false; return; }
  gh api --paginate "/repos/$REPO/actions/runs/$1/jobs?per_page=100" --jq '.jobs[]' 2>/dev/null \
    | jq -s '[.[] | select(.conclusion == "failure" and (.name | test("(^|/ )PR Checks$") | not))
              | [.steps[]? | select(.conclusion == "failure") | .name]]
             | length > 0 and all(length > 0 and all(. == "hk check --all"))' 2>/dev/null || echo false
}

# ---------------------------------------------------------------------------
# push: write implement's commits as round 0, ONE commit, to a new branch.
# Fix rounds go through actions/push-round, which pushes to an existing one.
#
# env: BASE_SHA (head before the agent), HEAD_REF, REPO, APP_TOKEN, ISSUE,
#      SUBJECT (used only when it is a conventional commit header),
#      AGENT_EMAILS (newline-separated authors the agent may commit as)
#
# Refused, never forced, when: no App token, a commit carries another author,
# push-round's guard.sh finds a weakened test or a touched gate file (the
# issue's own holdout list excepted, which round 0 must write), or the branch
# already exists.
# ---------------------------------------------------------------------------
push_round() {
  local new others subject first url remote token="${APP_TOKEN:-}"
  # Only clean-git.sh is handed the token.
  unset APP_TOKEN
  isolate_checkout
  git reset -q --hard HEAD   # uncommitted edits are not part of a round
  echo "pushed=false" >> "${GITHUB_OUTPUT:-/dev/null}"
  new=$(git rev-list --count "$BASE_SHA..HEAD")
  # Every refusal also writes `record`, push-round's metadata-only marker, so
  # a refused round 0 is counted the same way as a refused fix round.
  local round_sh="$HERE/../push-round/round.sh"
  refuse() { # KIND WHY [HITS]
    out refused "$2"
    out record "$("$round_sh" record "$1" 0 "${3:-}")"
    echo "::warning title=Round not pushed::$2"; exit 0
  }
  # Committing nothing is no refusal, as in push-round: no record.
  if [ "$new" = 0 ]; then echo "no commits"; out refused "the agent committed nothing"; return 0; fi

  others=$(git log --format='%ae' "$BASE_SHA..HEAD" | grep -vxF -f <(printf '%s\n%s\n' "$FACTORY_EMAIL" "${AGENT_EMAILS:-}" | sed '/^$/d') || true)
  [ -n "$others" ] && refuse author "a commit carries another author: $(printf '%s' "$others" | paste -sd ' ' -)"

  # The same guard as every fix round; push-round owns the rule and its wording.
  local why hits hits_file rc=0 allow=()
  [ -z "${ISSUE:-}" ] || allow=(--allow "^$(printf '%s' "$HOLDOUT_DIR/$ISSUE" | ere_quote)\$")
  hits_file=$(mktemp "${TMPDIR:-/tmp}/guard-hits.XXXXXX")
  why=$(GUARD_HITS="$hits_file" "$HERE/../push-round/round.sh" guard "${allow[@]}" "$BASE_SHA" HEAD) || rc=$?
  hits=$(cat "$hits_file"); rm -f "$hits_file"
  case "$rc" in 0) ;; 1) refuse guard "$why" "$hits" ;; *) refuse guard-error "$why" ;; esac

  first=$(git log --reverse --format='%s' "$BASE_SHA..HEAD" | sed -n 1p)
  subject="${SUBJECT:-}"
  printf '%s' "$subject" | grep -qE '^(feat|fix|chore|docs|refactor|test|perf|ci|build|style)(\([a-z0-9._/-]+\))?!?: [^ ].{0,100}$' \
    || subject="$first"
  local trailers="Factory-Round: 0"
  [ -z "${ISSUE:-}" ] || trailers="$trailers
Factory-Issue: $ISSUE"
  # The agent's own trailers ride after the round's; push-round owns the rule.
  local kept
  kept=$("$round_sh" trailers)
  [ -z "$kept" ] || trailers="$trailers
$kept"
  git reset -q --soft "$BASE_SHA"
  GIT_COMMITTER_NAME="$FACTORY_NAME" GIT_COMMITTER_EMAIL="$FACTORY_EMAIL" \
    git commit -q --author="$FACTORY_NAME <$FACTORY_EMAIL>" -m "$subject" -m "$trailers"
  out sha "$(git rev-parse HEAD)"

  [ -z "$token" ] && refuse token "GH_APP_CLIENT_ID is not set, and a GITHUB_TOKEN push starts no checks"
  url="https://x-access-token:${token}@github.com/${REPO}.git"
  # Read first: inside the test, a failed look-up would read as "no such branch".
  remote=$("$HERE/../push-round/clean-git.sh" ls-remote "$url" "refs/heads/$HEAD_REF")
  [ -z "$remote" ] || refuse exists "branch $HEAD_REF already exists"
  "$HERE/../push-round/clean-git.sh" push -q "$url" "$(git rev-parse HEAD):refs/heads/$HEAD_REF"
  out pushed true
}

# ---------------------------------------------------------------------------
# holdout: the paths a fix round may not touch, as an ERE for push-round's
# refuse-paths. Only the PR's own issue counts: every file .factory/holdout.d/
# $ISSUE lists at BASE_SHA, and the list. A PR opened before the lists moved
# has none, so it gets the lines its round-0 commit added to the old shared
# list, and that file; drop this once no such PR is open. No ISSUE: the old file.
# ---------------------------------------------------------------------------
ere_quote() { sed 's/[][\.^$*+?(){}|]/\\&/g'; }
holdout_paths() {
  local issue="${ISSUE:-}" list="$HOLDOUT" body='' c own=''
  # Whether there is a list comes from the tree, so a list that cannot be read
  # fails the step and is never taken for none.
  own=$(git ls-tree --name-only "$BASE_SHA" -- "$HOLDOUT_DIR/${issue:-none}") || return 1
  if [ -n "$own" ]; then
    list="$HOLDOUT_DIR/$issue"
    body=$(git show "$BASE_SHA:$list") || return 1
  elif [ -n "$issue" ]; then
    # Round 0 is one commit with both trailers; the anchors keep 1 from matching 12.
    c=$(git log -1 --format=%H --all-match --grep='^Factory-Round: 0$' --grep="^Factory-Issue: $issue\$" "$BASE_SHA" 2>/dev/null || true)
    [ -z "$c" ] || body=$(git diff --no-renames --unified=0 "$c^" "$c" -- "$HOLDOUT" 2>/dev/null \
                          | awk '/^@@/ { h = 1; next } h && /^\+/ { print substr($0, 2) }' || true)
  fi
  printf '^(%s)$' "$(printf '%s\n' "$body" "$list" \
    | sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^$/d' | ere_quote | paste -sd '|' -)"
}

# ---------------------------------------------------------------------------
# mergeable_of: the PR's mergeable_state, `dirty` whenever `mergeable` is
# false (a draft reads `draft`, conflict or not). GitHub computes it on first
# read, so a fresh answer is `unknown`: read once more after a short wait.
# Still unknown is no conflict. Args: PR number, the PR json already read.
# ---------------------------------------------------------------------------
MERGEABLE_Q='if .mergeable == false then "dirty" else .mergeable_state // "unknown" end'
mergeable_reread() { gh api "/repos/$REPO/pulls/$1" --jq "$MERGEABLE_Q" 2>/dev/null || echo unknown; }
mergeable_of() {
  local s
  s=$(jq -r "$MERGEABLE_Q" <<<"$2")
  if [ "$s" = unknown ]; then
    sleep "${MERGEABLE_WAIT:-5}"
    s=$(mergeable_reread "$1")
  fi
  printf '%s' "${s:-unknown}"
}

# closes_of < BODY -> the issue a PR body closes, from the first `Closes #n`
# (or Fixes, Resolves). Implement writes it, so this reads our own output.
closes_of() { grep -oiE '(closes|fixes|resolves) #[0-9]+' | sed -n 1p | grep -oE '[0-9]+' || true; }

# set_state: set the issue's `Triage state` to $STATE. implement moves it off
# `Plan ready` when it starts (`Ready for agent`) and to `Blocked` when a run
# opens no PR, so the dispatcher, which picks only `Plan ready`, never starts an
# issue twice without a person. The field and option ids come from the
# repository (a repo-scoped App token gets 403 on /orgs/*). A failed write warns
# and prints why; it never fails the run that is reporting.
set_state() {
  local want="${STATE:-}" resp ids node fid oid
  warn() { echo "::warning::Could not set Triage state to \"$want\" on #$ISSUE: $1"; out written "false: $1"; }
  # shellcheck disable=SC2016  # GraphQL variables, not shell ones
  resp=$(gh api graphql -F n="$ISSUE" -f o="${REPO%%/*}" -f r="${REPO##*/}" \
    -f query='query($o:String!,$r:String!,$n:Int!){ repository(owner:$o,name:$r){ issue(number:$n){ id }
      issueFields(first:50){ nodes{ ... on IssueFieldSingleSelect { id name options{ id name } } } } } }' 2>/dev/null) \
    || { warn "the issue fields could not be read"; return 0; }
  ids=$(jq -r --arg w "$want" '.data.repository as $r | [$r.issueFields.nodes[]? | select(.name == "Triage state")
          | . as $f | .options[]? | select(.name == $w) | "\($r.issue.id) \($f.id) \(.id)"] | first // empty' <<<"$resp" 2>/dev/null) || ids=''
  [ -n "$ids" ] || { warn "the repository has no Triage state option \"$want\""; return 0; }
  read -r node fid oid <<<"$ids"
  gh api graphql -f query="mutation{ setIssueFieldValue(input:{issueId:\"$node\", issueFields:[{fieldId:\"$fid\", singleSelectOptionId:\"$oid\"}]}){ clientMutationId } }" >/dev/null 2>&1 \
    || { warn "the write was refused"; return 0; }
  out written true
}

# The PRs the fix loop never touches, for `decide` and `sweep` alike: a fork, an
# agent:no-touch label, a dependency bot's PR (deps-verify and deps-automerge own
# those; the loop would push agent commits onto a branch Renovate rebases, and
# judge a tier with no issue behind it, so a hand-added label stops here).
# skip_reason PR_JSON NUMBER -> the reason on stdout, or nothing when the PR is the loop's.
skip_reason() {
  local json="$1" pr="$2"
  if [ "$(jq -r '.head.repo.full_name != .base.repo.full_name' <<<"$json")" != false ]; then
    echo "#$pr is from a fork"
  elif jq -e '[(.labels // [])[].name] | index("agent:no-touch")' >/dev/null <<<"$json"; then
    echo "agent:no-touch on #$pr"
  elif [ "$("$HERE/../agent-gate/gate.sh" kind "$(jq -r '.user.login // ""' <<<"$json")")" = dependency ]; then
    echo "#$pr is a dependency-bot PR; deps-verify owns it, not the fix loop"
  fi
}

# ---------------------------------------------------------------------------
# notices SINCE [KEEP]: agent spend, read from the one record of it: the
# `Agent run` notice run-agent writes on its job, parsed by run-agent's own
# notice.jq. Prints one {cost, issue, pr} per notice, cost null when the run was
# unpriced (`cost=?`). Fails when any read fails: missing spend is not zero.
#
# The read is narrow. Only the repo's agent workflows are listed: those whose
# newest runs (five, so one that failed to start hides none) call a shared
# workflow that runs an agent (the ones in this repo
# that call run-agent, read from the files the action's checkout carries). Of
# their completed runs created since SINCE (YYYY-MM-DD), only those KEEP, a jq
# condition on the run, accepts are opened. KEEP may read values the caller
# passes in the environment through $ENV.
#
# The runs are opened in GraphQL batches, by the node id of their check suite:
# GITHUB_TOKEN has 1,000 REST calls an hour for the whole repo, and one call per
# run plus one per annotated job (runner-report annotates nearly every job) can
# spend it in one busy month's read. LATEST is what the REST list defaults to: a
# re-run's newest attempt.
# ---------------------------------------------------------------------------
# A query costs about SUITES * JOBS / 100 points, of the 5,000 an hour a workflow's token
# reported. Agent runs have about five jobs.
readonly BATCH_SUITES=50 BATCH_JOBS=10 BATCH_NOTES=50
# shellcheck disable=SC2016  # $ids is a GraphQL variable, not shell
readonly SUITES_GQL='query($ids:[ID!]!){ nodes(ids:$ids){ ... on CheckSuite{ databaseId
  checkRuns(first:'"$BATCH_JOBS"', filterBy:{checkType:LATEST}){ pageInfo{ hasNextPage }
    nodes{ annotations(first:'"$BATCH_NOTES"'){ pageInfo{ hasNextPage } nodes{ title message } } } } } } }'
notices() {
  local keep="${2:-true}" wf ids id newest suites from to query resp whole s
  wf=$(grep -l 'actions/run-agent' "$HERE"/../../.github/workflows/*.yml 2>/dev/null \
         | sed 's|.*/||; s|\.yml$||' | paste -sd '|' -)
  [ -n "$wf" ] || return 1
  ids=$(gh api --paginate "/repos/$REPO/actions/workflows?per_page=100" --jq '.workflows[].id') || return 1
  # Days since the epoch, one past today so a run made during the read counts.
  from=$(jq -nr --arg d "$1" '$d + "T00:00:00Z" | fromdate / 86400') || return 1
  to=$(( $(date +%s) / 86400 + 1 ))
  # The check suite of each run to open, by node id.
  suites=$(for id in $ids; do
    newest=$(gh api "/repos/$REPO/actions/workflows/$id/runs?per_page=5") || exit 1
    jq -e --arg wf "$wf" 'any(.workflow_runs[].referenced_workflows[]?;
      .path | test("/\\.github/workflows/(" + $wf + ")\\.yml(@|$)"))' <<<"$newest" >/dev/null || continue
    suites_between "$id" "$from" "$to" "$keep" || exit 1
  done) || return 1
  jq -Rnc --argjson n "$BATCH_SUITES" --arg q "$SUITES_GQL" '[inputs | select(. != "")]
    | range(0; length; $n) as $i | {query: $q, variables: {ids: .[$i:$i + $n]}}' <<<"$suites" | while read -r query; do
    resp=$(gh api graphql --input - <<<"$query") || return 1
    # Every annotation, or the id of a suite with more jobs or notes than fit,
    # which is read whole over REST instead. A suite the token cannot see is
    # null, and .nodes[] of null is an error: it is not a run that spent nothing.
    resp=$(jq -c '.data.nodes[] | .databaseId as $id | .checkRuns
      | if any(.pageInfo, .nodes[].annotations.pageInfo; .hasNextPage) then $id // error("no suite id")
        else .nodes[].annotations.nodes[] end' <<<"$resp") || return 1
    jq -c 'objects' <<<"$resp"
    whole=$(jq 'numbers' <<<"$resp")
    for s in $whole; do suite_annotations "$s" || return 1; done
  done | jq -r 'select(.title == "Agent run") | .message' | jq -Rc -f "$HERE/../run-agent/notice.jq"
}
# suites_between WORKFLOW FROM TO KEEP: the check suites of its completed runs
# created on the days FROM to TO. GitHub returns at most 1,000 runs for one
# filtered list and cuts the rest off without saying so, so a range that holds
# more is read in halves, and one day that does fails the read.
suites_between() {
  local page=1 created resp total mid
  created=$(jq -nr --argjson a "$2" --argjson b "$3" '[$a, $b] | map(. * 86400 | strftime("%Y-%m-%d")) | join("..")') || return 1
  while :; do
    resp=$(gh api "/repos/$REPO/actions/workflows/$1/runs?created=$created&status=completed&exclude_pull_requests=true&per_page=100&page=$page") || return 1
    total=$(jq '.total_count' <<<"$resp") || return 1
    is_num "$total" || return 1
    if [ "$total" -gt 1000 ]; then
      [ "$2" -lt "$3" ] || return 1
      mid=$(( ($2 + $3) / 2 ))
      suites_between "$1" "$2" "$mid" "$4" && suites_between "$1" "$(( mid + 1 ))" "$3" "$4"
      return
    fi
    jq -r ".workflow_runs[] | select(.conclusion != \"skipped\" and ($4)) | .check_suite_node_id // error(\"no check suite\")" <<<"$resp" || return 1
    [ $(( page * 100 )) -lt "$total" ] || return 0
    page=$(( page + 1 ))
  done
}
# suite_annotations SUITE: every annotation of one check suite, over REST: a call
# for its jobs and one for each annotated job.
suite_annotations() {
  local jobs j
  jobs=$(gh api --paginate "/repos/$REPO/check-suites/$1/check-runs?per_page=100" \
           --jq '.check_runs[] | select((.output.annotations_count // 0) > 0) | .id') || return 1
  for j in $jobs; do
    gh api --paginate "/repos/$REPO/check-runs/$j/annotations?per_page=100" --jq '.[] | {title, message}' || return 1
  done
}
# tally SELECT < NOTICES -> {usd, runs, unpriced, note} over the notices SELECT
# keeps: usd to the cent, and note the clause that names the unpriced runs, so
# they never read as free. decide and pick both word it from here.
tally() {
  jq -sc "[.[] | select($1)]"' | {usd: ([.[].cost // 0] | add // 0 | . * 100 | round / 100), runs: length,
    unpriced: ([.[] | select(.cost == null)] | length)}
    | .note = (if .unpriced == 0 then "" else "; \(.unpriced) unpriced run\(if .unpriced == 1 then " is" else "s are" end) not in that sum" end)'
}
is_num() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

# ---------------------------------------------------------------------------
# decide: what the fix loop does next for one PR. Reads everything live, so a
# re-run decides from the state now, never from the event that started it.
#
# env: REPO, PR (may be empty), EVENT_SHA (the commit the event was about; may be
#      empty), MAX_ROUNDS, APP_BOT (the org App's login, `<app-slug>[bot]`),
#      MAX_COST_USD (the issue's agent spend at which it gives up; empty: no cap)
#
# Before a round (update, fix-ci, fix-review) it gives up at MAX_ROUNDS fix
# rounds, or once the agent spend of the PR's issue (its notices plus the PR's;
# the PR's alone with no issue) reaches MAX_COST_USD. Unpriced runs add nothing
# and the reason names them. A spend it cannot read gives up too (fail closed).
# The cost cap writes no field: it never demotes a tier.
#
# The verdict is the newest `review / verdict` the org App posted on the head,
# read through merge-gate's statuses.sh. The same context from anyone else is
# no verdict, so it cannot steer the loop; with no APP_BOT none counts.
#
# MERGEABLE_WAIT: seconds to wait before the one re-read of a mergeable state
#      GitHub has not computed yet (default 5)
#
# action: stop | update | fix-ci | fix-review | ready | review | judge | land | handoff | give-up
#   judge is an approved merge-tier PR whose issue is not a Chore and whose head
#   has no judge verdict: add agent:judge. A Chore lands on the review alone.
#   update is a PR GitHub reports as conflicting with its base: no PR Checks run
#   on it, so no event would ever reach the loop. It is judged before the checks.
# ---------------------------------------------------------------------------
decide() {
  local pr="${PR:-}" json state draft labels head ref base body issue rounds checks run_id verdict tier skip
  # note: what capped learnt about spend, carried by every reason after it.
  local note=''
  finish() { out action "$1"; out reason "$2$note"; exit 0; }

  if [ -z "$pr" ] && [ -n "${EVENT_SHA:-}" ]; then
    pr=$(gh api "/repos/$REPO/commits/$EVENT_SHA/pulls" \
           --jq "[.[] | select(.state == \"open\" and .head.sha == \"$EVENT_SHA\")][0].number // empty" 2>/dev/null || true)
  fi
  [ -n "$pr" ] || finish stop "no open pull request for ${EVENT_SHA:-this event}"
  out number "$pr"

  json=$(gh api "/repos/$REPO/pulls/$pr") || finish stop "could not read #$pr"
  state=$(jq -r .state <<<"$json"); draft=$(jq -r .draft <<<"$json")
  labels=$(jq -c '[.labels[].name]' <<<"$json")
  head=$(jq -r .head.sha <<<"$json"); base=$(jq -r .base.ref <<<"$json")
  body=$(jq -r '.body // ""' <<<"$json")
  ref=$(jq -r .head.ref <<<"$json")
  out head-sha "$head"; out head-ref "$ref"; out base-ref "$base"

  [ "$state" = open ] || finish stop "#$pr is $state"
  skip=$(skip_reason "$json" "$pr")
  [ -z "$skip" ] || finish stop "$skip"
  grep -q '"agent:iterate"' <<<"$labels" || finish stop "#$pr does not carry agent:iterate"
  if [ -n "${EVENT_SHA:-}" ] && [ "$EVENT_SHA" != "$head" ]; then
    finish stop "the event was for $EVENT_SHA, and #$pr has moved to $head"
  fi

  # The issue the PR closes. Implement writes `Closes #n` itself, so this is a
  # read of our own output, not a guess at a person's wording.
  issue=$(printf '%s' "$body" | closes_of)
  out issue "${issue:-}"
  F_STATE=''; F_MODE=''; F_RISK=''; F_EFFORT=''; F_PRIORITY=''; F_SEVERITY=''; F_TYPE=''; F_CREATED=''; F_TITLE=''
  if [ -n "$issue" ]; then
    # A kill switch that cannot be read holds, as an unreadable spend does.
    local issue_labels
    issue_labels=$(gh api "/repos/$REPO/issues/$issue/labels?per_page=100" --jq '[.[].name]' 2>/dev/null) \
      || finish stop "could not read the labels of issue #$issue"
    ! grep -q '"agent:no-touch"' <<<"$issue_labels" || finish stop "agent:no-touch on issue #$issue"
    ISSUE="$issue" read_fields
  fi
  tier=$(tier_of "$F_MODE" "$F_RISK" "$F_EFFORT")
  out tier "$tier"
  # The model policy reads these. See actions/pick-model.
  out risk "$F_RISK"; out effort "$F_EFFORT"; out priority "$F_PRIORITY"; out severity "$F_SEVERITY"; out type "$F_TYPE"

  # Every round number on the branch, in commit order: rounds after 0 are fix
  # rounds, and the last one says whether the head is a fix round.
  # Unread is not zero: the round cap would start over.
  local nums last
  nums=$(gh api --paginate "/repos/$REPO/pulls/$pr/commits?per_page=100" --jq '.[].commit.message' 2>/dev/null) \
    || finish stop "could not read the commits of #$pr"
  nums=$(sed -n 's/^Factory-Round: \([0-9][0-9]*\)$/\1/p' <<<"$nums")
  rounds=$(printf '%s\n' "$nums" | awk '$1 > 0' | grep -c . || true)
  last=$(printf '%s\n' "$nums" | tail -n 1)
  out rounds "$rounds"

  # capped WHY: give up before another round when the round cap or the cost cap
  # is reached. The spend is read only here, before a round that would add to
  # it, and sets `note`, which the round's reason carries.
  # The runs that can hold this issue's notices: those on the PR's branch (review,
  # a labelled round), those titled with the issue (triage, implement, which run
  # on `issues` before the PR exists) or with the PR (a comment on it runs on
  # `issue_comment` with the default branch), and the fix rounds, which run on
  # `workflow_run` with the default branch and no PR on the run, so every one
  # since the PR opened. A spend it cannot read gives up: the cap is a breaker,
  # and a breaker that cannot see fails closed, as the dispatcher does.
  capped() {
    [ "$rounds" -ge "${MAX_ROUNDS:-3}" ] && finish give-up "$1 after $rounds fix rounds"
    local cap="${MAX_COST_USD:-}" since="$F_CREATED" who="issue #$issue" t usd runs over opened
    # shellcheck disable=SC2016  # $ENV is jq's, read inside notices
    local keep='.head_branch == $ENV.KEEP_REF
      or (.display_title != "" and (.display_title == $ENV.KEEP_PR_TITLE or .display_title == $ENV.KEEP_TITLE))
      or (.event == "workflow_run" and .created_at >= $ENV.KEEP_SINCE)'
    [ -n "$cap" ] || return 0
    is_num "$cap" || { note="; max-cost-usd \"$cap\" is not a number, so no cost cap applies"; return 0; }
    opened=$(jq -r '.created_at // ""' <<<"$json")
    [ -n "$issue" ] || { who="#$pr"; since="$opened"; }
    if [ -z "$since" ] || ! t=$(KEEP_REF="$ref" KEEP_PR_TITLE="$(jq -r '.title // ""' <<<"$json")" KEEP_TITLE="$F_TITLE" KEEP_SINCE="$opened" notices "${since%%T*}" "$keep" 2>/dev/null \
         | tally "(.issue != null and .issue == ${issue:-null}) or .pr == $pr"); then
      out breaker cost
      finish give-up "$1, and the agent spend of $who could not be read, so the cost cap cannot be checked"
    fi
    IFS=$'\t' read -r usd runs over note < <(jq -r --argjson c "$cap" '[.usd, .runs, .usd >= $c, .note] | @tsv' <<<"$t")
    if [ "$over" = true ]; then
      out breaker cost
      finish give-up "$1, and $who has spent $usd USD of its $cap USD cap over $runs agent run$([ "$runs" = 1 ] || echo s)"
    fi
    [ -z "$note" ] || note="; $who has spent $usd USD of $cap$note"
  }

  # Only `dirty` is a conflict; behind, blocked, unstable and a state GitHub has
  # not computed are left to the rules below.
  local mstate
  mstate=$(mergeable_of "$pr" "$json")
  out mergeable-state "$mstate"
  if [ "$mstate" = dirty ]; then
    capped "the branch conflicts with its base"
    finish update "the branch conflicts with $base"
  fi

  # PR Checks is the one required context. The caller's job prefixes its name
  # ("<job> / PR Checks"), so match the end. The newest run on the head wins.
  checks=$(gh api "/repos/$REPO/commits/$head/check-runs?per_page=100" \
             --jq '[.check_runs[] | select(.name | test("(^|/ )PR Checks$"))] | sort_by(.started_at) | last // empty
                   | "\(.status) \(.conclusion // "none") \(.details_url // "")"' 2>/dev/null) \
    || finish stop "could not read PR Checks on $head"
  run_id=$(printf '%s' "$checks" | grep -oE '/actions/runs/[0-9]+' | grep -oE '[0-9]+' || true)
  out run-id "${run_id:-}"
  local statuses judge
  statuses=$("$STATUSES_SH" read "$REPO" "$head" 2>/dev/null) || finish stop "could not read the statuses of $head"
  verdict=$("$STATUSES_SH" app "$REVIEW_CONTEXT" "${APP_BOT:-}" <<<"$statuses" 2>/dev/null || true)

  # A draft on the ready or merge tier is marked ready unless PR Checks is
  # red. Most callers skip PR Checks on drafts, so waiting for green there
  # would wait forever; ready_for_review starts both checks and review.
  if [ "$draft" = true ] && { [ "$tier" = merge ] || [ "$tier" = ready ]; }; then
    case "$checks" in
      completed\ failure*|completed\ timed_out*) ;;
      *) finish ready "tier $tier, and PR Checks is not red" ;;
    esac
  fi

  case "$checks" in
    '') finish stop "PR Checks has not reported on $head" ;;
    completed\ success*) ;;
    completed\ failure*|completed\ timed_out*)
      capped "PR Checks is red"
      # Only a first round can go to the lint model, so later rounds skip the read.
      [ "$rounds" -eq 0 ] && [ "$(lint_only "$run_id")" = true ] && out signals lint-only
      finish fix-ci "PR Checks failed on $head" ;;
    completed*) finish stop "PR Checks ended ${checks#completed } on $head; nothing to fix" ;;
    *) finish stop "PR Checks is still running on $head" ;;
  esac

  [ "$draft" = true ] && finish stop "checks are green; tier draft, so a person marks it ready"
  case "$verdict" in
    success)
      [ "$tier" = merge ] || finish handoff "review approved $head; tier $tier stops here for a person"
      # Only a Chore lands on the review alone; any other type, or none, also
      # needs the judge. merge-gate enforces the same rule.
      [ "$F_TYPE" = Chore ] && finish land "checks green and review approved $head"
      judge=$("$STATUSES_SH" app "$JUDGE_CONTEXT" "${APP_BOT:-}" <<<"$statuses" 2>/dev/null || true)
      case "$judge" in
        success) finish land "checks green, review and judge approved $head" ;;
        failure)
          capped "the judge asked for changes"
          finish fix-review "the judge asked for changes on $head" ;;
        error) finish handoff "the judge did not answer on $head; a person decides" ;;
        pending) finish stop "the judge is reading $head" ;;
        *)
          grep -q '"agent:judge"' <<<"$labels" && finish stop "the judge was already asked on #$pr"
          finish judge "review approved $head; a ${F_TYPE:-untyped} issue also needs the judge" ;;
      esac ;;
    failure|error)
      capped "review asked for changes"
      finish fix-review "review asked for changes on $head" ;;
    pending) finish stop "review is running on $head" ;;
    *)
      # An agent PR is opened by the App, and pr-review reviews a bot's PR
      # only when a bot asks with agent:review, so ready_for_review starts no
      # review. Ask for every head with no verdict, once.
      grep -q '"agent:review"' <<<"$labels" && finish stop "review already requested on #$pr"
      finish review "no review verdict on round ${last:-0}" ;;
  esac
}

# ---------------------------------------------------------------------------
# sweep: the open agent PRs that conflict with their base, as `dirty` numbers.
# It only lists; the caller relays each one to `decide`.
#
# It also lists, as `deps` (a JSON array the update-deps job takes as its
# matrix), the dependency-bot PRs deps-verify already fixed (`deps:fixed`)
# that went stale: `dirty` or `behind` their base. Nothing else updates them.
# A conflicted PR gets no PR Checks, so neither deps-verify nor deps-automerge
# ever runs for it again; Renovate rebases outside its schedule only when
# asked, and stops for good once anyone else commits; and `decide` never takes
# a dependency PR (`skip_reason`). Skipped: a fork, `agent:no-touch`,
# `deps:needs-manual` (a person has it), and a PR whose Renovate rebase box is
# already ticked (Renovate is rebuilding it).
#
# env: REPO, MERGEABLE_WAIT, MAX_DEPENDENCY_UPDATES (0 lists no deps)
# Skipped: what `skip_reason` names, the rules `decide` stops on too.
# ---------------------------------------------------------------------------
sweep() {
  local nums n json dirty='' unknown=''
  nums=$(gh api --paginate "/repos/$REPO/issues?state=open&labels=agent:iterate&per_page=100" \
           --jq '.[] | select(.pull_request != null) | .number' 2>/dev/null || true)
  for n in $nums; do
    json=$(gh api "/repos/$REPO/pulls/$n" 2>/dev/null) || continue
    [ -z "$(skip_reason "$json" "$n")" ] || continue
    case "$(jq -r "$MERGEABLE_Q" <<<"$json")" in
      dirty)   dirty="${dirty:+$dirty }$n" ;;
      unknown) unknown="${unknown:+$unknown }$n" ;;
    esac
  done
  # One wait for all of them: the first read started GitHub's computation.
  if [ -n "$unknown" ]; then
    sleep "${MERGEABLE_WAIT:-5}"
    for n in $unknown; do
      [ "$(mergeable_reread "$n")" != dirty ] || dirty="${dirty:+$dirty }$n"
    done
  fi
  out dirty "$dirty"
  sweep_deps
}

sweep_deps() {
  # max-dependency-updates 0: update-deps is off, so nothing is listed or read.
  [ "${MAX_DEPENDENCY_UPDATES:-1}" != 0 ] || { out deps '[]'; return 0; }
  local cand n login json st rc items='' unknown=''
  local item='{number, "head-ref": .head.ref, "head-sha": .head.sha, "base-ref": .base.ref}'
  cand=$(gh api --paginate "/repos/$REPO/issues?state=open&labels=deps:fixed&per_page=100" \
           --jq '.[] | select(.pull_request != null)
                 | select([.labels[].name] | index("deps:fixed") and (index("deps:needs-manual") or index("agent:no-touch") | not))
                 | "\(.number) \(.user.login)"' 2>/dev/null || true)
  while read -r n login; do
    [ -n "$n" ] || continue
    [ "$("$HERE/../agent-gate/gate.sh" kind "$login")" = dependency ] || continue
    json=$(gh api "/repos/$REPO/pulls/$n" 2>/dev/null) || continue
    [ "$(jq -r '.head.repo.full_name == .base.repo.full_name' <<<"$json")" = true ] || continue
    # merge-gate's own reading of the box: exit 3 is already ticked.
    rc=0; "$HERE/../merge-gate/gate.sh" tick >/dev/null 2>&1 <<<"$(jq -r '.body // ""' <<<"$json")" || rc=$?
    if [ "$rc" = 3 ]; then
      echo "#$n: Renovate's rebase box is ticked; it rebuilds the branch"; continue
    fi
    st=$(jq -r "$MERGEABLE_Q" <<<"$json")
    [ "$st" != unknown ] || { unknown="${unknown:+$unknown }$n"; continue; }
    case "$st" in dirty|behind) items+=$(jq -c "$item" <<<"$json")$'\n'; echo "#$n: a fixed dependency PR, $st" ;; esac
  done <<<"$cand"
  # One wait for all of them, as sweep does.
  if [ -n "$unknown" ]; then
    sleep "${MERGEABLE_WAIT:-5}"
    for n in $unknown; do
      json=$(gh api "/repos/$REPO/pulls/$n" 2>/dev/null) || continue
      st=$(jq -r "$MERGEABLE_Q" <<<"$json")
      case "$st" in dirty|behind) items+=$(jq -c "$item" <<<"$json")$'\n'; echo "#$n: a fixed dependency PR, $st" ;; esac
    done
  fi
  out deps "$(printf '%s' "$items" | jq -sc .)"
}

# ---------------------------------------------------------------------------
# generated < PATHS: the conflicted paths a merge of the base into a dependency
# PR may resolve by taking the base's version, because the repo regenerates
# them: marked `linguist-generated` in .gitattributes (read in the checkout),
# or named as generated (`*.gen.*`, `*.generated.*`, `*_generated.*`, a
# `generated/` or `__generated__/` directory). Never a lockfile: only the
# stack's lock command writes one, so a lockfile conflict is Renovate's.
# ---------------------------------------------------------------------------
generated() {
  local p locks
  locks=$(cat "$HERE/../setup-stack/lockfiles.re")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [[ $p =~ $locks ]] && continue
    if [[ $p =~ (^|/)(generated|__generated__)/|[._-]gen(erated)?\.[A-Za-z0-9]+$ ]] \
       || [ "$(git check-attr linguist-generated -- "$p" 2>/dev/null | sed 's/^.*: //')" = true ]; then
      printf '%s\n' "$p"
    fi
  done
}

# ---------------------------------------------------------------------------
# merge: merge origin/BASE_REF into the PR checked out here, as the identity
# git is configured with. pr-iterate's `update` job (an agent PR) and
# `update-deps` job (a stale dependency PR) both call it, then push the merge
# with push-round's merge mode.
#
# With TAKE_GENERATED=true (update-deps), a conflicted file `generated` accepts
# is resolved by taking the base's version, and the merge commit names each
# with a `Deps-Verify-Regenerate:` trailer, so the deps-verify run its push
# starts regenerates them with the repo's own command (the update job has no
# toolchain, and a generated file is the output of code it cannot run).
#
# Any other conflict aborts the merge, commits nothing, and writes `refused`
# (naming the files it would not resolve) and `record`: push-round's
# metadata-only refusal marker, kind `conflict`, so the scorecard counts it.
#
# Writes base-sha (the head before the merge), rounds (the merges already on
# the branch carrying TRAILER_KEY, or ROUNDS when that is empty), refuse-paths
# (the lockfiles, for push-round: a resolution never hand-writes one) and,
# when refused, refused and record.
# ---------------------------------------------------------------------------
# out_lines KEY VALUE: a multi-line output, under a delimiter no value can hold.
out_lines() {
  local d
  d="END_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$1" "$d" "$2" "$d" >> "${GITHUB_OUTPUT:-/dev/null}"
  printf '%s=%s\n' "$1" "$2"
}
merge() {
  local base="${BASE_REF:?BASE_REF is required}" rounds conflicted gen='' others f trailers msg why
  out base-sha "$(git rev-parse HEAD)"
  out refuse-paths "$(cat "$HERE/../setup-stack/lockfiles.re")"
  rounds="${ROUNDS:-0}"
  [ -z "${TRAILER_KEY:-}" ] \
    || rounds=$(git log --format="%(trailers:key=$TRAILER_KEY,valueonly,separator=)" "origin/$base..HEAD" | grep -c . || true)
  out rounds "$rounds"
  if git merge --no-edit --no-ff "origin/$base" >/dev/null 2>&1; then
    echo "merged $base cleanly"; return 0
  fi
  conflicted=$(git diff --name-only --diff-filter=U)
  [ "${TAKE_GENERATED:-}" != true ] || gen=$(generated <<<"$conflicted")
  others=$(grep -vxF -f <(printf '%s\n' "$gen") <<<"$conflicted" || true)
  if [ -z "$conflicted" ] || [ -n "$others" ]; then
    git merge --abort 2>/dev/null || true
    # shellcheck disable=SC2016  # the backticks are markdown, not a substitution
    if [ -z "$conflicted" ]; then why="the merge of \`$base\` failed before any conflict"
    else why="the branch conflicts with \`$base\` in files it does not resolve:"$'\n\n'"$(sed -e 's/`//g' -e 's/.*/- `&`/' <<<"$others")"
    fi
    out_lines refused "$why"
    out record "$("$HERE/../push-round/round.sh" record conflict "$(( rounds + 1 ))")"
    return 0
  fi
  trailers=''
  while IFS= read -r f; do
    if git cat-file -e "origin/$base:$f" 2>/dev/null; then
      git checkout -q --theirs -- "$f"; git add -- "$f"
    else
      git rm -q -- "$f"
    fi
    trailers="${trailers:+$trailers$'\n'}Deps-Verify-Regenerate: $f"
  done <<<"$gen"
  msg=$(sed -n 1p "$(git rev-parse --git-path MERGE_MSG)")
  git commit -q -m "${msg:-Merge origin/$base}" -m "$trailers"
  echo "merged $base, taking the base's version of: $(paste -sd ' ' - <<<"$gen")"
}

# ---------------------------------------------------------------------------
# handoff REASON...: the one "Branch not updated" comment for a PR that `merge`
# and push-round did not bring up to date. The arguments are the reason's
# lines; it names branch-chosen paths, so an HTML comment opener in it is
# escaped and cannot forge a record. The comment is the reason, what happens
# next, the run log, and RECORD (the refusal marker) only when APP_TOKEN is
# set: the org App is the one login a reader trusts a record from.
#
# Next, by default (an agent PR): a person brings it up to date. With
# REBASE_BOX=true (a stale dependency PR): Renovate's rebase box is ticked, the
# same edit merge-gate makes, so Renovate rebuilds the branch from the base;
# that drops the fix round, and deps-verify verifies and fixes the new head
# again. Dependabot has no box, so a person is asked.
# ---------------------------------------------------------------------------
handoff() {
  local why pr_body ticked rc=0 next body
  export GH_TOKEN="${APP_TOKEN:-${GH_TOKEN:-}}"
  why=$(printf '%s\n' "$@")
  why="${why:-the branch could not be brought up to date}"
  why="${why//<!--/'&lt;!--'}"
  # shellcheck disable=SC2016  # the backticks are markdown, not a substitution
  next='A person brings it up to date; the loop has stopped (`agent:iterate` removed).'
  if [ "${REBASE_BOX:-}" = true ]; then
    pr_body=$(gh api "/repos/$REPO/pulls/$PR" --jq '.body // ""' 2>/dev/null) || pr_body=''
    ticked=$("$HERE/../merge-gate/gate.sh" tick <<<"$pr_body") || rc=$?
    case "$rc" in
      0) if jq -n --arg b "$ticked" '{body: $b}' | gh api -X PATCH "/repos/$REPO/pulls/$PR" --input - >/dev/null; then
           next="Renovate's rebase box is ticked: it rebuilds the branch from the base, which drops the fix round, and deps-verify verifies and fixes the new head again."
         else
           next="Ticking Renovate's rebase box failed, so a person brings it up to date."
         fi ;;
      3) next="Renovate's rebase box is already ticked; it rebuilds the branch at its next run." ;;
      *) next="It has no rebase box to tick, so a person brings it up to date." ;;
    esac
  fi
  body="**Branch not updated:** $why"$'\n\n'"$next [Run log](${GITHUB_SERVER_URL:-https://github.com}/$REPO/actions/runs/${GITHUB_RUN_ID:-})"
  [ -z "${APP_TOKEN:-}" ] || [ -z "${RECORD:-}" ] || body="$body"$'\n\n'"$RECORD"
  gh pr comment "$PR" --repo "$REPO" --body "$body" >/dev/null \
    || echo "::warning title=Not told::the hand-off comment on #$PR failed"
}

# ---------------------------------------------------------------------------
# pick: the dispatcher's decision, a pure function of facts. `next` reads the
# facts and test.sh feeds it JSON. The rules, in order, are the README's
# Dispatch section; the kill switch is checked before any fact is read.
#
# facts: {required, cap, ceiling_h, now, budget,
#         spend:  {usd, runs, unpriced, note}         this month's agent spend (tally)
#         prs:    [{number, closes, waiting_since}]   waiting_since: ISO 8601, or null
#         issues: [{number, created, priority, state, mode, labels, blocked}]}
# blocked: the issue's open "blocked by" issues, in any repo of the org
# (GitHub's issue dependencies). One open blocker keeps it from being picked.
# budget: FACTORY_BUDGET_USD, null when unset, which holds.
# An issue implement already started is no longer `Plan ready` (set_state), so
# it is never picked twice without a person.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016  # $f, $n and the rest are jq variables, not shell
PICK_JQ='
def rank: {"Urgent": 0, "High": 1, "Medium": 2, "Low": 3}[. // ""] // 4;
def median: sort | length as $n
  | if $n == 0 then null elif $n % 2 == 1 then .[($n - 1) / 2] else (.[$n / 2 - 1] + .[$n / 2]) / 2 end;
def hold($r): {action: "hold", reason: $r};
. as $f
| $f.spend as $s
| "\($s.usd) USD of the \($f.budget) USD budget this month\($s.note)" as $spent
| [$f.prs[].closes] as $covered
| def has_pr: .number as $n | $covered | index($n) != null;
  def labelled($l): .labels | index($l) != null;
  [$f.issues[] | select(labelled("agent:implement") and (has_pr | not))] as $inflight
| (($f.prs | length) + ($inflight | length)) as $wip
| ([$f.prs[] | select(.waiting_since != null) | ($f.now - (.waiting_since | fromdateiso8601)) / 3600] | median) as $wait
| {wip: $wip, wait: (if $wait == null then "" else ($wait * 10 | floor) / 10 end),
   spend: $s.usd} as $m
| $m + if $f.budget == null then hold("FACTORY_BUDGET_USD is not set: with no monthly budget nothing is dispatched")
  elif $wip >= $f.cap then hold("\($f.prs | length) agent PRs open and \($inflight | length) issues being implemented: the WIP cap is \($f.cap)")
  elif $wait != null and $wait >= $f.ceiling_h then hold("the median review wait is \($m.wait)h: the ceiling is \($f.ceiling_h)h")
  elif $s.usd >= $f.budget then hold("the agent spend has reached \($spent)")
  else
    [$f.issues[]
      | select(.state == $f.required and .mode == "Autonomous"
               and (labelled("agent:no-touch") | not) and (labelled("agent:implement") | not) and (has_pr | not))]
    | ([.[] | select((.blocked // 0) > 0) | "#\(.number)"]) as $waiting
    | [.[] | select((.blocked // 0) == 0)]
    | sort_by([(.priority | rank), .created, .number]) | first
    | if . == null and ($waiting | length) > 0 then hold("\($waiting | join(", ")) \(if ($waiting | length) == 1 then "is" else "are" end) \($f.required) but blocked by an open issue")
      elif . == null then hold("no open issue is \($f.required), Autonomous and untouched")
      else {action: "dispatch", issue: .number,
            reason: "#\(.number) is \($f.required) and Autonomous, Priority \(.priority // "unset"); WIP \($wip) of \($f.cap); spent \($spent)"} end
  end'
# emit DECISION -> the decision's fields as outputs
emit() {
  local k v
  while IFS='=' read -r k v; do out "$k" "$v"; done < <(jq -r '"action=\(.action)", "issue=\(.issue // "")",
    "reason=\(.reason)", "wip=\(.wip)", "review-wait-h=\(.wait)", "spend=\(.spend)"' <<<"$1")
}
pick() { emit "$(jq -c "$PICK_JQ")"; }

# ---------------------------------------------------------------------------
# next: read the facts `pick` decides from, in two GraphQL reads. It only reads;
# the caller applies agent:implement with the App token.
#
# env: REPO, DISPATCH (the FACTORY_DISPATCH variable), WIP_CAP (default 2),
#      WAIT_CEILING_H (default 24), REQUIRED_STATE (default Plan ready, as in
#      issue-implement), APP_BOT (the App's login, `<slug>[bot]`),
#      BUDGET_USD (the FACTORY_BUDGET_USD variable; unset holds before any read),
#      NOW (epoch seconds; the clock by default),
#      ISSUES_TOKEN (for the issue read; it must see every repo a blocker is in)
#
# The month's spend is every `Agent run` notice in the repo since the 1st (UTC),
# read last and only when an issue would be dispatched, since it is the costliest
# read and most runs find nothing to start.
#
# An agent PR is an open PR the App opened whose body says `Closes #n`, which
# implement always writes. One waits for review while it is not a draft and no
# person has reviewed it, since it was last marked ready (or opened). The PRs
# alone at the cap hold before the issues are read. A read that fails holds: a
# dispatcher that cannot see the queue adds nothing.
# ---------------------------------------------------------------------------
next() {
  local dispatch="${DISPATCH:-}" cap="${WIP_CAP:-2}" ceil="${WAIT_CEILING_H:-24}" now="${NOW:-}"
  local required="${REQUIRED_STATE:-Plan ready}" budget="${BUDGET_USD:-}"
  finish() { out action hold; out reason "$1"; exit 0; }
  # The kill switch, before any read.
  [ "$dispatch" = true ] || finish "FACTORY_DISPATCH is \"$dispatch\", not \"true\""
  [[ "$cap" =~ ^[0-9]+$ ]] || finish "wip-cap \"$cap\" is not a whole number"
  is_num "$ceil" || finish "review-wait-ceiling \"$ceil\" is not a number of hours"
  [ -n "${APP_BOT:-}" ] || finish "no agent login: the org App is not configured"
  [ -n "$budget" ] || finish "FACTORY_BUDGET_USD is not set: with no monthly budget nothing is dispatched"
  is_num "$budget" || finish "FACTORY_BUDGET_USD \"$budget\" is not a number of USD"
  [ -n "$now" ] || now=$(date +%s)
  # GraphQL names an App by its slug, with no [bot]. Slugs are [a-z0-9-], so it
  # is safe inside the jq programs below.
  local agent="${APP_BOT%\[bot\]}" owner="${REPO%%/*}" name="${REPO##*/}" n prs issues
  # One object per agent PR. The `Closes #n` match is closes_of's, in jq.
  # shellcheck disable=SC2016  # $c is a jq variable, not shell
  local pr_jq='.data.repository.pullRequests.nodes[]
    | select(.author.__typename == "Bot" and .author.login == "@AGENT@")
    | ([(.body // "") | match("(closes|fixes|resolves) #([0-9]+)"; "i")] | first | .captures[1].string) as $c
    | select($c != null)
    | {number, closes: ($c | tonumber),
       waiting_since: (if .isDraft or any(.reviews.nodes[]; .author.__typename != "Bot" and .author.login != "@AGENT@") then null
                       else (.timelineItems.nodes[0].createdAt // .createdAt) end)}
    | tojson'

  # shellcheck disable=SC2016  # $o/$r/$endCursor are GraphQL variables, not shell
  prs=$(gh api graphql --paginate -f query='query($o:String!,$r:String!,$endCursor:String){
    repository(owner:$o,name:$r){ pullRequests(states:OPEN, first:50, after:$endCursor){
      pageInfo{ hasNextPage endCursor }
      nodes{ number isDraft createdAt body author{ __typename login }
        reviews(first:100){ nodes{ author{ __typename login } } }
        timelineItems(itemTypes:[READY_FOR_REVIEW_EVENT], last:1){ nodes{ ... on ReadyForReviewEvent { createdAt } } } } } } }' \
    -f o="$owner" -f r="$name" --jq "${pr_jq//@AGENT@/$agent}" 2>/dev/null) \
    || finish "could not read the open pull requests"
  prs=$(jq -sc . <<<"$prs")
  n=$(jq length <<<"$prs")
  if [ "$n" -ge "$cap" ]; then out wip "$n"; finish "$n agent PRs open: the WIP cap is $cap"; fi

  # shellcheck disable=SC2016  # $o/$r/$endCursor are GraphQL variables, not shell
  # The issues are read with ISSUES_TOKEN when there is one: a blocker in a repo
  # the read cannot see must still count, so that token sees the whole org.
  issues=$(GH_TOKEN="${ISSUES_TOKEN:-${GH_TOKEN:-}}" gh api graphql --paginate -f query='query($o:String!,$r:String!,$endCursor:String){
    repository(owner:$o,name:$r){ issues(states:OPEN, first:100, after:$endCursor){
      pageInfo{ hasNextPage endCursor }
      nodes{ number createdAt labels(first:50){ nodes{ name } } issueDependenciesSummary{ blockedBy } '"$FIELDS_GQL"'
        } } } }' \
    -f o="$owner" -f r="$name" \
    --jq "$FIELDS_JQ .data.repository.issues.nodes[] | fields as \$v
          | {number, created: .createdAt, labels: [.labels.nodes[].name],
             blocked: (.issueDependenciesSummary.blockedBy // 0),
             state: \$v[\"Triage state\"], mode: \$v[\"Agent mode\"], priority: \$v[\"Priority\"]}
          | tojson" 2>/dev/null) \
    || finish "could not read the open issues"

  local facts spend decision
  facts=$(jq -nc --arg q "$required" --argjson cap "$cap" --argjson c "$ceil" --argjson now "$now" \
     --argjson b "$budget" --argjson prs "$prs" --argjson issues "$(jq -sc . <<<"$issues")" \
     '{required: $q, cap: $cap, ceiling_h: $c, now: $now, budget: $b, spend: {usd: 0, note: ""}, prs: $prs, issues: $issues}')
  # Decided as if nothing was spent: a hold then is a hold whatever the month cost.
  decision=$(jq -c "$PICK_JQ" <<<"$facts")
  if [ "$(jq -r .action <<<"$decision")" != dispatch ]; then
    emit "$(jq -c '.spend = ""' <<<"$decision")"
    return
  fi

  spend=$(notices "$(jq -nr --argjson n "$now" '$n | strftime("%Y-%m-01")')" 2>/dev/null | tally true) \
    || finish "could not read this month's agent spend"

  jq -c --argjson s "$spend" '.spend = $s' <<<"$facts" | pick
}

# ---------------------------------------------------------------------------
# blockers: the newest ```blocked-by block in BODY, checked and normalised, as
# one JSON array on stdout. Triage writes it when the plan needs work in
# another repo first. Each entry names the repo and either the issue there
# (`number`) or the one to file (`title` and a one-line `plan`):
#   [{"repo": "api", "number": 12},
#    {"repo": "api", "title": "feat: refund endpoint", "plan": "POST /refunds"}]
# Every repo must be in REPO's org: a dependency never leaves it. An entry whose
# repo is not a name in the org comes back as {"refused": <the name, quoted and
# cut>}, for the caller to report beside the good ones. Nothing is returned when
# an entry is malformed in any other way, so a half-read block links nothing.
#
# env: REPO
# ---------------------------------------------------------------------------
blockers() {
  local owner="${REPO%%/*}" raw
  raw=$(awk '/^[ \t]*```+[ \t]*blocked-by[ \t]*$/ {on=1; buf=""; next}
             on && /^[ \t]*```+[ \t]*$/ {on=0; last=buf; next}
             on {buf = buf $0 "\n"}
             END {printf "%s", last}')
  [ -n "$raw" ] || { echo '[]'; return 0; }
  # shellcheck disable=SC2016  # $o, $e and the rest are jq variables, not shell
  jq -ce --arg o "$owner" '
    # Whole-string anchors: `$` also matches before a trailing line break.
    def name: (if startswith($o + "/") then .[($o | length) + 1:] else . end)
      | if test("\\A[A-Za-z0-9._-]{1,100}\\z") and . != "." and . != ".." then . else null end;
    def trim: gsub("^\\s+|\\s+$"; "");
    if type != "array" then error("the block is not a JSON array")
    elif length > 20 then error("more than 20 blockers")
    else . end
    | to_entries | map(.key as $i | .value as $e | "blocker \($i + 1)" as $at
      | if ($e | type) != "object" or ($e.repo | type) != "string" then error("\($at): no repo") else . end
      | ($e.repo | name) as $n
      | (if ($e.title | type) == "string" then $e.title | trim else "" end) as $t
      | if $n == null then {refused: ($e.repo[:78] | tojson)}
        elif ($e.number | type) == "number" and $e.number >= 1 and ($e.number | floor) == $e.number
          then {repo: "\($o)/\($n)", number: $e.number}
        elif $e.number != null then error("\($at): number is not an issue number")
        elif $t != "" then {repo: "\($o)/\($n)", title: $t, plan: (($e.plan // "") | tostring)}
        else error("\($at): neither a number nor a title") end)' <<<"$raw"
}

# ---------------------------------------------------------------------------
# blocker_repos: the repos the write token for `link` is minted for. The names
# come from an agent that read text anyone may have written, so the token covers
# only what passes here: a name in REPO's org, on BLOCKER_REPOS when that is set,
# that the App is installed on, and MAX_BLOCKER_REPOS of them at most. GitHub
# refuses the whole mint over one repo the App cannot reach, so every name is
# looked up first. A name that does not pass is reported and stops no other, and
# nothing here fails the job.
#
# env: REPO, ISSUE, PLAN_FILE (what triage wrote), BLOCKER_REPOS (empty allows the
#      org), GH_TOKEN (the org App on every repo, metadata:read)
# outputs: repos (names separated by spaces; empty when none is usable)
# ---------------------------------------------------------------------------
MAX_BLOCKER_REPOS=5
# allowed NAME: whether BLOCKER_REPOS lets a blocker be in NAME, in any case.
allowed() { [ -z "${BLOCKER_REPOS:-}" ] || grep -qixF -- "$1" < <(tr -s '[:space:]' '\n' <<<"$BLOCKER_REPOS"); }
blocker_repos() {
  local owner="${REPO%%/*}" entries refused names name installed found repos='' count=0
  report() { echo "::warning title=blocker-repos::$1"; }
  entries=$(blockers < "$PLAN_FILE") \
    || { report "the blocked-by block for #$ISSUE is not valid; nothing is linked"; out repos ''; return 0; }
  while IFS= read -r refused; do
    [ -z "$refused" ] || report "$refused is not a repository name in $owner; not linked to #$ISSUE"
  done < <(jq -r '.[].refused // empty' <<<"$entries")
  # Once each, whatever the case, in the plan's order.
  names=$(jq -r '.[].repo // empty | sub(".*/"; "")' <<<"$entries" | awk '!seen[tolower($0)]++')
  [ -n "$names" ] || { out repos ''; return 0; }
  installed=$(gh api --paginate '/installation/repositories?per_page=100' --jq '.repositories[].full_name') \
    || { report "the App's repositories could not be read; nothing is linked to #$ISSUE"; out repos ''; return 0; }
  while IFS= read -r name; do
    if ! allowed "$name"; then report "$name is not in blocker-repos; not linked to #$ISSUE"
    elif ! found=$(grep -ixF -m 1 -- "$owner/$name" <<<"$installed"); then report "$name does not exist in $owner, or the App is not installed on it; not linked to #$ISSUE"
    elif [ "$count" -ge "$MAX_BLOCKER_REPOS" ]; then report "$name is over the limit of $MAX_BLOCKER_REPOS repositories; not linked to #$ISSUE"
    else repos="${repos:+$repos }${found#*/}"; count=$((count + 1)); fi
  done <<<"$names"
  out repos "$repos"
}

# ---------------------------------------------------------------------------
# link: apply the blockers triage named on ISSUE as GitHub issue dependencies,
# so the dispatcher, which skips an issue with an open blocker, waits for them.
# Reads the newest plan an agent login posted, and the ```blocked-by block in it.
# A blocker named by title is looked up in its repo by exact title, open or
# closed. One that does not exist is listed in a comment for a person to file:
# no agent step creates an issue. Each new link leaves one
# comment on the blocker pointing at the plan, so the shared work is planned
# once, where it lands, and linked rather than restated.
#
# env: REPO, ISSUE, AUTHORS (space-separated logins whose comments count),
#      BLOCKER_REPOS (repo names a blocker may be in, blocker_repos' output in
#      triage; empty allows the org),
#      GH_TOKEN (the action's token: the org App, issues:write on every repo a
#      blocker may be in)
# outputs: linked (owner/repo#n ...), missing (how many have no issue yet), failed
# ---------------------------------------------------------------------------
link() {
  local authors="${AUTHORS:-claude[bot]}" comments newest url entries brepo num title plan refused bid have missing='' linked='' failed=''
  comments=$(gh api --paginate "/repos/$REPO/issues/$ISSUE/comments?per_page=100" 2>/dev/null | jq -sc 'add // []') \
    || { echo "::warning title=link::could not read the comments on #$ISSUE"; out linked ''; return 0; }
  # The newest agent plan decides, block or not: a re-plan that drops the
  # block links nothing more. A comment with only questions is not a plan.
  # shellcheck disable=SC2016  # $a is a jq variable, not shell
  newest=$(jq -c --arg a "$authors" '[.[] | select((.user.login as $l | $a | split(" ") | index($l))
             and (.body | test("(?m)^#{2,4}\\s+Plan\\s*$|^\\s*```+\\s*blocked-by\\s*$")))]
           | last // {} | {body: (.body // ""), url: (.html_url // "")}' <<<"$comments")
  url=$(jq -r .url <<<"$newest")
  entries=$(jq -r .body <<<"$newest" | blockers) \
    || { echo "::warning title=link::the newest blocked-by block on #$ISSUE is not valid; nothing linked"; out linked ''; out failed block; return 0; }
  [ "$entries" != '[]' ] || { out linked ''; out missing 0; return 0; }

  have=$(gh api "/repos/$REPO/issues/$ISSUE/dependencies/blocked_by?per_page=100" \
           --jq '.[] | "\(.repository_url | sub(".*/repos/"; ""))#\(.number)"' 2>/dev/null || true)
  while IFS= read -r line; do
    eval "$line"   # brepo= num= title= plan= refused=, quoted by jq's @sh
    [ -z "$refused" ] || { failed="${failed:+$failed }$refused:not-a-repo"; continue; }
    # Only the repos the caller allows, so an issue cannot steer a link elsewhere.
    if ! allowed "${brepo#*/}"; then
      failed="${failed:+$failed }$brepo:not-allowed"; continue
    fi
    if [ -z "$num" ]; then
      # One search call, then an exact, case-blind title match.
      # A failed search is a failure, never "missing": that would ask a person to
      # file an issue that may exist. Quotes in the title would end the phrase.
      num=$(gh api search/issues -X GET -f q="repo:$brepo is:issue in:title \"${title//\"/}\"" 2>/dev/null \
              | jq -r --arg t "$title" '[.items[] | select((.title | ascii_downcase) == ($t | ascii_downcase)) | .number] | first // empty') \
        || { failed="${failed:+$failed }$brepo:$title"; continue; }
      # Search indexes with a delay: an issue filed minutes ago is in the
      # newest page of the repo's own list before search sees it.
      [ -n "$num" ] || num=$(gh api "/repos/$brepo/issues?state=all&sort=created&direction=desc&per_page=100" 2>/dev/null \
              | jq -r --arg t "$title" '[.[] | select(.pull_request == null and (.title | ascii_downcase) == ($t | ascii_downcase)) | .number] | first // empty') || num=''
      # No agent step files an issue. A person files it and names
      # its number, or links it by hand; the comment below lists what is missing.
      [ -n "$num" ] || { missing="${missing:+$missing$'\n'}- \`$brepo\`: $title. $plan"; continue; }
    fi
    if grep -qixF "$brepo#$num" <<<"$have"; then linked="${linked:+$linked }$brepo#$num"; continue; fi
    bid=$(gh api "/repos/$brepo/issues/$num" --jq .id 2>/dev/null) || { failed="${failed:+$failed }$brepo#$num"; continue; }
    if gh api -X POST "/repos/$REPO/issues/$ISSUE/dependencies/blocked_by" -F issue_id="$bid" >/dev/null 2>&1; then
      linked="${linked:+$linked }$brepo#$num"
      gh api -X POST "/repos/$brepo/issues/$num/comments" \
        -f body="$REPO#$ISSUE is blocked by this issue and waits for it to close. Plan the shared work here; that issue's plan links to it rather than repeating it: $url" >/dev/null 2>&1 || true
    else
      failed="${failed:+$failed }$brepo#$num"
    fi
  # One line each: a line break inside a value would cut the assignment in two.
  done < <(jq -r 'def one: tostring | gsub("\\s+"; " ");
    .[] | @sh "brepo=\(.repo // "") refused=\(.refused // "") num=\(.number // "") title=\(.title // "" | one) plan=\(.plan // "" | one)"' <<<"$entries")
  [ -z "$failed" ] || echo "::warning title=link::could not link $failed to #$ISSUE"
  # Once per plan: a marker naming the plan's comment keeps a re-run quiet.
  local mark="<!-- missing-blockers $url -->"
  # shellcheck disable=SC2016  # literal backticks in the comment text
  if [ -n "$missing" ] && ! jq -e --arg m "$mark" 'any(.[]; (.body // "") | contains($m))' <<<"$comments" >/dev/null; then
    gh api -X POST "/repos/$REPO/issues/$ISSUE/comments" -f body="$(printf '%s\n\n%s\n\n%s\n%s' \
      'The plan needs work in another repo that has no issue yet. File each one there, then link it as "blocked by" here, or name its number in a new `blocked-by` block:' \
      "$missing" 'Until then nothing holds the dispatcher off this issue.' "$mark")" >/dev/null 2>&1 \
      || echo "::warning title=link::could not list the missing blockers on #$ISSUE"
  fi
  out linked "$linked"; out missing "$(grep -c '^- ' <<<"$missing" || true)"; out failed "$failed"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  tier)   out tier "$(tier_of "${1:-}" "${2:-}" "${3:-}")" ;;
  branch) out branch "$(branch_of "${1:-}" "${2:-}" "${3:-}")" ;;
  fields)
    read_fields
    out read "$F_READ"; out state "$F_STATE"; out mode "$F_MODE"; out risk "$F_RISK"; out effort "$F_EFFORT"
    out priority "$F_PRIORITY"; out severity "$F_SEVERITY"; out type "$F_TYPE"
    out tier "$(tier_of "$F_MODE" "$F_RISK" "$F_EFFORT")" ;;
  push)    push_round ;;
  holdout)
    isolate_checkout
    hp=$(holdout_paths)
    out refuse-paths "$hp"
    # A merge round may not hand-resolve a lockfile either; the list is the one
    # setup-stack and deps-intent share.
    out merge-refuse-paths "($hp)|($(cat "$HERE/../setup-stack/lockfiles.re"))" ;;
  decide) decide ;;
  blockers) blockers ;;
  blocker-repos) blocker_repos ;;
  link)   link ;;
  sweep)  sweep ;;
  generated) generated ;;
  merge)  merge ;;
  handoff) handoff "$@" ;;
  # The names update-deps called them by, for a pr-iterate pinned to v1.63.0,
  # whose actions float on v1. Drop them at the next major.
  deps-merge) TAKE_GENERATED=true TRAILER_KEY="${TRAILER_KEY:-Deps-Verify-Update}" merge ;;
  deps-handoff) REBASE_BOX=true handoff "$@" ;;
  next)   next ;;
  closes) closes_of ;;
  state)  set_state ;;
  pick)   pick ;;
  tally)  tally "${1:-true}" ;;   # test.sh builds pick's spend facts with it
  *) echo "usage: factory.sh tier|branch|fields|state|push|holdout|decide|sweep|generated|merge|handoff|next|pick|tally|closes|blockers|blocker-repos|link" >&2; exit 2 ;;
esac
