#!/usr/bin/env bash
# Write what the triage agent decided onto its issue.
#
# The agent reads text anyone may have written, so it holds a token that can
# only read, and leaves two files: REPORT (what to set) and COMMENT (what to
# say). Both are untrusted. This script is the only thing that writes, and it
# sets nothing outside the lists below, whatever the files ask for:
#
#   {"outcome": "triaged",              or "nothing": a comment that answered nothing
#    "type":    "Bug",                  an issue type from TYPES
#    "areas":   ["area:web"],           the whole list; only labels the repo has
#    "needs":   ["needs:customer"],     from NEEDS, on Needs info or Blocked only
#    "fields":  {"Triage state": "Plan ready", "Risk": "Low"}}   from FIELDS
#
# `Agent mode` is not in FIELDS and no `agent:*` label can be named, so nothing
# written in an issue can make it eligible to be implemented unattended.
#
# The plan is posted before the state is written, because `Plan ready` lets an
# agent start on the issue. A triage that did not record its state is a failed
# triage: it says so on the issue and fails the job.
#
# Env: REPO, ISSUE, REPORT, COMMENT, MODE (triage | answer), RUN (the run's URL),
#      GH_TOKEN (GITHUB_TOKEN: labels and the type, which then start no workflow),
#      APP_TOKEN (the org App: the comment and the fields. Empty: GH_TOKEN).
# Outputs: outcome (triaged | nothing | failed), state, blockers (true when the
#      comment holds a ```blocked-by block).
set -euo pipefail

TYPES='["Bug","Feature","Improvement","Task","Chore","Spike","Epic","Initiative"]'
FIELDS='["Triage state","Priority","Effort","Risk","Severity"]'
# `Ready for agent` is issue-implement's to write and `Needs triage` is where an
# issue starts, so neither is an outcome of triage.
STATES='["Plan ready","Needs info","Ready for plan","Blocked"]'
NEEDS='["needs:info","needs:repro","needs:decision","needs:design","needs:customer","needs:spec"]'
MAX_COMMENT=60000   # GitHub refuses a body over 65536 characters
# decompose.sh reads a proposal only from a comment that carries this. The
# agent cannot write it: every HTML comment in its text is escaped.
MARKER='<!-- dodi-triage -->'

APP="${APP_TOKEN:-$GH_TOKEN}"
OWNER="${REPO%%/*}" NAME="${REPO##*/}"
ITEM="/repos/$REPO/issues/$ISSUE"

out()  { echo "$1=$2" >> "$GITHUB_OUTPUT"; }
warn() { echo "::warning title=Triage::$1"; }
app()  { GH_TOKEN="$APP" gh "$@"; }
# An HTML comment in the agent's text could pass for a marker another step
# trusts from the App, so none is posted as one. A comment by the App starts
# workflows, so a command in the text (`@claude implement`) gets an invisible
# character after the @ and is no command. NUL bytes go first: sed would not match
# across one, and the shell drops it afterwards, which puts the text back together.
escape() { tr -d '\000' | sed -e 's/<!--/\&lt;!--/g' -e "s/@\([Cc][Ll][Aa][Uu][Dd][Ee]\)/@"$'\xe2\x80\x8b'"\\1/g"; }
one_line() { tr '\r\n' '  ' | cut -c1-400; }

post() { jq -n --arg b "$1" '{body: $b}' | app api -X POST "$ITEM/comments" --input - >/dev/null; }

fail() {
  local why
  why=$(printf '%s' "$1" | one_line | escape)
  out outcome failed
  echo "::error title=Triage did not finish::$REPO#$ISSUE: $why"
  post "**Triage did not finish.** $why

Apply \`agent:triage\` to ask again. [Run log](${RUN:-})." || warn "could not say so on #$ISSUE"
  exit 1
}

# --- what the agent left ------------------------------------------------

# shellcheck disable=SC2153  # REPORT is an input
report=$(jq -ce 'select(type == "object")' "$REPORT" 2>/dev/null) || report='{}'
get() { jq -r "$@" <<<"$report"; }
why=$(get '.why // "" | tostring')

case "$(get '.outcome // "" | tostring')" in
  triaged) ;;
  nothing)
    [ "${MODE:-}" = answer ] || fail "The agent said there was nothing to do, which only an answer can be."
    out outcome nothing
    echo "the comment answered nothing; #$ISSUE stays as it is"
    exit 0 ;;
  *) fail "${why:-The agent left no result.}" ;;
esac

# shellcheck disable=SC2016  # jq variables, not the shell's
state=$(get --argjson ok "$STATES" '.fields | objects | .["Triage state"] | select(. as $s | $ok | index([$s]))')
[ -n "$state" ] || fail "The agent named no valid \`Triage state\`."
[ -s "$COMMENT" ] || fail "The agent set a state and wrote neither a plan nor questions."
[ "$(wc -c < "$COMMENT")" -le "$MAX_COMMENT" ] || fail "The plan is over $MAX_COMMENT bytes, too long to post."

# --- the comment --------------------------------------------------------

post "$(escape < "$COMMENT")

$MARKER" || fail "The plan could not be posted."
fence() { grep -qE "^[[:space:]]*\`\`\`+[[:space:]]*$1[[:space:]]*\$" "$COMMENT"; }
if fence blocked-by; then out blockers true; fi
if [ -z "${APP_TOKEN:-}" ] && fence children; then
  warn "no org App is configured, so agent:decompose cannot tell this proposal from another workflow's. A maintainer has to post the list again."
fi

# --- labels -------------------------------------------------------------

names() { gh api --paginate "$1?per_page=100" | jq -sc '[add // [] | .[].name]'; }
have=$(names "$ITEM/labels") || fail "The issue's labels could not be read."
known=$(names "/repos/$REPO/labels") || fail "The repository's labels could not be read."

waiting=false
case "$state" in 'Needs info'|Blocked) waiting=true ;; esac
# add: named, allowed and in this repo. drop: areas the new list leaves out, and
# every needs:* once nobody is waited on, because one left on lets each later
# comment through the gate as an answer.
plan=$(jq -c --argjson have "$have" --argjson known "$known" --argjson needs "$NEEDS" --argjson waiting "$waiting" '
  def list: if type == "array" then map(strings) else [] end;
  (.areas | list | map(if startswith("area:") then . else "area:" + . end) | unique) as $areas
  | ($areas - ($areas - $known)) as $keep
  | (.needs | list | map(select(. as $n | $needs | index([$n]))) | unique) as $ask
  | { add: ((($keep + (if $waiting then $ask - ($ask - $known) else [] end))) - $have),
      drop: ([$have[] | select(startswith("area:"))
               | select(($keep | length) > 0 and (. as $l | $keep | index([$l]) | not))]
             + (if $waiting then [] else [$have[] | select(startswith("needs:"))] end)),
      unknown: ($areas - $known) }' <<<"$report")
unknown=$(jq -r '.unknown | join(", ")' <<<"$plan")
[ -z "$unknown" ] || warn "not applied, this repository has no such label: $(one_line <<<"$unknown")"
if jq -e '.add | length > 0' <<<"$plan" >/dev/null; then
  jq -c '{labels: .add}' <<<"$plan" | gh api -X POST "$ITEM/labels" --input - >/dev/null \
    || warn "could not add $(jq -r '.add | join(", ")' <<<"$plan")"
fi
while IFS= read -r l; do
  gh api -X DELETE "$ITEM/labels/$(jq -rn --arg l "$l" '$l|@uri')" >/dev/null \
    || warn "could not remove $l from #$ISSUE; remove it by hand, or a needs:* label left on re-runs triage on later comments"
done < <(jq -r '.drop[]' <<<"$plan")

# --- the type -----------------------------------------------------------

# shellcheck disable=SC2016  # jq variables, not the shell's
type=$(get --argjson ok "$TYPES" '.type // "" | tostring | select(. as $t | $ok | index([$t]))')
if [ -n "$type" ]; then
  gh api -X PATCH "$ITEM" -f type="$type" >/dev/null || warn "could not set the issue type to $type"
elif [ -n "$(get '.type // ""')" ]; then
  warn "the agent named an issue type that is not one of $(jq -r 'join(", ")' <<<"$TYPES")"
fi

# --- the fields ---------------------------------------------------------

# From the repository, never /orgs/*/issue-fields: a repo-scoped token gets 403
# there, REST and GraphQL alike. The ids are the same org-level ones.
# shellcheck disable=SC2016  # GraphQL variables, not shell
read_issue() {
  app api graphql -F n="$ISSUE" -f o="$OWNER" -f r="$NAME" -f query='query($o:String!,$r:String!,$n:Int!){
    repository(owner:$o,name:$r){
      issue(number:$n){ id issueFieldValues(first:50){ nodes{
        ... on IssueFieldSingleSelectValue { name field { ... on IssueFieldSingleSelect { name } } } } } }
      issueFields(first:50){ nodes{ ... on IssueFieldSingleSelect { id name options{ id name } } } } } }'
}
facts=$(read_issue) || fail "The issue fields could not be read."
sets=$(jq -c --argjson report "$report" --argjson ok "$FIELDS" '
  .data.repository.issueFields.nodes as $fields
  | [ $report.fields | to_entries[] | select(.key as $k | $ok | index([$k])) | . as $want
      | { name: .key, value: (.value | tostring),
          ids: ([ $fields[] | select(.name? == $want.key) | . as $f | .options[]
                  | select(.name == $want.value) | {f: $f.id, o: .id} ] | first) } ]' <<<"$facts")
while IFS= read -r bad; do warn "not set, no such option: $(one_line <<<"$bad")"; done \
  < <(jq -r '.[] | select(.ids == null) | "\(.name) = \(.value)"' <<<"$sets")
# Ids only, all read from the API above, never the agent's text.
literal=$(jq -r '[.[] | .ids | objects | "{fieldId:\(.f | tojson),singleSelectOptionId:\(.o | tojson)}"] | join(",")' <<<"$sets")
node=$(jq -r .data.repository.issue.id <<<"$facts")
app api graphql -f query="mutation{ setIssueFieldValue(input:{issueId:\"$node\", issueFields:[$literal]}){ clientMutationId } }" >/dev/null \
  || fail "The plan is posted, but the issue fields could not be written."

# Read back: a green job with the state unwritten would surface days later, as
# an issue nobody can implement.
now=$(read_issue | jq -r '[.data.repository.issue.issueFieldValues.nodes[] | select(.field.name? == "Triage state") | .name] | first // ""') || now=''
[ "$now" = "$state" ] || fail "\`Triage state\` is \`${now:-unset}\` after it was set to \`$state\`."

out outcome triaged
out state "$state"
echo "Triage state = $state"
