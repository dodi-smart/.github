# The OTLP/HTTP request `budget.sh end` sends: one log record per resource and
# counter of each budget, and one per rate-limit error noted since the start. No output when
# there is neither. An integer is a string in OTLP JSON. Runs on jq 1.6, which takes no
# keyword as a variable name.

# The change since the start. The same window has the same reset, give or take a
# few seconds. A window that was unused at the start had no real reset yet, so the
# first one after it still counts from the start. Anything else is a reset in
# between: unknown, and left out.
def delta($window; $a; $b):
  if $a == null then {delta: "no-start"}
  elif (($b.reset - $a.reset) | fabs) <= 5 and $b.used >= $a.used
    then {delta: "estimate", used_since_start: ($b.used - $a.used)}
  elif $a.used == 0 and $b.reset > $a.reset and ($b.reset - $a.reset) < $window
    then {delta: "estimate", used_since_start: $b.used}
  else {delta: "window-reset"} end;

def attrs: to_entries | map(select(.value != null and .value != "") | {key, value:
  (if (.value | type) == "number" then {intValue: (.value | floor | tostring)} else {stringValue: .value} end)});

def line($at; $severity; $number; $body; $fields):
  {timeUnixNano: ($at + "000000000"), severityText: $severity, severityNumber: $number,
   body: {stringValue: $body},
   attributes: ({repository: $repo, workflow: $workflow, job: $job, run_id: $run, run_attempt: $attempt} + $fields | attrs)};

# The counters worth a line. `org` is left out where it is the `repo` one again, or unused.
def counters:
  . as $all
  | ((.repo // {}) | to_entries[] | . + {counter: "repo"}),
    ((.org // {}) | to_entries[] | $all.repo[.key] as $repo
      | select($repo == null or (.value.used > 0 and ((.value.reset - $repo.reset) | fabs) > 5))
      | . + {counter: "org"});

([$after | to_entries[] | .key as $identity | .value | counters | .key as $r | .value as $v | .counter as $counter
   | line($now; "INFO"; 9; "github.api_budget";
       {identity: $identity, resource: $r, counter: $counter, limit: $v.limit, used: $v.used, remaining: $v.remaining, reset: $v.reset,
        remaining_pct: (if $v.limit > 0 then $v.remaining * 100 / $v.limit else null end)}
       + delta(if $r == "search" then 60 else 3600 end; $before[$identity][$counter][$r]; $v))]
 + [$errors[] | line(.at; "WARN"; 13; "github.api_rate_limited"; del(.at))]) as $lines
| select($lines | length > 0)
| {resourceLogs: [{resource: {attributes: [{key: "service.name", value: {stringValue: "github-actions"}}]},
                   scopeLogs: [{scope: {name: "api-budget"}, logRecords: $lines}]}]}
