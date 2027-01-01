# .github

Org-wide GitHub defaults for `dodi-smart`. Issue templates every repo inherits,
reusable workflows every repo calls, the composite actions those are built from,
and the shared Renovate preset.

A repo here calls a workflow instead of copying one. Its CI becomes a caller file
of about twenty lines, and everything below that line is maintained once, in this
repo, for every repo at the same time.

This repo is **public** because it has to be. A workflow run must be able to read
the workflows it calls, and a public reusable workflow is the ordinary way to do
that across an org. Nothing here is product-specific: no product names, no
hostnames, no secret values.

## Quick start

Add one file to your repo. That is the whole integration.

```yaml
# .github/workflows/pr-checks.yml
name: PR checks
on:
  pull_request:
    branches: [main, develop]

# A new push cancels the checks of the one before it.
concurrency:
  group: pr-checks-${{ github.event.pull_request.number }}
  cancel-in-progress: true

jobs:
  checks:
    uses: dodi-smart/.github/.github/workflows/pr-checks.yml@v1
    with:
      stack: bun
    secrets: inherit
```

That gets you lint, typecheck, test and build on the right runner, with the
package cache set up correctly for that runner, and it stays correct when the
fleet changes.

### What a caller controls

| Part | What it is for |
|---|---|
| `uses:` | Which workflow, pinned to `@v1`. Always pin. |
| `with:` | Inputs. Stack, commands, runner weight, timeouts. |
| `secrets: inherit` | Passes the calling repo's secrets through. Nothing is stored here. |
| `on:` and `concurrency:` | Stay with **you**. Triggers and path filters depend on your branches and layout. |

### Secrets the caller needs

| Secret | Needed for |
|---|---|
| `CLAUDE_CODE_OAUTH_TOKEN` | every agent workflow |
| `GH_APP_CLIENT_ID` + `GH_APP_PRIVATE_KEY` | the App token other workflows mint (release pushes, deps-verify). The runner picker no longer uses them |
| `AGENT_ENV_SECRET` | optional; secret env for every agent run, see [Org additions to agent runs](#org-additions-to-agent-runs) |
| `CI_OTLP_KEY` | optional; the ingestion key [API budget](#api-budget) sends its log lines with |

`GH_APP_CLIENT_ID` is the one name for that secret. Migrate a repo still carrying
the older `GH_APP_ID`. The runner picker is static and makes no API call, so it
needs no token; `pick-runner.yml` still accepts the two secrets so an existing
caller keeps working.

## The workflows

| Workflow | Fires on | Does |
|---|---|---|
| `pr-checks.yml` | pull request | Lint, typecheck, test, build, per stack |
| `deps-verify.yml` | Renovate/Dependabot PRs | Reads the PR checks result, reads upstream changelogs, fixes code the update broke, posts a one-comment verdict. Never merges. |
| `deps-automerge.yml` | verdict labels, `review / verdict`, `renovate/stability-days`, PR Checks done | Merges a dependency bot's minor, patch or lock file PR once it is `deps:verified`, or `deps:fixed` and approved, and the required check is green, and only into the default branch. Three more policies, steps of the same one job, merge the clean back-merge PR a hotfix release opens on `chore/backmerge-*`, an approved security patch on the hotfix lane, and the org App's pure, approved standards sync. No agent decides a merge |
| `change-merge.yml` | `change / recomputed`, `change / judge-skipped`, `judge / verdict`, PR Checks done | Merges the org App's `change-request/*` PR once the change was recomputed and judged (or the owner skipped the judge) and the required check is green. `CHANGE_REQUESTS_FROZEN` stops it. No agent decides a merge |
| `mirror-merge.yml` | `mirror / recomputed`, PR Checks done | Merges the org App's mirror-sync PR (`chore/mirror-sync`, or the caller's `branch`; optionally `require-review`) once the caller's sync recomputed it and found nothing that widens access, and the required check is green. `MIRROR_SYNC_FROZEN` stops it. No agent decides a merge |
| `pr-review.yml` | `ready_for_review`, `agent:review` | Second-opinion review, deeper when `actions/pr-level` says `elevated` (L3, a sensitive path or a `sec:` label). Publishes the `review / verdict` status and a `review-verdict.json` artifact |
| `pr-checklist.yml` | pull request opened, ready, pushed, edited or merged; an edit of its comment | The level (L0 to L3) and the checklist for it in the `pr-checklist` comment: one section per role, each counted once its submit box is ticked by someone the role allows, read from the comment's edit history; the `post-merge` follow-ups once merged. Scripts only, no checkout. Outputs the result for a later gate; posts no status |
| `pr-evidence.yml` | pull request opened, ready, review requested, pushed, edited, labeled `agent:evidence` or merged; the smoke summary, the checklist or the quiz changing; PR Checks finishing | Grades the pre-merge checklist and posts `evidence / gate` as the org App on every event, from the level, the required check, smoke freshness, the checklist and the quiz. Keeps the `pr-evidence` index comment linking every artifact, requests the review team once, writes the `review-guide` artifact with a model (never on a push) and the `merge-record` artifact once merged |
| `pr-quiz.yml` | ready for review, a review request, `agent:quiz`, a push, an edit of its comment | At L2 and L3, a few multiple-choice questions on the change in the `pr-quiz` comment, answered by the review team and handed in with a Submit box. Each answer is an HMAC under `PR_QUIZ_KEY`; grading says pass or fail only. Holds the merge only at L3 with pr-evidence's `quiz-required` on; advisory otherwise |
| `issue-triage.yml` | issue opened or reopened, `agent:triage`, `@claude triage`, manual dispatch with `issue-number`, a plain comment on an issue in `Needs info` | Classifies, sets fields, then plans or asks blocking questions with a draft message for a person to send. The agent only reads; a job with no agent writes the labels, the fields and the comment. The answer, commented on the issue, runs it again. On an Epic or an Initiative the plan proposes child issues in a ```` ```children ```` block |
| `issue-decompose.yml` | `agent:decompose`, applied by a person | Creates the children triage proposed on an Epic or an Initiative as sub-issues, with a script, not an agent. Nothing is created when one entry is bad. The rules are in `actions/decompose/decompose.sh` |
| `issue-implement.yml` | `agent:implement`, `@claude implement` | Holdout tests from the plan's acceptance criteria, then code. A job of its own, with no agent, pushes one commit to `feat\|fix\|chore/<n>-<slug>` and opens a draft PR. Requires a plan. |
| `pr-iterate.yml` | `agent:iterate`, PR Checks completed, the review verdict status | The agent fix loop: up to 3 fix rounds on red checks or a `changes` verdict, and none once the issue's agent spend reaches `max-cost-usd` (default 20 USD, read from the `Agent run` notices), then ready for review, then a squash merge (the repo must allow squash merges) when the issue is `Autonomous` with Risk and Effort `Low`. A PR that conflicts with its base gets the base merged in, or goes to a person with the conflicted files; the caller should add a `schedule:` trigger for the sweep that finds them. Every push, ready and merge is a step, not the agent. A Renovate or Dependabot PR stops, label or not: deps-verify owns it. The one exception is the sweep: a `deps:fixed` dependency PR that is `dirty` or `behind` its base gets the base merged in (`update-deps`, as deps-verify's fix identity, at most `max-dependency-updates` times, default 5, `0` turns it off), a conflict only in generated files taken from the base and left to deps-verify to regenerate, and any other conflict handed back to Renovate by ticking its rebase box |
| `judge.yml` | `agent:judge`, a review by `dodi-judge[bot]`, a schedule | The independent judge (another model family, Grok Bot acting as the review-only `dodi-judge` App): marks `judge / verdict` pending, posts the judge's verdict on the head with the org App, and times out unanswered requests. On the merge tier, every issue type but Chore needs its approval to land. See [Judge verdict](#judge-verdict) |
| `dispatch.yml` | PR closed, review submitted, issue unlabeled or edited, a schedule | The deterministic dispatcher: applies `agent:implement`, as the org App, to the highest-Priority issue that is `Plan ready` and `Autonomous`, while open agent PRs are under a WIP cap and their review wait is under a ceiling. No agent runs. Off unless `FACTORY_DISPATCH` is `true`. See [Dispatch](#dispatch) |
| `claude-assist.yml` | `@claude <anything else>` | The general assistant. It answers in a comment by the org App, and on an open pull request may push one commit, under the checks of a fix round except the issue's holdout list. On an issue, and on a pull request from a long-lived branch such as `develop`, it only answers |
| `release.yml` | push to a release branch | semantic-release, single or multi-module |
| `release-completed.yml` | called as the last job of a release caller | Starts the organisation's release watcher for this repository once every deliver job has finished, so a release that delivered nothing is found in minutes. The watcher is the variable `RELEASE_WATCH_REPO`, told by a `release-completed` repository_dispatch with an org App token for that repository alone; unset, nothing is sent. A failed send only warns |
| `release-canary.yml` | dispatched by this repo's `Publish release` | Runs `pr-checks.yml` end to end against a release's pinned commit and posts the `release-canary` commit status that `Promote` reads. Not for callers |
| `private-names.yml` | this repo's own pull requests: opened, reopened, pushed or edited | Fails when a commit message, the title or the body holds a name from the `PRIVATE_NAMES` secret, and says which one without printing the name. Not for callers |
| `supabase-deploy.yml` | called after `release.yml` | Pushes a Supabase project's schema and functions for the tag a release just cut. With `staging-product`, a staging that sleeps gets the deploy when it wakes |
| `staging-on-label.yml` | `agent:staging` on a pull request | Wakes the product's staging for a review, says on the pull request until when it is held, and clears the label. See [Wake staging for a review](#wake-staging-for-a-review) |
| `android-deploy.yml` | called after `release.yml` | Builds the signed release APK for the tag a release just cut, attaches it to the GitHub Release and, if asked, distributes it through Firebase App Distribution. Signing material comes from 1Password |
| `react-doctor.yml` | pull request, React repos | **Deprecated, removed at v2:** use `pr-checks.yml`'s `react-doctor` input. Static analysis of React/TS source. Advisory by default, on a pinned React Doctor version that Renovate bumps here (`version` overrides it). `pr-checks.yml` can run it as a job instead (`react-doctor: true`) |
| `zavet-check.yml` | pull request | Knowledge-layer checks, for repos that have one. Report-only on dependency and automation bot PRs. `pr-checks.yml` can run it as a job instead (`zavet: true`) |
| `supabase-checks.yml` | pull request, Supabase repos | Deno edge-function check, generated-types check, pgTAP tests, an opt-in check that the migrations match a declarative `supabase/schemas`, and an opt-in squawk lint of the migrations a pull request changed. The jobs that start Postgres are hosted only; the lint runs on the light pool |
| `pick-runner.yml` | called by the others | Resolves a runner weight to a `runs-on` selector. Static: no API call, no token |

`release.yml` reports what it did through `workflow_call` outputs, so a caller
can chain a deploy job on an actual release rather than a green job:

| Output | Meaning |
|---|---|
| `released` | `'true'` when at least one new version tag was pushed, `'false'` otherwise |
| `version` | Newest released version, without the `v` prefix (e.g. `1.4.0`) |
| `tag` | Newest released tag (e.g. `v1.4.0`) |
| `tags` | JSON array of ALL new tags this run, for multi-module repos |

They come from a tag diff taken around the release step, not from parsing
semantic-release's own output, so they work the same way whether the caller
uses `modules` or a custom `release-command`.

`release.yml` can also merge a release branch back into a prerelease branch:

| Input | Default | Meaning |
|---|---|---|
| `backmerge` | `true` | Merge `backmerge-from` into `backmerge-to` after releasing. This step is the one back-merge path (the shared semantic-release config no longer back-merges), and it skips a repo that has no `backmerge-to` branch; set `false` to turn it off |
| `backmerge-from` | `"main"` | Branch the release was cut from |
| `backmerge-to` | `"develop"` | Prerelease branch to merge into |
| `backmerge-resolve-paths` | `""` | Extra paths to auto-resolve toward `backmerge-from` on conflict, whole file, newline- or space-separated; never a version file or a changelog |

The backmerge is the last step of the `release` job, a call to
`actions/backmerge`, so it reuses that job's token and checkout. A merge commit,
never a squash or a rebase, so the release commit and its tag stay reachable
from `backmerge-to`.

A back-merge never moves a version backwards. The version files a stable
release after a prerelease always conflicts on are resolved line by line: each
version key takes the higher of the two branches, and git merges the rest of the
file, so `backmerge-to`'s own dependency changes survive. After a hotfix,
`backmerge-to` keeps a prerelease that is ahead of the patch (`1.10.0-develop.14`
over `1.9.1`) and takes the patch where it writes no prerelease. Every
`CHANGELOG.md`, at any depth, keeps `backmerge-to`'s entries and gains the
release sections it lacks; no changelog is taken whole from `backmerge-from`.
The version files (npm, Gradle, Flutter, Cargo and Xcode) are listed in
`actions/version-guard/versions.pl`. A merge that would still lower one, even a
clean one, goes to a person like a conflict.

`backmerge-resolve-paths` adds paths resolved whole-file toward
`backmerge-from`, never a version file or a changelog. A release branch carrying only release commits is pushed straight to
`backmerge-to` with `[skip ci]`; one carrying a fix, or needing a regenerated
lockfile, goes through a `chore/backmerge-<tag>` pull request so its checks run
(a regenerated lockfile also labels it `backmerge:regenerated`); a conflict
beyond the version files opens that pull request and an issue for a person. It
never fails the job, so a deploy chained on `release.yml` still ships the fix
just released. The rules and their reasons are in
`actions/backmerge/backmerge.sh`.

| `actions/backmerge` output | Meaning |
|---|---|
| `result` | `merged`, `pull-request`, `conflict`, `up-to-date`, or `skipped` (`backmerge-to` does not exist on the remote) |
| `pr` | URL of the pull request, when one exists |
| `issue` | URL of the issue filed or reused, when a person is needed |

`release.yml` can attach a software bill of materials to every release it cuts:

| Input | Default | Meaning |
|---|---|---|
| `sbom` | `false` | Build a CycloneDX SBOM of the release commit and attach it to the GitHub release of every new tag, as `sbom-<tag>.cdx.json` |
| `sbom-exclude` | `""` | Extra globs to leave out of the scan, newline-separated, on top of the built-in list (`node_modules`, `.next`, `build`, `dist`, `target`, `.gradle`, `vendor`, `.git`) |

```yaml
  release:
    uses: dodi-smart/.github/.github/workflows/release.yml@v1
    with:
      sbom: true
```

The SBOM depends on what the checkout is, so it lists what the release
declares, transitive dependencies included:

| The checkout | Generator |
|---|---|
| A Gradle build (a root `gradlew` and settings or build script) that applies `org.cyclonedx.bom` in a build script or the version catalog | The build's own `./gradlew cyclonedxBom` (the CycloneDX Gradle plugin), which reads the resolved graph the way the build configured it |
| A Gradle build without the plugin | cdxgen in Gradle mode, which runs the wrapper's `dependencies` |
| Every checkout, Gradle or not | syft over the lockfiles: `bun.lock`, `package-lock.json`, `Cargo.lock`, `pubspec.lock`, `Podfile.lock`, `Package.resolved`, `gradle.lockfile` and the rest |

A Gradle build gets both, merged: a KMM app's pods and Swift packages sit
beside its Gradle graph, and a component both report is listed once. The Gradle
generators need a JDK, so release with `stack: gradle`, `android` or `kmm`
(`stack` is also the release job's toolchain); without one the step warns and
the SBOM has syft's components alone. syft and cdxgen are release binaries
pinned in `actions/sbom/install.sh` and checked against their release's
checksums, and cdxgen is downloaded only for a Gradle build without the plugin.
An SBOM with no components gets a warning and no attachment, rather than an
SBOM that would claim the release has no dependencies. The step runs after the
tags are pushed and never fails the job, so a missing SBOM never holds back a
deploy chained on the release. Check the job summary, or the release assets, to
confirm it was attached.

`release.yml` can also build the iOS half of a `kmm`, `flutter` or `xcode` repo
at the tag it cut, on the hosted Mac (see iOS builds):

| Input | Default | Meaning |
|---|---|---|
| `ios-build` | `false` | Add an `iOS` job after the release job, run only when a tag was cut |
| `ios-stack` | `""` | The app's stack, when `stack` is only the release toolchain. Empty takes `stack` |
| `ios` | `"@stack"` | The iOS command |
| `ios-env` | `""` | Newline `KEY=VALUE` for it, such as the `SCHEME` the `xcode` command reads |
| `java-version`, `flutter-version`, `xcode-version`, `xcode-destination` | `21`, `""`, `""`, `auto` | As for setup-stack |

A caller job that `needs` the release waits for that build, and a red one holds
it back. That is what asking for it means; leave it off where a deploy must not
wait on a Mac.

When it drives semantic-release itself (no `release-command`), `release.yml`
installs the tooling into a private prefix under `RUNNER_TEMP`, never into the
checkout, so the caller's own dependency tree is not installed alongside it.
`semantic-release-packages` empty (the default) installs the versions pinned in
`actions/release-tooling`, from a lockfile, cached on its hash. A list there
replaces that set and installs exactly those packages, unpinned.

### Release, then deploy

`supabase-deploy.yml` is not triggered on its own. It is a job the caller
chains on `release.yml` with `needs:`, gated on `release.yml`'s outputs, so it
deploys the tag a release actually cut rather than the push that started the
run:

```yaml
# One release and its deploy at a time, so an older deploy never lands last. A
# waiting run is replaced by a newer one, which releases its commits too.
concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false

jobs:
  release:
    uses: dodi-smart/.github/.github/workflows/release.yml@v1
    secrets: inherit

  deploy:
    needs: release
    # Production: only a cut, non-prerelease tag on main.
    if: ${{ !cancelled() && needs.release.outputs.released == 'true' && github.ref == 'refs/heads/main' && !contains(needs.release.outputs.tag, '-') }}
    uses: dodi-smart/.github/.github/workflows/supabase-deploy.yml@v1
    with:
      ref: ${{ needs.release.outputs.tag }}
      cli-version: 3.2.0 # renovate: datasource=npm depName=supabase
      environment: production
    secrets:
      SUPABASE_ACCESS_TOKEN: ${{ secrets.SUPABASE_ACCESS_TOKEN }}
      SUPABASE_DB_PASSWORD:  ${{ secrets.SUPABASE_DB_PASSWORD }}
      SUPABASE_PROJECT_ID:   ${{ secrets.SUPABASE_PROJECT_ID }}
```

If a run fails after the tag was pushed, re-run its failed jobs: the re-run
reports the release that was already cut, so the deploy runs. It reports none
once a newer release is on the branch, so an old run never deploys an old tag.
It also publishes the GitHub release if the first run did not get that far, and
warns, because it cannot make up for anything else that run publishes, such as a
package.

A staging caller drops the `released` clause from the `if:` and deploys on
every push to its branch instead, since staging has nothing to gate on a
release output for.

Do not reach for `on: workflow_run: { workflows: ["Release"] }` instead. It
fires on completion, including a run that released nothing, so a no-op release
run still triggers a deploy of whatever HEAD happens to be at that moment. And
by default it checks out the SHA that started the original run, not the tag
`@semantic-release/git` pushes afterwards, so a `workflow_run`-triggered deploy
ships the commit *before* the release it is meant to deploy. Chaining with
`needs:` inside the same run is what makes the actual tag available as an
output at all.

`cli-version` is not defaulted by this workflow. A default here is a version
Renovate cannot see, so the CLI would upgrade itself with no diff for anyone to
review. Pin it in the caller with a Renovate regex-manager comment, as in the
example above, so a CLI release opens a normal pull request instead of taking
every project's next deploy down at once, the way an undetected `supabase/cli`
regression once did.

Both CLI majors work. The job runs `db push` against `--remote` on CLI 3 and
`--linked` on CLI 2, because CLI 3 points database commands at the local stack
by default. Every command that changes the hosted project passes `--yes`, which
CLI 3 requires when there is no terminal. Before a caller moves to CLI 3, it
renames `[inbucket]` to `[local_smtp]` in its Supabase config and checks
`[auth.sms] enable_confirmations`, which CLI 2 applied inverted.

#### Inputs

| Input | Default | Meaning |
|---|---|---|
| `ref` | *(required)* | Tag or sha to check out and deploy |
| `cli-version` | *(required)* | Supabase CLI version, pinned and Renovate-marked in the caller |
| `environment` | `""` | Name of a GitHub environment configured in the caller's repo. Empty means no environment: no protection rules, no environment secrets |
| `seed` | `false` | Pass `--include-seed` to `supabase db push` |
| `roles` | `false` | Pass `--include-roles` to `supabase db push`: runs the caller's idempotent `supabase/roles.sql`, which sets no password, before the migrations |
| `functions` | `true` | Deploy `supabase/functions` when it holds anything; `false` skips it even if it does |
| `health-url` | `""` | Base URL to probe after deploy. Empty skips the health check entirely |
| `health-routes` | `"/"` | Space-separated routes appended to `health-url` |
| `health-attempts` | `6` | Retries before the health check fails the job |
| `health-wait-environment` | `""` | Wait for a successful GitHub Deployment of the deployed commit in this environment before probing. See below |
| `health-sha-route` | `""` | Route on `health-url` whose body carries the deployed commit's sha. The other proof, for a host that posts no Deployments |
| `health-wait-timeout-minutes` | `10` | How long the whole wait may take before the job fails |
| `timeout-minutes` | `15` | Job timeout. Raise it to cover `health-wait-timeout-minutes` plus the deploy itself |
| `staging-product` | `""` | The product id of a staging that sleeps. Set, a guard job records a deploy for wake instead of running it while the staging sleeps. See [A staging that sleeps](#a-staging-that-sleeps) |

#### Secrets

| Secret | Required | Meaning |
|---|---|---|
| `SUPABASE_ACCESS_TOKEN` | yes | Supabase CLI auth |
| `SUPABASE_DB_PASSWORD` | yes | Non-interactive `supabase link` / `db push` |
| `SUPABASE_PROJECT_ID` | yes | The project ref to link and deploy against |
| `FUNCTION_SECRETS` | no | Multiline `KEY=value`, one per line, passed to `supabase secrets set`. Built by the caller from its own secrets (`FUNCTION_SECRETS: \|` followed by `NAME=${{ secrets.NAME }}` lines) — nothing here is hard-coded with a function secret's name or value. Unset skips the step entirely |

The health check FAILS the job after `health-attempts`, deliberately: a deploy
that leaves every route erroring must not go green. A warning-only check is
strictly worse than no check, because it reads as a passing signal that
nobody then goes back to question.

#### What the health check proves

On its own, only that `health-url` answers. A frontend host builds the same push
in parallel with this job and moves its stable URL when its own build ends, so a
check that runs right after `db push` usually reaches the deployment that was
already live. With neither wait input set, the job prints a notice saying so.

Set one, and the check waits for this commit first:

- `health-wait-environment` polls the repository's GitHub Deployments for the
  deployed commit in that environment, and continues on a `success` status. A
  `failure` or `error` status, or `health-wait-timeout-minutes` passing, fails
  the job. Hosts post these as their build progresses. The deployment this job's
  own `environment:` creates is ignored, since it succeeds when the job does.
  The token needs `deployments: read`; a caller that narrows `permissions:` must
  keep it.
- A release commit carries `[skip ci]`, which hosts honour, so the host builds
  the commit before it. When the deployed commit's message asks CI to skip it,
  the deployment of its parent counts too.
- `health-sha-route` is the fallback for a host without Deployments. The caller
  exposes a route that returns the commit sha, and the wait passes when the body
  contains the first seven characters of the deployed commit or of its parent
  under the same rule.
- The routes are then probed at `health-url`.

The log shows the deployment id and commit before the routes are probed.

#### A staging that sleeps

A staging project on a free plan may be paused between reviews by an
organisation control plane. A push to the staging branch while it sleeps would
fail the deploy, so a caller of such a staging sets `staging-product`:

```yaml
on:
  push:
    branches: [develop]
  workflow_dispatch: # the control plane runs the deploy again on wake

jobs:
  deploy:
    uses: dodi-smart/.github/.github/workflows/supabase-deploy.yml@v1
    permissions:
      contents: read
      deployments: read
      id-token: write # the guard proves who it is to the control plane
    with:
      ref: ${{ github.sha }}
      cli-version: 3.2.0 # renovate: datasource=npm depName=supabase
      environment: staging
      staging-product: <product id>
    secrets: inherit
```

A `staging` job then asks the control plane for the staging's phase first.
Awake, the deploy runs. Asleep, it records this commit as the deploy to run on
wake, and the deploy is skipped with a notice; when the staging wakes, the
control plane starts this workflow again with `workflow_dispatch` on the same
branch. The guard never blocks a deploy: a control plane that does not answer,
or refuses to record, leaves a warning and the deploy runs as before.

The organisation variables `STAGING_HUB_URL` and `STAGING_HUB_AUDIENCE` say
where the control plane is and which OIDC audience it accepts, so no caller
names the host.

### Wake staging for a review

`staging-on-label.yml` wakes a product's staging when a pull request gets the
`agent:staging` request label and keeps one comment on the pull request saying
until when it is held. Like every request label, `agent:no-touch` stops it and
it clears itself on every path, so applying it again wakes staging again. It
does not wait for the staging to come up.

```yaml
on:
  pull_request:
    types: [labeled]

jobs:
  staging:
    uses: dodi-smart/.github/.github/workflows/staging-on-label.yml@v1
    permissions:
      id-token: write
      pull-requests: write
    with:
      product: <product id>
```

A job that needs the staging up before it goes on calls the action itself:

```yaml
- uses: dodi-smart/.github/actions/staging-wake@v1
  with:
    product: <product id>
    hub-url: ${{ vars.STAGING_HUB_URL }}
    audience: ${{ vars.STAGING_HUB_AUDIENCE }}
    hours: "2"
    wait: "true"
```

Both prove who they are with the run's OIDC token, so the job needs
`id-token: write` and the product stores no secret. The control plane decides
which repositories and branches may wake which staging.

### Release, then deploy an Android build

`android-deploy.yml` follows the same shape as `supabase-deploy.yml`: a job the
caller chains on `release.yml` with `needs:`, so it builds the tag a release
actually cut. It takes the same `concurrency` block:

```yaml
jobs:
  release:
    uses: dodi-smart/.github/.github/workflows/release.yml@v1
    secrets: inherit

  deploy:
    needs: release
    if: ${{ !cancelled() && needs.release.outputs.released == 'true' && github.ref == 'refs/heads/main' && !contains(needs.release.outputs.tag, '-') }}
    uses: dodi-smart/.github/.github/workflows/android-deploy.yml@v1
    permissions:
      contents: write
    with:
      tag: ${{ needs.release.outputs.tag }}
      op-keystore:             op://<vault>/<item>/keystore.jks
      op-store-password:       op://<vault>/<item>/store-password
      op-key-alias:            op://<vault>/<item>/key-alias
      op-key-password:         op://<vault>/<item>/key-password
      op-firebase-credentials: op://<vault>/<item>/service-account.json
      firebase-app-id:         1:000000000000:android:0000000000000000
      firebase-groups:         testers
      environment: production
    secrets:
      OP_SERVICE_ACCOUNT_TOKEN: ${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}
      GH_APP_CLIENT_ID:         ${{ secrets.GH_APP_CLIENT_ID }}
      GH_APP_PRIVATE_KEY:       ${{ secrets.GH_APP_PRIVATE_KEY }}
```

The called job needs `contents: write` to upload to the release, and a called
job cannot hold more than its caller grants, so a caller that narrows
`permissions:` grants it on the `deploy` job as above.

Everything product-specific comes from the caller: the 1Password references,
the Firebase app and groups, the Gradle task and the APK glob. Nothing about
the app is written in this repo.

The job checks out the tag with its full history, installs the Android toolchain
(and Node when it distributes), loads the signing material from 1Password, runs `./gradlew
<gradle-task>` with Android Gradle Plugin's injected signing, attaches the APKs
to the release (`--clobber`, so a re-run replaces them), then distributes. The
release notes are the GitHub Release's body. An empty body becomes `Release
<tag>`, and a body over 8000 bytes is cut and points at the Release.

#### Inputs

| Input | Default | Meaning |
|---|---|---|
| `tag` | *(required)* | Tag to build and attach to. Pass `needs.release.outputs.tag` |
| `op-keystore` | *(required)* | 1Password reference of the keystore file |
| `op-store-password` | *(required)* | Reference of the keystore password |
| `op-key-alias` | *(required)* | Reference of the key alias |
| `op-key-password` | *(required)* | Reference of the key password |
| `op-firebase-credentials` | `""` | Reference of the Firebase service-account JSON. Required with `firebase-app-id` |
| `firebase-app-id` | `""` | Firebase app id. Empty builds, signs and attaches the APKs and distributes nothing |
| `firebase-groups` | `""` | Comma-separated tester group aliases. Empty uploads the build to nobody |
| `gradle-task` | `assembleRelease` | Run as `./gradlew <gradle-task>`, split on spaces |
| `apk-glob` | `**/build/outputs/apk/release/*.apk` | Newline-separated globs of the built APKs. Zero matches fails; an APK with `unsigned` in its name is ignored; every match is attached, but Firebase takes one, so more than one fails the distribution after the upload |
| `env` | `""` | Newline-separated `KEY=VALUE` applied to the build through setup-stack, parsed as in `pr-checks.yml`. Tuning and placeholders only, never secrets |
| `environment` | `""` | A GitHub environment in the caller's repo, as in `supabase-deploy.yml`. Empty means none |
| `timeout-minutes` | `45` | Job timeout |

#### Secrets

| Secret | Required | Meaning |
|---|---|---|
| `OP_SERVICE_ACCOUNT_TOKEN` | yes | 1Password service account that can read the references above |
| `GH_APP_CLIENT_ID`, `GH_APP_PRIVATE_KEY` | no | The org App. The release upload uses its token when both are set and the job's own token otherwise |

#### Where it runs, and what happens to the secrets

The job takes the heavy pool of a private repository and a hosted runner for a
public one or a fork. That differs from `supabase-deploy.yml`, which stays
hosted because a self-hosted machine is one other jobs also land on. An Android
release build needs the heavy pool's memory, so the secrets are confined
instead. The build is isolated: its own Gradle home under `RUNNER_TEMP`, no
daemon, and no cache a pull request build wrote. The keystore and the Firebase
credentials are written to a fresh `0700` directory under `RUNNER_TEMP`, never
the workspace, and the passwords reach Gradle through a `gradle.properties` in
the isolated home, never as arguments. The last step deletes both with
`if: always()`, and 1Password values are masked in the log. The 1Password action is pinned to a commit SHA, since a moved tag
would run with the service-account token.

`firebase-tools` is pinned to an exact version in the workflow, behind a
Renovate marker, and a bump releases as `chore(deps)`.

### Composite actions

| Action | Purpose |
|---|---|
| `actions/agent-gate` | Decides whether an agent may run. Evaluates `agent:no-touch` first, always, and on a public repo stops any run a non-member without write access started. |
| `actions/sender-check` | The agent gate's public-repo rule alone, for a workflow that holds the org App key but runs no agent (judge, dispatch). On a public repo, `proceed` is `false` when a non-member without write access caused the event; condition every App-token step on it |
| `actions/decompose` | Files the confirmed children of an Epic or an Initiative. `decompose.sh parse` is the pure check of the proposal and `run` the writes; `DRY_RUN=1` writes nothing |
| `actions/run-agent` | Invokes the agent with the org's tool allowlist and reporting defaults, on the model `actions/pick-model` chooses for its `stage`. Does not start it when the running workflow file differs from the default branch, says why a run stopped (`why`), warns when claude-code-action skipped itself (and fails with `fail-on-self-skip`), and with `report-file` guarantees a valid report file on every path. The agent may write outside the checkout only under `output-dir` (`${{ runner.temp }}/agent-out`, recreated empty on every call), so `report-file` and every other file a prompt asks for go there; `write-files` is deprecated and ignored |
| `actions/pr-facts` | Resolves the PR from a number or a pull_request, workflow_run or status event, and checks it is open, not a fork, and at the expected head |
| `actions/judge-verdict` | Marks an `agent:judge` request pending, turns a review by the exact judge login on the current head into `judge / verdict` with the org App token, or ends unanswered requests in `error`. Fails closed on anything it cannot trust; `verdict.sh` holds the rules |
| `actions/release-request` | Removes a request label from a `release` job that runs on every labelled event, if this workflow owns the request (a person's `agent:review` on a dependency bot's PR is deps-verify's, every other one pr-review's). A 404 is silent; any other failure warns. Never fails the step |
| `actions/request-review` | Applies `agent:review` with the App token when the head commit has no `review / verdict` from the org App yet |
| `actions/clear-request-label` | Removes an `agent:*` request label from one or more issues or PRs. A label already gone is silent; any other failure is a `::warning` that the request stays on. Never fails the step. The one way a workflow clears its request label |
| `actions/merge-gate` | The one unattended merge: resolves the PR, runs `agent-gate`, decides by policy (`deps`, `factory`, `backmerge`, `hotfix`, `standards-sync`, `change-request` or `mirror-sync`) from labels, the required check, `review / verdict` (only the org App's counts), Renovate's release-age status, mergeability, the base branch, commit authors, for a back-merge the head commit's parents, for a security patch `target-guard`'s verdict, for a standards sync `standards / verify` and `standards / render`, for a change request `change / recomputed`, `judge / verdict` and `change / judge-skipped`, and for a mirror sync `mirror / recomputed`, and merges with the App token (a dependency PR by rebase, an agent PR, a security patch, a standards sync, a change request and a mirror sync by squash, a back-merge by merge commit). A conflicted Renovate PR gets its rebase box ticked instead; a conflicted agent PR waits for the fix loop. For `hotfix` it takes target-guard's verdict from `guard.sh verdict`, which prints it without failing. When the policy needs a review the head does not have, it applies `agent:review` through `request-review` |
| `actions/push-round` | Checks an agent's commits on a PR branch, takes the lockfiles its `relock` action regenerated in a job with no secret, and pushes them as one trailered commit with the App token, or refuses with a reason; its merge mode pushes the update job's merge of the base. Every round, round 0 included, passes `guard.sh`, which refuses a deleted, skipped or loosened test, a deleted snapshot, and any edit to a workflow, the merge gate or lint, test or CI config |
| `actions/agent-handoff` | Carries an agent's commits (a git bundle) and a fixed list of files from the job that ran it to one that runs no agent, which takes them in as untrusted: one ref, on the expected commit, regular files within a size. `files-only` carries the files alone and needs no checkout. What `deps-verify.yml`, `issue-implement.yml`, `pr-iterate.yml`, `claude-assist.yml` and `issue-triage.yml` hand over with |
| `actions/triage-apply` | Writes what the triage agent decided onto its issue: the comment, the area and needs labels, the type and the fields, each only from a fixed list. Fails, and says so on the issue, when no `Triage state` was recorded |
| `actions/fresh-git` | Starts a job from nothing an earlier job left git on the runner: drops the workspace's `.git` and gives git an empty home, for the whole job or for its checkout. Runs before the checkout in a job that publishes what an agent made |
| `actions/deps-facts` | A dependency PR's fix rounds and whether Renovate ignores the fix author there. Internal to `deps-verify.yml` |
| `actions/app-token` | Mints the org App token for this repo with the permissions named, and fails on a name it does not know; empty when no App is configured. Also outputs the App's `app-slug` and its `login` (`<slug>[bot]`), the creator of the statuses it posts |
| `actions/factory` | The deterministic half of `issue-implement.yml` and `pr-iterate.yml`: the autonomy tier from `Agent mode`, `Risk` and `Effort`, the branch name, round 0's push, the holdout pattern fix rounds give `push-round` (one list per issue, `.factory/holdout.d/<issue>`), the fix loop's next step, and the dispatcher's pick (`next`) |
| `actions/setup-stack` | Installs a toolchain, resolves cache isolation, supplies conventional commands |
| `actions/setup-stack/resolve` | Resolves a caller's commands against the stack's with no checkout and no toolchain, by running `defaults.sh`. What `pr-checks.yml`'s `pick` asks whether `test` and `build` have a command, and where `deps-verify.yml`'s `publish` gets its lockfile and version-file patterns |
| `actions/pr-level` | A pull request's review level, L0 to L3, from the linked issue's Risk, Effort and type, the changed files, the size, the labels and the level the description declares (which can only raise it). Also `elevated`, pr-review's depth switch |
| `actions/task-list` | A comment's task list read by hidden item ids, and the pull request checklist built from `checklists/default.yml`, graded from its comment's edit history: who submitted each role's section, and what it held then |
| `actions/pr-artifact` | Publishes a file as a pull request artifact: a PUT with the head commit, retried on any 5xx and 429, refused over the size limit, and never a failed job. Outputs `published`, `number`, `url` and `why` |
| `actions/pr-quiz` | The quiz's scripts: whether an event asks for questions, the comment rendered from the model's questions with a signed state and an HMAC per answer, a stale mark, and grading a submit from the comment's edit history (a wrong submitter's undone, two attempts, one regeneration, then a walkthrough box) |
| `actions/pr-evidence` | pr-evidence's scripts: the review team and whether to ask it, the comments read once, smoke freshness by tree, the checklist's result, the required check, the gate, the substantive-change rule, the guide plan, the index comment, the guide's splice into it, and the merge record |
| `actions/sticky-comment` | One keyed comment per pull request, rewritten in place on every later run |
| `actions/staging-wake` | Wakes a product's on-demand staging through the control plane with the run's OIDC token, and with `wait` polls until it is up. With `mode: guard` it decides instead whether a deploy runs now (`deploy`) or is recorded for wake; a guard never fails the step. `staging-wake.sh` holds the rules |
| `actions/deps-intent` | Decides from a dependency PR's diff whether `deps-verify.yml` has anything new to judge. Internal to that workflow |
| `actions/backmerge` | Merges the release branch back into the integration branch after a release, as a merge commit: directly, or through a `chore/backmerge-<tag>` pull request when it carries a fix or conflicts. Outputs `result`, `pr` and `issue`. What `release.yml`'s last step calls; see `backmerge.sh` |
| `actions/released-tags` | Reports the version tags a release run cut, from the tags before and after it. A re-run also reports what an earlier attempt of the same run cut. Used by `release.yml` |
| `actions/release-tooling` | Installs semantic-release and its default plugins from a pinned lockfile into a private prefix, cached on the lockfile hash, and puts `semantic-release` on `PATH` |
| `actions/semantic-release-config` | Links the shared semantic-release config into a consumer's `node_modules` from a private prefix, never from a registry and never into the checkout it came with |
| `actions/lcov-report` | Overall and changed-file line coverage from an LCOV file, posted as a sticky comment, with optional floors. What `pr-checks.yml`'s `coverage: lcov` calls |
| `actions/kover-floor` | Fails when `kover-report`'s overall coverage is below a minimum, or missing, since that action only marks a breached minimum in its comment. What `pr-checks.yml`'s `coverage: kover` runs |
| `actions/pr-checks-plan` | Decides which lanes (legs of the `lanes` matrix job) a `pr-checks.yml` run needs, each with its runner, phases and opt-in steps, from the inputs and what `pick` found. Bash and jq, no checkout. Internal to that workflow |
| `actions/pr-checks-summary` | The verdict of `pr-checks.yml`'s `PR Checks` job: fails when a job in the `needs` context failed or was cancelled, leaves out named advisory jobs, and prints the result. `supabase-checks.yml`'s `Supabase Checks` job calls it too, with `label: supabase-checks` |
| `actions/hk-check` | Installs the repo's mise tools, runs `hk check --all --sarif`, appends the output to the job summary, warns on a SARIF file that is not valid JSON, and keeps the SARIF as an artifact. What `pr-checks.yml`'s `hk: true` runs |
| `actions/changed-files` | A pull request's, or on request a push's, changed files through the API, with no checkout, and whether any, or every one, match a set of globs. Pure bash: it needs `gh` and nothing else |
| `actions/target-guard` | Fails a pull request into the release branch (`main`, when it is not the default branch) unless it is the default branch merged in, or a security patch (`fix/security-*` or Renovate's `[SECURITY]` update, a conventional `fix`, no `feat` or breaking commit) in a repo whose `security_hotfix` property is `enabled`. Outputs `verdict` (`skip`, `release`, `lane`, `reject`) and `reason`. Anything it cannot read is a reject. Needs `gh`, `jq` and metadata plus pull-requests read. What `pr-checks.yml`'s `pick` job runs; see [The release branch only gets releases](#the-release-branch-only-gets-releases) |
| `actions/version-guard` | Fails a pull request that sets a version lower than its base already has, for the version keys the pull request itself changes (so a branch cut before the base's last prerelease passes). Takes `actions/changed-files`' `files` and `complete`, reads the changed version files through the API, and treats an incomplete list or an unreadable file as a warning, not a block. Outputs `verdict` (`skip`, `pass`, `reject`). `versions.pl` holds the version files and the comparison, shared with `actions/backmerge`. What `pr-checks.yml`'s `pick` job runs after its docs-only listing |
| `actions/migration-lint` | Lints the `*.sql` migrations a pull request added or changed with a pinned squawk, as annotations. Advisory unless `blocking: true`; squawk failing to install or run always fails it. What `supabase-checks.yml`'s `migration-lint` job calls. The caller checks out first |
| `actions/dependency-check` | Scans the lockfiles a pull request changed with osv-scanner and reports only the vulnerabilities it introduced, as a job summary table, with an optional `fail-on` threshold (`none` by default). Skipped for dependency PRs (it classifies its `author` input with `agent-gate`'s `gate.sh kind`). Reports through the job summary; it has no outputs |
| `actions/sbom` | Builds a CycloneDX SBOM of the checkout (a Gradle build's resolved graph through its CycloneDX plugin or cdxgen, merged with every lockfile syft reads) and attaches it to the GitHub release of each tag a run cut, as `sbom-<tag>.cdx.json`. Used by `release.yml`'s `sbom` input. Never fails the job: every problem is a warning and a line in the job summary, and an SBOM with no components is not attached |
| `actions/api-budget` | Logs a job's GitHub API budgets at its end, and the change since its start, as OTLP log lines, with any rate-limit error its `gh` calls met. Off without an ingestion key. Never fails the job. See [API budget](#api-budget) |
| `actions/runner-report` | Writes which runner a job got (name, pool, labels, OS, image, queue time) to the job summary and a notice, or with `mode: run` a "Where it ran" table for every job of the run. Needs `actions: read` for queue time; without it the runner is still named. Never fails the job |
| `actions/run-phases` | Runs a job's install, lint, design-lint, typecheck, test, build and smoke commands as timed phases, each in its own shell, and writes a timing and peak-memory table to the job summary. `log-dir` also writes each phase's output to a file; `keep-going: true` runs every phase and the `failed` output lists the ones that failed. The `peak-rss` output is the largest per-phase peak memory in MiB. What `pr-checks.yml` and `deps-verify.yml` run their commands with |
| `actions/wait-for-deployment` | Waits for the frontend host's successful GitHub Deployment of the checked-out commit, or for a route to report its sha. What `supabase-deploy.yml`'s health check calls |
| `actions/supabase-start` | Starts the local Supabase database with the stack's Docker images restored from the cache, saved on a miss. What both jobs of `supabase-checks.yml` call |
| `actions/supabase-checks-plan` | The plan job of `supabase-checks.yml`: from the inputs and one read of the pull request's file list, the lanes a run needs (Database, Edge Functions, Migration Lint), each with its runner. A check runs on a change to its own paths only; a list not read in full runs every check that is on. The rules are `plan.sh`, the rows `test.sh` |
| `actions/supabase-signing-key` | When the Supabase config's `[auth] signing_keys_path` (`supabase/config.jsonc`, which the CLI reads first, else `config.toml`) names a file a clean checkout lacks (a git-ignored per-developer key), writes a throwaway ES256 development key there with `supabase gen signing-key`, so the config loads. Does nothing without a path, for an `env()` path or an existing file; `[remotes.*]` paths do not count. The Database lane of `supabase-checks.yml` calls it before the stack and the drift check |
| `actions/schema-drift` | Runs `supabase db schema declarative sync --no-apply` (strict coverage by default) on the clean checkout and fails when it writes a migration, printing it to the log and the job summary. Stack mode for its own step only, so it runs on the native runtime with no Docker, and caches the native downloads under its own exact key. What the Database lane of `supabase-checks.yml` calls after `supabase/setup-cli` |
| `actions/android-distribute` | The steps after a signed Android build: resolves the APK glob (an unsigned APK never counts), attaches every APK to the tag's GitHub Release, and hands one to Firebase App Distribution with the Release body as its notes. What `android-deploy.yml` runs |
| `actions/zavet-check` | Verifies a repo's `.zavet/` knowledge layer: decision checks, the record check, guard trailers, an optional audit, and a comment only on failure. What `zavet-check.yml` and `pr-checks.yml`'s zavet step run. The caller checks out with full history first. `env-file` reuses a job's own setup and install; `comment: false` writes the report to a directory instead of posting it |
| `actions/react-doctor` | Checks out with full history and runs React Doctor. What `react-doctor.yml` and `pr-checks.yml`'s React Doctor step run. `checkout: false` uses the caller's checkout; `comment: false` posts nothing (no comment, review comment or commit status) and writes a short report instead |
| `actions/pick-model` | The model policy as one script, `pick.sh`: an agent stage, the issue's Effort, Priority, Risk and Severity, and the run's signals in, a model id and a turn cap out. run-agent runs it on every agent run; see [Models](#models). |
| `actions/pick-runner` | Resolves a runner weight to a selector, statically: no API call, no token, no fleet listing. What `pick-runner.yml` calls, and what a job that already exists (like `pr-checks.yml`'s `pick`) calls directly to pick more than once without another job. |

`actions/changed-files` needs no checkout. It takes `patterns` (newline-separated
paths or globs, `fnmatch`-style, so `*` crosses `/`; a pattern also matches everything under it),
and outputs `files` (one path per line, a rename under both names), `matched`
and `all-matched`. Skip work only when `matched` is `false`. It is `true`
whenever the answer cannot be known. That covers an event that is not a pull
request, no `patterns`, an empty or unreadable list, and a list at the API's
cap (3000 files, 300 on a push), which is cut off. `all-matched` is the opposite claim, for a
skip that needs every file inside the paths (a docs-only change): it is `true`
only when the whole list was read and every file matches, and `false` on every
one of those doubts. Skip work on `all-matched` only when it is `true`.
`complete` is for a caller that works from `files` itself: `true` only when the
whole list was read (no API error, not empty, below the cap),
whatever `patterns` is. The token needs `pull-requests: read`.

`on-push: true` also lists the files of a `push` event, by comparing the commit
before the push with the one after it. It needs `contents: read`, and it is off by
default. A push that creates a branch and a force push are doubts like the ones above.

```yaml
- id: changes
  uses: dodi-smart/.github/actions/changed-files@v1
  with:
    patterns: |
      db/*
      **.sql
- if: steps.changes.outputs.matched == 'true'
  run: ./heavy-check.sh
```

**`agent-gate` inputs and outputs a caller may use beyond the basics.**

| Name | Meaning |
|---|---|
| input `bots` | `reject` (default): stop on any non-human author. `only`: proceed for dependency bots only. `allow`: ignore the author. `request`: a bot's issue proceeds only on a request (the request label, a command or an answer), never on an ambient event such as `opened`. `issue-triage.yml` uses it. |
| input `number` | Override for the issue or PR number. The gate reads it from the event payload, so set it only where the payload has none (a `workflow_dispatch`). Before a run proceeds, the gate reads the item's current labels and stops on `agent:no-touch` added after the event. A failed read warns and proceeds. Needs `issues: read` or `pull-requests: read` on the gate job. |
| input `events` | Space-separated `github.event_name` values the workflow handles, checked right after `agent:no-touch`. Any other event stops the run. Empty (default) allows every event. `issue-triage.yml` passes `issues issue_comment workflow_dispatch`, so a person's PR review never reaches it. |
| input `answer-prefix` | A label prefix, such as `needs:`, marking an issue as waiting on answers. A comment with no command and no mention of `@claude` on such an issue proceeds in mode `answer`. The label is only the payload's hint: `issue-triage.yml` re-reads `Triage state` through `actions/factory` and stops unless it is `Needs info`. Empty (default) treats no comment as an answer. |
| output `author-kind` | `dependency` (Renovate, Dependabot), `agent` (`claude[bot]`), `automation` (any other `[bot]` or `app/` login) or `human`. Written before every rule, `agent:no-touch` included, so it is set on a stopped run too. A workflow that needs only the classification can call the gate for it and ignore `proceed`; a script runs `gate.sh kind LOGIN`. |
| output `dependency-bots` | The comma-separated dependency-bot logins, for `claude-code-action`'s `allowed_bots`. `deps-verify.yml` reads it. |

The dependency-bot list lives in `actions/agent-gate/gate.sh` and nowhere else.

**`sticky-comment` delete mode.** `delete: true` finds the comment for `key`
(bot-authored only, like an update) and deletes it, or does nothing when there
is none. It needs no `body-file`. The `action` output is `deleted` or `none`.
`zavet-check.yml` uses it to retract its comment once a pull request is clean.

**`sticky-comment` read mode.** `read: true` changes nothing: it finds the
comment for `key` the same way and hands its body back as the `body` output,
and in `body-file` when one is given. The `action` output is `found` or
`none`. deps-verify reads its previous comment this way once per run, in the
gate: the judge reads the intent hash from the file, publish the held patch
from the job output.

**`sticky-comment` and `id`.** A write or delete given the `id` a `read` step
in the same job returned goes straight to that comment instead of listing the
comments again. A read also returns the comment's GraphQL `node-id`.
pr-checklist finds its comment this way, reads its edit history by the node id,
then writes it by the id.

**`zavet-check.yml` and automation PRs.** A dependency or automation bot's pull
request is report-only; `claude[bot]` and people still fail closed. An
automation that opens PRs with `GITHUB_TOKEN` triggers no pull request workflows
at all, so nothing here would run on its PR. Open them with the org App token
(`actions/create-github-app-token`) instead.

**`actions/zavet-check`: checks follow the change.** A decision's `checks:`
prove it still holds after its guarded code changed, and a spec's after its
paths changed. So a pull request runs only the checks of the records its diff
touches (`zavet verify --paths`), and a push only those its commits touch. A
change that no checked record covers, such as a dependency bump, runs nothing
and installs no toolchain. A manual or scheduled run, a newly pushed branch and
a base outside the checkout verify every record. The repo's test job runs the
test suites; keep a check to what proves its own decision.

**`actions/zavet-check`: the record check.** It runs the vendored `zavet check`
on the records as they stand, whatever the change touched. What that command
fails on fails the job: two records with one id, a link to a record that does
not exist. What it only warns about, such as a stale generated file, shows in the
job summary. Which rules run depends on the CLI version the repo vendors; without a
vendored CLI the check is skipped. The guard trailers stay with the guards step,
so nothing is reported twice. `tree: false` turns it off.

**`actions/zavet-check`: lazy install and promotion PRs.** Nothing is installed
unless a decision or spec declares `checks:` and the CLI is vendored: a repo
whose decisions and specs carry no checks skips `setup-stack` and the install
(yq still installs when the CLI is present, because guards read frontmatter
with it). A declared check with no CLI still fails closed. The
`integration-branch` input (default `develop`, `""` turns it off) names the
branch whose promotion PRs, a same-repo head from that branch into another,
walk no guard commits: they already passed the guard wall on their own pull
requests and are logged as `skip (promotion)`. A commit pushed straight to that
branch is not walked on promotion, so it should require pull requests.

## What you stop maintaining

Adopting a workflow here removes a class of problem rather than a file.

- **Runner selection.** Ask for `light` or `heavy` and stop naming hardware. When
  the fleet changes, the mapping changes here, once, instead of in every caller
  in every repo.
- **Cache correctness.** Where a package cache lives depends on the runner, the
  job and the stack. `setup-stack` decides it. Getting this wrong costs a day.
- **Agent safety.** The kill switch, the bot rules and the draft rules are one
  implementation with tests, not one `if:` per workflow that drifts.
- **Drift between copies.** A hand-written CI file diverges the moment two repos
  edit it. This is the same file for all of them.
- **Silent breakage.** Every job starts with a runner report: which runner it
  landed on, its pool, and how long it queued. A mislabelled or missing pool
  shows up in the job summary, not as a job that waits forever unexplained.

## The badge that brought you here

A repo wired up to these workflows carries this badge in its README:

[![shared workflows v1](https://img.shields.io/badge/shared_workflows-v1-0969da)](https://github.com/dodi-smart/.github)

It is a claim about that repo, so it is worth knowing what backs it. The badge
means the repo calls the workflows above at `@v1`, that those workflows are
`active` rather than sitting disabled, that it carries the shared label set and
an area map, and that its bot configs emit the label names the workflows expect.
An onboarding tool asserts all of it and **fails** the repo if the badge is
present while any of it is not. A badge nobody checks is decoration within one
drift, and worse than none, because it is read as a guarantee by everyone who
does not go and look.

Two org-level repository custom properties carry the same facts in queryable
form:

| Property | Answers |
|---|---|
| `onboarded` | Which generation of these workflows the repo is on: `v1`, or `none` |
| `client` | Which body of work the repo belongs to |

`onboarded` holds a version rather than a yes/no, because the question actually
worth asking is which repos still need migrating, and a version answers it as a
single search instead of an audit. It is required with a default of `none`, so a
repo created next year answers it too rather than being quietly absent from
every count.

Property *values* are visible to org members only. The badge is the public half,
and it deliberately names no repo but this one.

## Two things you can rely on

**`agent:no-touch` stops everything.** Checked before every other condition, in
every agent workflow, with no exemption. Not `workflow_dispatch`, not an explicit
command, not a maintainer. A kill switch that works on only some code paths is
not a kill switch, and position matters as much as existence: a check after an
early return silently stops covering that path. One implementation in
`actions/agent-gate`, with tests across every workflow shape.

**On a public repo, only the org starts an agent.** Anyone can open an issue,
comment or review on a public repo, and org secrets shared with every repo reach
it. So there the gate lets a run proceed only when the person who caused the
event is an org member or a collaborator with write access. A member's
`agent:*` label or `@claude` command on a stranger's issue still works: that
member is the one asking. Private repos are not affected. Judge and dispatch
run no agent but hold the org App key, so they run the same check, through
`actions/sender-check`, before they mint a token.

**No agent merges anything.** Dependency verification posts a verdict, and may
push a fix commit for code the update broke. The implement workflow opens a
draft pull request and stops. Every unattended merge goes through
`actions/merge-gate` (`deps-automerge.yml`, `change-merge.yml` and the fix loop's
merge), and it is not an agent: a deterministic rule over labels, the required
check and the statuses. Dependency updates merge for minor, patch and lock file
updates only. Majors always
wait for a person.

## Labels are requests, fields are state

Labels are the only thing that fires a workflow, so they are how you ask. Fields
are queryable across repos, so they are where the answer lives. Each fact sits on
exactly one of them, because two sources for one fact disagree within weeks and
then neither is trusted.

Every `agent:*` label is self-clearing. The workflow removes it when it finishes,
including when it refuses, through `actions/clear-request-label`. A removal that
fails is a `<label> not removed` warning in the run. One gap remains: a request
the gate refuses before the job that clears it, as with `agent:review`, keeps
its label, so remove it by hand before asking again.

```
  agent:triage    -> classify, then plan or ask
  agent:implement -> branch + draft PR   (only when Triage state = Plan ready)
  agent:review    -> review this PR
  agent:no-touch  -> stop everything, no exemptions
```

`agent:implement` does nothing unless the issue is planned. That is a field
comparison in the gate job, which also picks the runner once that comparison
passes, with no override. An agent asked to judge whether a plan is good
enough will sometimes accept a two-line issue body, and the cost is twenty
minutes of confident work on the wrong thing.

The agent runs in the `implement` job with that job's own GITHUB_TOKEN, so what
it says on the issue is github-actions[bot]'s, and it can read issues and code
but not pull requests or workflow runs. `publish`, which runs no agent,
pushes its commits and opens the draft PR as the org App. A run that opens no PR
sets the issue to `Blocked`, and says why on the issue unless the agent
committed nothing. A caller changes nothing, and this workflow no longer
uses the `id-token: write` a caller grants.

## Stacks

The stack is an input, not a separate template: `bun`, `node`, `gradle`,
`android`, `kmm`, `flutter`, `rust`, `xcode`, `none`.

| Stack | Pick it when the repo has | setup-stack installs | iOS half |
|---|---|---|---|
| `bun`, `node` | a `package.json` (bun when it pins bun or has `bun.lock`) | bun or Node | none |
| `gradle` | a root `gradlew`, no Android modules | JDK, Gradle | none |
| `android` | a `gradlew` and `com.android.*` plugins, no multiplatform | JDK, Gradle, Android SDK | none |
| `kmm` | a `gradlew` and `kotlin("multiplatform")` (or `org.jetbrains.kotlin.multiplatform`) with Apple targets, usually beside an `iosApp/` | JDK, Gradle, Android SDK, the `~/.konan` cache | simulator tests |
| `flutter` | a `pubspec.yaml` with `flutter:` | Flutter, a JDK unless `java-version` is empty | simulator build |
| `rust` | a `Cargo.toml` | the pinned rust toolchain | none |
| `xcode` | an `.xcodeproj` or `Package.swift` as the app itself | Xcode (`xcode-version`), Gradle too when a `gradlew` is there | unsigned simulator build |
| `none` | nothing to install | nothing | none |

The conventional commands per stack are in `actions/setup-stack/defaults.sh`,
the one copy. A KMM repo used to call itself `android` or `gradle`; that still
works on Linux, but `kmm` adds the `~/.konan` cache without the catalog having
to name the multiplatform plugin, and gives the repo an iOS half. The `xcode`
commands read `$SCHEME` (set it in `env`) and `$XCODE_DESTINATION`, which
setup-stack resolves on macOS (`xcode-destination` below).

```yaml
with:
  stack: gradle
  install: ""        # "" means this repo has no such step
  build: ./gradlew assembleDebug ktlintCheck
```

`"@stack"`, the default, means that stack's conventional command. `""` means the
step does not exist here. Those are different intentions, and a plain default
cannot express both, because Gradle and Cargo resolve on demand and genuinely
have no install step.

There used to be a caller template per stack. It failed the way templates fail:
the Gradle one carried one product's task name, in a file every other Gradle repo
was told to copy.

### iOS builds

The Linux runners run everything a mobile repo can build on Linux: a `kmm`
repo's shared module (JVM side and host tests) and Android app, a Flutter
app's Android side. They never try an Apple target, which cannot link off
macOS. The iOS half (the stack's `ios` command in the table above) runs in a
separate `iOS` lane on GitHub's hosted `macos-latest`, and only for a pull request
labelled `ios`, because hosted macOS minutes bill at ten times Linux ones:

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, labeled]   # `labeled`: the label works before the next push

jobs:
  pr-checks:
    uses: dodi-smart/.github/.github/workflows/pr-checks.yml@v1
    with:
      stack: kmm
      single-job: true
      # Optional: the iOS command, here the framework tests and the app build.
      ios: >-
        ./gradlew iosSimulatorArm64Test &&
        xcodebuild build -project iosApp/iosApp.xcodeproj -scheme "$SCHEME"
        -destination "$XCODE_DESTINATION" CODE_SIGNING_ALLOWED=NO
      env: |
        SCHEME=iosApp
```

| Input | Default | Meaning |
|---|---|---|
| `ios` | `"@stack"` | The iOS command; `""` turns the job off |
| `ios-label` | `"ios"` | The pull request label that runs it |
| `xcode-version`, `xcode-destination` | `""`, `"auto"` | As for setup-stack |

The lane starts beside the others, runs the install and then the `ios` command
as its build phase (so `build-env` applies), and joins the `PR Checks` context:
absent without the label, red when the build fails. It is never part of `single-job`.
The label is read from the event, so without `labeled` in the caller's types it
takes effect on the next push.

A release can build it too, at the tag it just cut: `ios-build: true` on
`release.yml` adds the same job after the release job. See the release inputs.

### Design lint

An optional step for a design-system verifier (oxlint hosting `@shadcn/lint`),
separate from `lint` because it has its own exit code and its own ratchet.
Default `""` means the step does not exist -- every caller pinned at `@v1` is
unaffected until it opts in. No `@stack` default: there is no conventional
command for this, on any stack.

```yaml
with:
  design-lint: bun run lint:design --format=github
```

Warnings are advisory. `--max-warnings N` in the caller's own command is the
ratchet -- tighten it there as the count comes down.

### hk

An opt-in step that runs the caller's own [hk](https://hk.jdx.dev) config over
the whole tree, so the same `hk.pkl` that drives the local git hooks reports in
the shared CI. Default `false`: every caller that never sets it behaves exactly
as before, and no new permission is needed. It sits beside `lint` and replaces
nothing.

```yaml
jobs:
  pr-checks:
    uses: dodi-smart/.github/.github/workflows/pr-checks.yml@v1
    with:
      stack: bun
      hk: true
```

With `hk: true`, `checks` (or `all`, with `single-job`) runs `install`, then
`jdx/mise-action` (which installs the tools the caller's `mise.toml` pins), then
`hk check --all --sarif hk.sarif`, then the remaining phases. `--all`, never
`--pr`: type-aware and cross-file rules need the whole tree. A red `hk check`
fails the job but does not skip the remaining phases, so lint and the rest still
report in the same run; a failed install does stop them.

Findings show in the job log, and the first 50 KB of hk's output is appended to
the job summary. The SARIF file is kept as an `hk-sarif-<n>` artifact (one day;
`<n>` tells two calls of `pr-checks.yml` in one workflow apart), even when
`hk check` failed. This workflow does not upload it to code scanning:
that needs `security-events: write`, and GitHub checks a called workflow's
permissions when the run starts, so every caller would have to grant it, hk on
or off. A repo that wants code scanning downloads the artifact in its own
workflow and runs `github/codeql-action/upload-sarif` there.

### dependency-check

An opt-in step that scans the lockfiles a pull request changed for known
vulnerabilities and reports only the ones the pull request introduces
(`actions/dependency-check`, osv-scanner underneath). Default `false`, and no new
permission: it reads with the `contents: read` and `pull-requests: read` that
`checks` and `all` already hold.

```yaml
jobs:
  pr-checks:
    uses: dodi-smart/.github/.github/workflows/pr-checks.yml@v1
    with:
      stack: bun
      dependency-check: true
      dependency-check-fail-on: none   # none | low | moderate | high | critical
```

`dependency-check-fail-on` defaults to `none`, which reports and never blocks.
Any other value fails the job on a new finding at or above that severity (one
with no score counts as high), and on a scan that could not run. It is a step of
`checks` (or `all`, with `single-job`) after the phases and before commitlint, so
a red lint does not hide it, and a docs-only change skips it. A dependency bot's
pull request is skipped too, because `deps-verify` owns those. The findings are in
the job summary. It never uses `dependency-review-action`: that needs GitHub Advanced Security on
private repos and a `security-events` scope, which would fail every caller at
startup.

It reads `Package.resolved` (SwiftPM, against OSV's SwiftURL advisories) and
`pubspec.lock` like the other lockfiles. A changed `Podfile.lock` is named in
the summary as not checked: osv-scanner can read the pods, but OSV has no
CocoaPods advisories to match them against, so a scan would report clean
having checked nothing. `Self test` re-asserts that against the pinned
osv-scanner.

A Gradle build without dependency locking has no lockfile, so this step sees
none of its dependencies, and says so when a build script changes. Turn locking
on (`./gradlew dependencies --write-locks` writes `gradle.lockfile`, which the
step reads), or submit the resolved graph to GitHub's dependency graph from the
default branch, where Dependabot alerts on it. That needs `contents: write`,
which no `pr-checks.yml` job holds, so it is a workflow of the repo's own:

```yaml
# .github/workflows/dependency-submission.yml
name: Dependency submission
on:
  push:
    branches: [main]
permissions:
  contents: write
jobs:
  submit:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with: { persist-credentials: false }
      - uses: actions/setup-java@v6
        with: { distribution: temurin, java-version: '21' }
      - uses: gradle/actions/dependency-submission@v6
        with:
          build-scan-publish: false
```

### One job or three

`pr-checks.yml` splits light work from heavy by default. `single-job: true`
collapses it onto the heavy runner.

Everything that runs your code is one matrix job, `lanes`, and `pick` lists only
the lanes that have work, so a pull request's checks list has no skipped rows.
Each lane keeps the name its job had:

| Lane | Runner | Runs | When |
|---|---|---|---|
| `checks` | light | install, lint, design-lint, typecheck, then `hk`, `dependency-check`, zavet, React Doctor and `commitlint` when on | split shape; on a docs-only change only for commitlint and zavet |
| `test` | heavy | install, test, and hands the coverage report over | split shape, with a test command |
| `build` | heavy | install, build | split shape, with a build command |
| `all` | heavy | everything `checks`, `test` and `build` do | `single-job: true` |
| `iOS` | hosted Mac | install, the `ios` command | a labelled kmm, flutter or xcode pull request (see [iOS builds](#ios-builds)) |
| `Zavet Check` | light | the zavet checks, with their own setup | `zavet: true` when `zavet-stack` is another stack or `zavet-install` is set |

Each lane checks out once and sets the stack up once.

Use it for Gradle. Three jobs mean three configuration phases and no shared
daemon. One job keeps one checkout and one warm `GRADLE_USER_HOME`. The split
stays the right default for a cheap, independent lint.

A command that resolves to empty is skipped, and for `test` and `build` that
means the lane is not listed at all, so no heavy runner is provisioned for it.

`env` (newline `KEY=VALUE`) reaches every command step, which is where build
tuning like `GRADLE_OPTS` belongs. `build-env` applies to the build step
alone, and is parsed exactly like `env`: blank lines and `# comment` lines are
skipped, and the first `=` splits the name from the value.

```yaml
with:
  stack: android
  single-job: true
  lint: ""
  typecheck: ""
  test: ""
  build: ./gradlew --build-cache --parallel assembleDebug ktlintCheck --continue
  env: |
    GRADLE_OPTS=-Dorg.gradle.daemon=false -XX:MaxMetaspaceSize=512m
  coverage: kover
  coverage-path: app/build/reports/kover/reportDebug.xml
```

Either shape runs behind ONE `pick` job, not two. It resolves both the light and
the heavy runner and the lanes, so picking twice costs one job instead of two. It
needs no checkout: it reads the changed files through the API. `pick` and the closing `PR Checks` summary run no caller
code, so in a private repo they run on the control pool and bill no GitHub-hosted
minutes (a public repo or fork PR keeps `ubuntu-latest`). `PR Checks` also writes
a "Where it ran" table of every job's runner and queue time to its summary.

### Coverage

`coverage` picks how a coverage comment is made. It is `none` by default, which
posts nothing. Otherwise the `test` (or `all`) lane hands the report your tests
write to the `PR Checks` job, which posts the comment once every lane has passed.
`PR Checks` runs none of your code, so it is the only job holding the write token.
`AGENTS.md` has the reasoning.

| `coverage` | Your test command must write | `coverage-path` | Comment from |
|---|---|---|---|
| `none` | nothing | ignored | none |
| `vitest` | `coverage/coverage-summary.json` and `coverage/coverage-final.json` (reporters `json-summary` and `json`) | ignored | `vitest-coverage-report-action`. Thresholds come from your vitest config |
| `kover` | a Kover XML report | required, for example `app/build/reports/kover/reportDebug.xml` | `kover-report` |
| `lcov` | an LCOV file | optional, default `coverage/lcov.info` | `actions/lcov-report` |

`coverage-min-overall` and `coverage-min-changed` are percentages that fail
`PR Checks` when a figure is below them. `0`, the
default, means no floor. `vitest` takes its floors from the vitest config
instead. With `kover`, only `coverage-min-overall` fails the job;
`coverage-min-changed` is marked in the comment but not enforced, because
`kover-report` cannot tell "no changed file in the report" from 0%.
`kover-report` runs only on pull requests and pushes; a manual or scheduled
run skips the report and the floor with a notice, instead of failing.

`lcov` takes anything that emits LCOV. Overall coverage is lines hit over lines
found across the whole file. Changed-file coverage covers only the files the
pull request touches that the report lists, so docs and config do not count as
0%. The comment shows both figures and the lowest changed files.

```yaml
# bun
with:
  stack: bun
  test: bun test --coverage --coverage-reporter=lcov
  coverage: lcov
  coverage-min-overall: 70

# Rust
with:
  stack: rust
  test: cargo llvm-cov --lcov --output-path lcov.info
  coverage: lcov
  coverage-path: lcov.info
```

### When `build` starts

In the split shape `build` is a lane beside `checks` and `test`, so all three
start right after `pick` and a push waits for the slowest of the three, not for
two in a row.
That takes about a minute off every PR, and a heavy job queues on its own pool
instead of spilling onto light runners. The cost is one build spent on a push
that then fails lint. The `pr-checks` summary needs `checks`, so a failed lint
fails the required context all the same. `single-job` is unaffected.

### Timings in the job summary

Every lane runs its commands through `actions/run-phases`. Each lane's summary
lists every phase that has a command, in order (`install`, `lint`, `design-lint`,
`typecheck`, `test`, `build`, `smoke`), with its result, its seconds and its peak
memory:

| phase | result | seconds | peak memory |
|---|---|---|---|
| install | passed | 14 | 410 MiB |
| lint | passed | 9 | 530 MiB |
| typecheck | failed (exit 2) | 21 | 1.8 GiB |
| test | not run | - | - |

Each phase is a collapsed log group. The first failure stops the run, and the
phases after it are listed as `not run`. A phase with no command is left out.

The peak memory is what tells you whether a test or build really needs a heavy
runner, or only asks for one. `run-phases` also returns the largest of the
phases as the `peak-rss` output, in whole MiB: the largest plain figure, so an
upper bound (below) never counts. For each phase it takes the first of these
that applies:

1. **The job's cgroup v2 `memory.peak`, when it rose during the phase.** The new
   value is that phase's peak. It counts every process in the cgroup, page cache
   included.
2. **`/usr/bin/time`** (GNU `-f %M`, or BSD/macOS `-l` on a self-hosted Mac),
   when the peak did not rise or there is no cgroup. That is the peak resident
   set of the largest single process, **not the sum** of a phase's processes, so
   a build that forks many workers reads low.
3. **An upper bound** when there is a cgroup but no `time`: `<= 530 MiB`, the
   cgroup's peak from before the phase. The phase used at most that much.
4. **`-`** without either, and `peak-rss` is empty. Nothing fails.

`memory.peak` cannot be reset per phase before Linux 6.12, so in a long-lived
runner container it is an old maximum and many phases do not raise it. We do not
reset it even where we could, because the write changes what other readers of
that cgroup see. A footnote under the table says where the figures come from.

Measuring never changes a phase's exit code, and nothing it reports reaches the
phase's output or `log-dir` file.

**Right-sizing `heavy-weight`.** In `pr-checks.yml`, `test` and `build` take the
heavy pool by default. Read their peak-memory column over a week of pull
requests: when both stay well under a light runner's memory, set
`heavy-weight: light`. The large runners also carry `light`, so GitHub's queue
then spreads those jobs over both pools instead of queuing them on the large one.
Go by the cgroup figure, not by a `/usr/bin/time` one: `time` reports the
largest single process, so a build that forks many workers reads low.

### Docs-only changes, and the one context to require

`pick` also decides whether the change is docs-only: every file the PR touches
must match one of `docs-only-paths` (newline-separated globs, default `**.md`
and `docs/**`), read from the pull request's file list through the API, or on a
push from the files that push changed. When it is, no lane
runs but `checks`, and that only to carry `commitlint` and zavet when they are on,
with no install or other phase, on the light runner even with `single-job`, because
the commit messages and the knowledge layer are not the files. The default catches a Markdown-only change; widen it
per caller for e.g. `docs/** design/**`.

```yaml
with:
  stack: bun
  docs-only-paths: |
    **.md
    design/**
```

A skip is only ever a positive finding. On any event but a pull request or a push,
and on every doubt `actions/changed-files` has (a new branch, a force push, a list it
could not read in full), `docs_only` is `false` and every job runs as normal.

On a push the question is what that one push changed, not what changed since the
last green run. So a code push whose run never finished stays unchecked on the
branch when a docs-only push follows it, though its pull request did check it. That
happens when `concurrency` cancels a running push, and also without
`cancel-in-progress`, because GitHub drops a waiting run when a newer one joins the
same group. A caller that needs every push checked puts `github.sha` in the group of
its push runs.

To skip one expensive job and keep the rest, call this workflow from a second job
with its own `docs-only-paths`. The list then applies to that job alone. Matching has
no negation, so name each file under `.github/` that is safe to skip. A glob over the
whole directory would also skip a change to the workflow that runs the build.

`pr-checks.yml` grants `contents: read` at the workflow level, so a job that
needs more asks for it: `pick` and `lanes` read pull requests (the file list,
commitlint, dependency-check, zavet's author, React Doctor), and only `PR Checks`
writes them, for the zavet, React Doctor and coverage comments, so no lane runs
your code beside a write token. A checkout in these workflows never keeps the job
token in its git config, so a caller's install, test and build scripts cannot read
it. Only a lane that runs zavet or React Doctor clones full history.

This is also why a caller should **not** add `paths-ignore: ['**.md']` to its
own `on: pull_request:` trigger to get the same effect. `paths-ignore` skips
the entire workflow, which means the workflow never runs and creates **no**
status-check context at all -- and a branch ruleset that requires one then
waits on that pull request forever, because a check that was never created can
never turn green. `docs-only-paths` gets the same skip without losing the
context.

That context is `PR Checks`, a summary job that runs unconditionally
(`if: always()`) after everything else, whether or not any lane ran. It fails
if a lane failed or was cancelled, or a coverage floor is breached, and passes --
printing "docs-only change, checks skipped" -- when no lane had work. It is the
one job a branch ruleset should require: `<caller job id> / PR Checks` exists on
every push in both single-job and split mode, while a lane's check run exists
only when the plan lists it (`checks / checks` in one shape, `checks / all` in
the other), so none can be named in a ruleset that has to work for every caller.
The same goes for `checks / Zavet Check`, gone whenever zavet runs inside
`checks` or `all`, and for `checks / Coverage` and `checks / React Doctor`, gone
for good (with the `React Doctor` commit status), since both run inside a lane
or `PR Checks` now.

### The release branch only gets releases

A repo that develops on `develop` and releases from `main` should send nothing
else to `main`: a feature merged straight there ships without ever passing
through `develop`, and a breaking change cuts a major. So a pull request whose
base is `release-branch` (default `main`) fails the `pick` job, and with it
`PR Checks`, unless it is one of two things:

- a release: the default branch merged in, from this repository, or
- a security patch, in a repository that opted in with the `security_hotfix`
  repository property set to `enabled`. It comes from a `fix/security-*` branch,
  or is Renovate's `[SECURITY]` update; its title is a conventional `fix` without
  `!`; and none of its commits is a `feat`, has `!` before the colon, or carries
  a `BREAKING CHANGE` footer. That is what keeps it a patch release.

The property is off for every repo until someone turns it on, and anything but
`enabled` counts as off, an API error included. A repo whose default branch is
`main`, and any pull request to another base, is not touched. The check only
says no: it makes the pull request unmergeable where a ruleset requires
`checks / PR Checks` on the release branch, so add that ruleset to a repo that
opts in. Enabling the lane also needs Dependabot alerts on, Renovate watching
`main` (see [Renovate](#renovate)), and a way for the patch to flow back into
`develop` after it releases.

A lane PR can merge unattended, through `deps-automerge.yml`'s `hotfix` step
(policy `hotfix`, see [Dependency automerge](#dependency-automerge)). The gate
derives the target guard's verdict again from the live PR and merges only on
`lane`, with `checks / PR Checks` green (dependency-check included, where the
repo runs it) and `review / verdict` approving the head. The gate asks pr-review
for that review itself. It applies to both kinds of lane PR, Renovate's
`[SECURITY]` update and a `fix/security-*` branch a person or an agent wrote, so
there is no commit-author rule: the patch-only rule and the review stand in for
it. The merge is a squash under the PR's `fix:` title, so the release is a
patch. `HOTFIX_AUTOMERGE` set to `false` stops it, and every lane PR then waits
for a person.

### One workflow instead of three

A repo that calls `pr-checks.yml`, `zavet-check.yml` and `react-doctor.yml`
starts three workflow runs per push, and each of the last two starts its own
runner picker job. `pr-checks.yml` already has one `pick` job, so zavet and
React Doctor are opt-in steps there. React Doctor runs in `checks` (or `all`)
when the pull request changes a file matching `react-doctor-paths`. Zavet is a step of `checks` (or `all`) when `zavet-stack` is `none` or
the repo's stack and `zavet-install` is empty: it then reuses that lane's
toolchain and install, and costs only a full-history checkout of it. Otherwise it
gets its own light `Zavet Check` lane that sets itself up. `commitlint` is a step
of `checks` and `all` rather than a job, so a repo with it enabled saves a job
start too.

```yaml
jobs:
  checks:
    uses: dodi-smart/.github/.github/workflows/pr-checks.yml@v1
    with:
      stack: bun
      zavet: true
      zavet-stack: bun            # the toolchain the decision checks run on
      react-doctor: true
      # Optional: zavet-audit (report-only sweep), zavet-install (defaults to
      # install; set it when a check reads build output), react-doctor-paths
      # (defaults to **.ts, **.tsx, **.js, **.jsx and package.json).
    secrets: inherit
```

Then delete the caller's `zavet-check` and `react-doctor` jobs, and their
`paths:` filter if it existed only for React Doctor.

`zavet-dir` sets where the layer lives and `react-doctor-directory` which project to scan. The React Doctor step uses React
Doctor's defaults, so it stays advisory (`scope: changed`). It posts no commit
status: the `React Doctor` status context of the old job is gone, and its score
is in the comment and the lane's job summary. A repo that needs to
tune scope or version asks for that input on `pr-checks.yml`: `react-doctor.yml`
is deprecated and removed at v2.

**Neither result fails `PR Checks` unless you ask.** By default a failed zavet
or React Doctor step leaves its lane green (`continue-on-error`) and reports
through its annotations, the job summary and its comment, while
`<caller job id> / PR Checks`, the required context, stays green and the PR stays
mergeable. To make one block the merge, set its input:

```yaml
      zavet-blocking: true          # a failed Zavet Check fails PR Checks
      react-doctor-blocking: true   # React Doctor fails on errors, and PR Checks on it
```

Both default to `false`, because an advisory check that silently starts blocking
merges is worse than one that reports. `react-doctor-blocking: true` also passes
`blocking: error` to React Doctor, so an error-severity finding fails its lane;
warnings still report. A pull request touching no matching file runs no scan.
Both comments are posted by `PR Checks`, from the report each lane uploads,
because no lane holds a write token, and each is deleted once its check is clean.

`commitlint` runs the commitlint CLI (`actions/commitlint`, pinned by lockfile)
as the last step of `checks` (the light runner) or `all`, and it runs even when an
earlier phase failed. It reads the pull request's commit messages and its config
through the API, so a push or dispatch skips it. With no config it lints against the org
preset, `@dodi-smart/commitlint-config`: config-conventional with the body and
footer line limits as warnings at 180 and the header limit an error at 180
(agent-written commits carry long `Why:` lines and session URLs). A repo that has
its own rules extends the preset by name and adds only what is its own:

```json
{ "extends": ["@dodi-smart/commitlint-config"], "rules": { "scope-empty": [2, "never"] } }
```

The config is read at the pull request's base commit, so a pull request cannot
change the rules it is linted by: a config change takes effect once it merges.
A JSON config's `extends` may name only a package in the pinned set,
`actions/commitlint/package.json`. Anything else, a relative path included, fails
the run with the allowed list, because nothing is installed on a config's say-so.
A config in another format
(a `.js` file, say) is not checked, and an import outside the pinned set fails to
resolve. To allow another package, add it to that `package.json`. The pinned
set is installed with `npm ci --prefer-offline` on every run (a cache saved on a
pull request is unreadable by other pull requests), and the action installs Node
only when the job's own is older than 22.12. The preset is not published, so its name resolves
in this action only: a local commit-msg hook cannot load a config that extends it.

### setup-stack inputs and outputs

Inputs beyond `stack` and the command overrides:

| Input | Default | Meaning |
|---|---|---|
| `env` | empty | Newline `KEY=VALUE` for every command step. Written to the file named by the `env-file` output, because `$GITHUB_ENV` refuses `NODE_OPTIONS`. |
| `build-env` | empty | The same format and the same parser, for the build command only. Written to the `build-env-file` output. |
| `bun-version` | `auto` | See below. |
| `rust-toolchain` | `stable` | Passed to the pinned rust toolchain action: `stable`, `nightly`, `1.89.0`, or any rustup specifier. |
| `next-cache` | `auto` | Keep Next.js's `.next/cache` between jobs: `auto`, `true` or `false`. See Caches. |
| `ios` | `@stack` | The iOS command for `kmm`, `flutter` and `xcode`, run only by a macOS job (see iOS builds). |
| `xcode-version` | empty | For `xcode`, and for `kmm` and `flutter` on macOS. Empty takes the runner's default. |
| `xcode-destination` | `auto` | On macOS, for `xcode`, `kmm` and `flutter`: exported as `XCODE_DESTINATION` for every later step. `auto` is the first iPhone of the newest iOS runtime the runner lists, by id, so no device name goes stale when an image drops it; with none it falls back to `generic/platform=iOS Simulator` (builds, no tests) and warns. Anything else is used as given. |

Outputs: `env-file` and `build-env-file` (both always written, empty when
nothing was given, so source them unconditionally), plus the resolved `install`,
`lint`, `typecheck`, `test`, `build`, `design-lint` and `ios` commands, and
`xcode-destination` (empty off macOS). `cache-enabled`
is `true` when the job uses the GitHub Actions cache (hosted, or self-hosted
macOS without `RUNNER_PERSISTENT_CACHE`) and `false` when isolated, on
self-hosted Linux, or with a runner cache directory. `cache-save` is `true`
when the job may also write it: the cache is on and the ref is the default
branch. A caller with a cache of its own passes `cache-save` on, as
`pr-checks.yml` does to `actions/hk-check` for mise.

```sh
. "$ENV_FILE"          # every command step
. "$BUILD_ENV_FILE"    # the build step only
```

**Bun follows the repo.** `bun-version: auto` (or empty) installs the version the
repo pins, so CI runs what developers run and a frozen install does not fail on a
lockfile format the newest bun changed. It checks, from the checkout root and in
this order: `package.json` `packageManager` (`bun@x.y.z`, any `+sha` suffix
dropped), `.bun-version`, `.tool-versions` (`bun x.y.z`), `mise.toml` and
`.mise.toml` (`bun = "x.y.z"` under `[tools]`). The step log says what it chose
and from where. When none names bun it installs `latest` and prints a notice.
Any explicit version, `latest` included, is used as given. The repo must be
checked out before `setup-stack` runs.

**Rust is pinned.** The toolchain action is pinned to a commit of its `master`
branch (it publishes no version tags), and Renovate can still move that pin.

### Caches

`setup-stack` resolves the mode from `isolate`, `cache` and the runner:

- **Verification jobs isolate.** `deps-verify` pins caches to `RUNNER_TEMP` with
  GitHub cache off, because a verification job that can see yesterday's tree is
  not verifying.
- **Self-hosted Linux uses home dirs**, so the per-runner named volumes are
  actually read. GitHub cache stays off there.
- **Dart build hooks are reused at the path that built them.** Flutter's
  native-asset hooks (OpenCV, SQLite) compile for minutes per job, and their
  output in `.dart_tool/hooks_runner` records absolute paths, so it is reusable
  only at the same path. `actions/dart-hooks-cache` runs after the checkout of
  every Flutter lane. On a self-hosted Linux slot, whose workspace path never
  changes, the checkout does not clean and the action cleans everything else,
  keeping that output until it passes 3 GB. On hosted runners and the Macs it is
  the Actions cache, at the workspace path every run gets: an exact key (OS,
  architecture, Flutter version, lockfiles), saved from the default branch only.
- **Self-hosted macOS caches like hosted.** Those runners are image-based VMs
  that start every job with an empty home, so `cache: auto` is true there and
  nothing else would persist.
- **Only the default branch writes the Actions cache.** An entry saved on a
  pull request ref is scoped to that PR and no other PR can read it, and on the
  Mac hosts the transfer is slow (a 473 MB entry took minutes to save and 157 s
  to restore). So `setup-gradle`, `rust-cache` and the Kotlin/Native cache save
  from the default branch only and every other ref restores. A repo whose checks
  run only on `pull_request` never saves an entry, so every pull request starts
  cold. A `push` run on the default branch seeds them: the caller template runs
  `pr-checks.yml` on every merge there for that reason. The opt-in jobs report
  without commenting on such a run.
  `RUNNER_PERSISTENT_CACHE` below needs none of that.
- **Rust: one cache entry per matrix leg, and never a relocated `target`.**
  rust-cache keys on the job id, which every leg of `pr-checks`' `lanes` shares,
  so `setup-stack` adds `rust-cache-key` (pr-checks passes `matrix.id`). mise's
  `mr_boxington` (mbx) makes `target` a link into its own store; saved, that
  link dangles and every later restore fails cargo with `Not a directory`. So
  `rust-target-guard.sh` removes a `target` that is a link or a file right after
  the restore and, through the `rust-target-guard` output, after the lane's last
  build step, before the post-job save. The mbx store itself is saved in the same
  entry (`MBX_CACHE_DIR`, default `~/.cache/mbx`, capped by
  `MBX_GC_MAX_TOTAL_SIZE`, default `2GiB` per leg; a caller's values win). Where
  the Actions cache is off but a directory outlives the job (resolve's
  `cache_dir`), the store goes under it instead. `zavet-check` runs the guard
  before its save too. mbx's
  remote cache is not used: it needs an S3-compatible bucket or an mbx cache
  server, not the Actions cache.
- **`RUNNER_PERSISTENT_CACHE` makes a directory the cache.** When the runner
  exports that variable (its `.env` is exported into every job) as an existing
  writable directory, and the job is not isolated, `setup-stack` points
  `GRADLE_USER_HOME` at `$RUNNER_PERSISTENT_CACHE/gradle` and `KONAN_DATA_DIR`
  at `$RUNNER_PERSISTENT_CACHE/konan`, creates both, and turns every Actions
  cache off: `setup-gradle`, the Kotlin/Native cache, `rust-cache`,
  `flutter-action` and setup-bun's. The directory is the cache, as the named
  volume is on Linux. It works on any OS and is aimed at the Mac VMs. A value
  that is not a writable directory logs a warning and the usual mode applies;
  it never fails the job. The step's `persistent` output and its log line show
  which one was used.
- **`~/.pub-cache` is job-scoped in every mode.** A home dir is only worth using
  if a volume backs it, and the image mounts none for pub.
- **Hosted uses one mechanism per stack**, `setup-gradle` / `rust-cache` /
  `flutter-action`. Never a package store, and never `restore-keys` on one, which
  is how a partial tarball comes back on every retry.
- **setup-bun's cache of the bun executable follows the same mode**, so it is
  off on self-hosted Linux, where a moved work dir made it restore bun to the
  wrong path.
- **`.next/cache` is kept for Next.js apps** (`next-cache`, default `auto`):
  every directory with a `next.config.*` within three levels, for stack `bun`
  or `node` (`true` takes any stack, and the root when none is found). Where a
  directory outlives the job (`RUNNER_PERSISTENT_CACHE`, else `~/.cache` on
  self-hosted Linux), `.next/cache` becomes a link into
  `<dir>/next/<owner>-<repo>[/<app dir>]`, out of reach of checkout's clean.
  Elsewhere, when the Actions cache is on, `actions/cache` keeps it, keyed on
  the lockfiles and then the commit's tree. Always off when isolated.
- **Gradle repos with a cache on** get `setup-gradle`, including `stack: xcode`
  when the repo has a root `gradlew`. A repo whose `gradle/libs.versions.toml`
  names the multiplatform plugin and a `kotlin` version (any `kmm` repo whose
  catalog has a `kotlin` version) also caches `~/.konan`,
  Kotlin/Native's toolchain, keyed on OS, arch and that version alone. Both need
  the repo checked out before `setup-stack`.
- **The `~/.konan` entry is saved only on a miss**, by `actions/cache`'s post
  step after the build, never by an inline `actions/cache/save`, which would
  store an empty or partial `~/.konan`.

**Optional: a persistent cache for the Mac VMs.** On each Mac host, start the VM
with a directory share, one directory per VM:

```sh
tart run --dir=ci-cache:$HOME/ci-cache <vm>
```

Never share one directory between two VMs running at once: Gradle's and
Kotlin/Native's locks are not reliable across two guests on one share. Then set
`RUNNER_PERSISTENT_CACHE=/Volumes/My Shared Files/ci-cache` in the runner's
`.env` inside the VM image. The Gradle distribution and Kotlin/Native's
toolchain then survive the VM, which removes both the download and the Actions
cache transfer. The path contains spaces; `setup-stack` quotes it everywhere,
and a caller's shell step that reads `GRADLE_USER_HOME` or `KONAN_DATA_DIR` has
to quote it too.

**Never cache a project build directory.** Not `build/`, not `*/build`, not
`.gradle`. `*/build/intermediates` holds absolute paths and the workspace root is
not stable between runners, so AGP rejects its own inputs. A per-SHA key also
misses on every commit by construction, then falls through `restore-keys` to
whatever another branch left behind. It surfaces as a compile error in a file the
pull request never touched. Reuse of compiled output is the build tool's job, by
content hash, and `setup-stack` already wires it up.

`.next/cache` is the exception, and the only cache that takes `restore-keys`:
Next addresses its own entries by content, so an entry from another commit is
reused where it fits. `build/` and `.gradle` hold absolute paths; Next's cache
does not. The rest of `.next` is never cached.

## Supabase checks

`supabase-checks.yml` covers the Supabase-side checks a bun/node `pr-checks.yml`
run never touches: a Deno edge-function check, a generated-types check, pgTAP
tests, the database advisors, a declarative schema drift check, and a lint of the
migrations a pull request changes. Every one is off until you turn it on. `concurrency`, `paths:`
and the dispatch-aware draft gate stay with you, same as `pr-checks.yml`.

The job graph has the shape of `pr-checks.yml`. `Plan` reads the
inputs and the pull request's file list and emits the lanes this run needs.
`lanes` runs them, one matrix leg each. `Supabase Checks` is the one row to
require: a lane that failed or was cancelled fails it, and no lane at all passes
it. A feature left off, or a pull request that touches none of its paths, books
no runner and leaves no row.

| Lane | Runs when | Steps | Runner |
|---|---|---|---|
| Database | a database check is on and the pull request touches its paths: `migrations-paths` for types, the seed and the advisors, plus `supabase/tests` for pgTAP, plus `schema-path` and `supabase/config.toml` or `config.jsonc` for the drift check | one CLI install, a throwaway signing key when the config names a missing one, at most one local stack, then each enabled check; a failing check does not stop the next | hosted: on the fleet a job runs in a container on a shared daemon, where `db start` publishes ports on the host and the CLI polls the container |
| Edge Functions | `deno-dir` is set and the pull request touches it, the root `deno.json`/`deno.jsonc`/`import_map.json`, or `supabase/config.toml` or `config.jsonc` | `deno check`, `deno lint` | light pool on a private repo, hosted otherwise |
| Migration Lint | `migration-lint` is on and the pull request touches `migrations-path` | squawk over the changed migrations | light pool on a private repo, hosted otherwise |

| Input | Default | Meaning |
|---|---|---|
| `cli-version` | *(required)* | Supabase CLI version, pinned exact with a `renovate: datasource=npm depName=supabase` marker tracking the same `supabase` devDependency the repo installs from. Generated types must come from that same CLI or the diff below fails on formatting, not schema. |
| `types-path` | `""` | Path of the committed generated types. Empty turns the types check off. |
| `migrations-paths` | `supabase/migrations`, `supabase/seed.sql` | Newline-separated paths (a directory covers what is under it) or globs whose change starts the database checks on a pull request: types and the seed on these, pgTAP also on `supabase/tests`, the drift check also on `schema-path` and `supabase/config.toml` or `config.jsonc`. Blank means no filter. Any event that is not a pull request always runs them. |
| `seed-check` | `false` | Re-apply `supabase/seed.sql` after `db start` to prove it is re-runnable. |
| `deno-dir` | `""` | Directory of Deno-only source, e.g. `supabase/functions`. Empty turns the Edge Functions lane off. |
| `pgtap` | `false` | Run `supabase test db` in the Database lane. |
| `advisors` | `false` | Run `supabase db advisors --type all` in the Database lane, against the local stack after `db start` has applied the migrations, so a table without RLS, an unindexed foreign key or a mutable `search_path` fails the pull request that adds it. Starts on `migrations-paths`, like the types check. Needs a CLI that has `supabase db advisors`; the step says so and fails when it does not. |
| `advisors-fail-on` | `error` | The lowest advisor level that fails the step: `none`, `info`, `warn` or `error`, passed as `--fail-on`. `none` prints the findings and stays green, for a repo still clearing its baseline. Any other value fails the step before the CLI runs. |
| `migration-lint` | `false` | Lint the migrations a pull request adds or changes with [squawk](https://squawkhq.com), in the Migration Lint lane. |
| `migrations-path` | `supabase/migrations` | The one directory the Migration Lint lane lints. Not `migrations-paths` (plural): that is the list of paths whose change starts the Database lane. Only `*.sql` files the pull request added, modified or renamed under this path are linted, so a migration already applied never fails a pull request. |
| `migration-lint-excluded-rules` | `""` | squawk rule names to skip, separated by commas or whitespace. Passed as `--exclude`, which replaces `excluded_rules` in the repo's `.squawk.toml`; every other setting in that file (`pg_version`, `assume_in_transaction`, `excluded_paths`) still applies. |
| `migration-lint-blocking` | `false` | `false` reports findings as warnings and the lane stays green, so the baseline is visible first. `true` fails the lane on any finding. squawk failing to install or run fails it either way. |
| `schema-drift` | `false` | For a repo whose schema lives in `supabase/schemas` and whose migrations are generated from it: fail when `supabase db schema declarative sync` would write a new migration. Needs CLI 3. A step of the Database lane, always on the native runtime. |
| `schema-path` | `supabase/schemas` | The declarative schema directory. A change to it, to `migrations-paths` or to `supabase/config.toml` or `config.jsonc` starts the drift check on a pull request. |
| `schema-drift-strict-coverage` | `true` | Pass `--strict-coverage`, so an object the diff engine cannot manage fails the check instead of being left out with a warning. |
| `deno-version` | `v2.x` | Passed straight to `denoland/setup-deno`. |
| `timeout-minutes` | `30` | Per lane. |

`Plan` reads the pull request's file list through the API instead of cloning the
history. Reading it needs `pull-requests: read` on the token; a caller that
narrows `permissions:` must keep it, and without it every enabled lane runs
rather than none. The local stack's Docker images are cached between
runs under an exact key: CLI version, runner OS and architecture, and a hash of
the Supabase config (`config.toml` or `config.jsonc`) and any
`supabase/.temp/*-version`. A pull request's first run pulls them, since a cache
saved on a pull request is visible to that pull request alone. Run these checks
on pushes to the default branch as well, and every pull request reads what those
runs saved.

The Migration Lint lane reads the same file list, installs one pinned squawk binary
(checked against the release's sha256 digest) into the runner's temp directory,
and lints the changed migrations only. Findings are annotations on the file and
line, plus a table in the job summary. Turn `migration-lint-blocking` on once the
baseline is clean. When no file under `migrations-path` changed the lane does
not run. On any event but a pull request there is no diff, so it reports success
without linting. When the file list cannot be read in full (an API error, or the
3000-file cap) it lints every `*.sql` under the path rather than none. It needs
only the `pull-requests: read` the plan already uses.

The drift check (`schema-drift`) is for a repo that declares its schema in
`supabase/schemas` and generates every DDL migration from it. Its unit tests
often load the schema files straight into a database, so nothing else notices a
schema edit committed without its migration, or a migration hand-written without
the schema change, and `db push` would deploy a schema nobody declared. The step
runs the command the repo's `db:sync` script runs, `supabase db schema
declarative sync --no-apply --strict-coverage`, on a clean checkout: the CLI
replays the migrations into one throwaway database, loads the schema files into
another and diffs them. Any migration it writes is the drift: the step prints it
to the log and the job summary and fails. It always runs on the CLI's native
runtime (stack mode, every service a host process), whatever `runtime` says, so
it needs no Docker daemon and caches only the services the diff uses. Stack mode
is set for that step alone, so a Docker stack in the same lane keeps working.
The Supabase config must be one stack mode accepts, which a native local stack
needs anyway.

```yaml
jobs:
  supabase:
    if: github.event_name == 'workflow_dispatch' || github.event.pull_request.draft == false
    uses: dodi-smart/.github/.github/workflows/supabase-checks.yml@v1
    with:
      # renovate: datasource=npm depName=supabase
      cli-version: 3.2.0
      types-path: src/lib/supabase/database.types.ts
      seed-check: true
      deno-dir: supabase/functions
      pgtap: true
      # Fails on an `error` finding; `advisors-fail-on: none` to see a baseline first.
      advisors: true
      # Opt in advisory first; add `migration-lint-blocking: true` once clean.
      migration-lint: true
      migration-lint-excluded-rules: require-concurrent-index-creation
      # The repo keeps its schema in supabase/schemas and generates migrations.
      schema-drift: true
```

## Runners

`pick-runner.yml` takes a semantic `weight` and resolves it to a `runs-on`
selector. It is a thin wrapper around `actions/pick-runner`, the composite action
that does the actual selecting; call the action directly from inside a job you
already have (as `pr-checks.yml`'s `pick` job does, twice, and as every agent
workflow's `gate` job does, once, after `agent-gate` decides the run should
proceed) rather than adding a job just to reuse the workflow.

The picker is **static**. It makes no API call, mints no token and lists no
fleet. It maps a weight to fixed capability labels, so it costs a few
milliseconds and cannot fail on a rate limit or a missing secret.

| `weight` | Selector | Use |
|---|---|---|
| `light` | `self-hosted,Linux,light` | lint, typecheck, checks, releases, reading a diff |
| `heavy` | `self-hosted,Linux,large` | builds, Docker, full suites |
| `agent` | `self-hosted,Linux,agent` | agent workflows: review, triage, assist |
| `apple` | `self-hosted,macOS,ARM64` | Apple toolchain, signing |
| `hosted` | none | forces `hosted-runner`, `ubuntu-latest` by default |

Selectors name capability labels, never an architecture and never a machine name.
A runner of any arch that joins a pool is picked up with no change here, and a
machine name would not survive re-registration.

`light` and `heavy` are tiers of intent, so ask for the one that describes your
work. They stay apart even when one pool could serve both, because re-tiering is
then two lines here instead of an audit of every caller.

### Overflow happens in GitHub's queue

There is no fallback and no `fell-back` logic. The large runners also carry the
`light` label, so a light job waits for whichever light-capable runner frees up
first, and a busy light pool overflows onto the large one by itself. `heavy`
selects `large` only, which no light-only runner carries, so a heavy build can
never land on a small host (exit 137). `fell-back` is always `false`.

`fallback` and `fallback-when` are deprecated: they change nothing, and a caller
that still passes either gets a warning naming it. They are removed once no
caller passes them. The two `GH_APP_*` secrets of `pick-runner.yml` are accepted
and ignored; the action takes no credentials at all.

### No run-time switch

Nothing repoints a weight at run time: no org or repository variable, no input.
A pool's labels change in `pick.sh`, in a release that goes through `next` like
any other. Keeping the self-hosted pools up is the job of their capacity and of
the runner monitoring, not of an escape to hosted runners.

Static `runs-on:` expression used by helper jobs that run no caller code:

```yaml
runs-on: ${{ fromJSON((github.event.repository.private && !github.event.pull_request.head.repo.fork) && '["self-hosted","Linux","light"]' || '"ubuntu-latest"') }}
```

`pr-checks.yml`'s `pick` and `PR Checks` use it with `"control"` in place of `"light"`; see AGENTS.md.

Public repos and fork pull requests **always** get hosted runners, with no way to
opt out. The runner group refuses public repos, and a fork PR would otherwise run
attacker-authored code on our own hardware against a cache the next job inherits.
That holds for the action and for the expression above, and `labels` cannot
change it.

The tools on a self-hosted image are bash, git, gh, jq, curl and Node. A helper
job that moves to `light` must not need anything else; `changed-files` also needs
`python3`, and `pr-checks.yml`'s `pick` warns if it is missing.

## Models

Every agent run names a `stage`, and `actions/pick-model` picks the model and
the turn cap from it, the issue's fields and what the gate already found. No
workflow names a model id, and self-test fails one that does. The first row
that matches wins.

| Stage | Opus when | Otherwise | Turn cap |
|---|---|---|---|
| triage, assist | always | | action default |
| implement | Effort High, Risk High or Critical, Severity S or P1, Priority Urgent, or Risk or Effort unset | Sonnet | action default |
| fix-ci | round 2 or later, Risk High or Critical, Severity S or P1, Effort High, Priority Urgent | Haiku on round 1 when only `hk check --all` failed, else Sonnet | 30 Haiku, 60 else |
| fix-review | always | | 60 |
| review | full review, sensitive paths or a `sec:` label | Sonnet for a review scoped to trailered commits | action default |
| deps-verify | CI red, or a major update | Haiku for a green patch or lockfile update, Sonnet for a green minor | 80 red, 40 major or Sonnet, 30 Haiku |
| fleet-sync | never | Sonnet | 40 |

Haiku runs only where a deterministic step already knows the answer and the
next step catches a miss: the automerge gate after deps-verify, and an Opus
round 2 after a lint fix that did not turn CI green. A full review stays on
Opus even at Risk Low, because on the merge tier it is the last check before
an unattended merge.

Each run writes one `Agent run` notice with the stage, model, rule, turns, cost
and wall-clock seconds, so the models can be compared from the annotations:

```
stage=review model=<id> turns=11 cost=1.0793 priced=table wall=412 pr=57 (review: full review, ...)
```

`pr=` or `issue=` names what the run worked on, when the event says: a pull
request, a `workflow_run` for one, a comment on one, or an issue.

The cost is the tokens the run used times `actions/pick-model/prices.tsv`
(`priced=table`), so every run is priced from one list. A model with no row
there falls back to the cost Claude Code reported (`priced=reported`) and warns.
A run that cannot be priced either way, or that failed before it left a result,
still writes the notice, with `cost=?` and `priced=none`: it is counted as
unpriced, never as free. Prices are API list prices, so on a subscription login
they are what the run would have cost, not what was billed. A model bump in
`pick.sh` adds its row to `prices.tsv`; `pick-model/test.sh` fails otherwise.

The model also needs a Claude Code version that knows it. An older one still runs
it, green, but at high effort and with output capped at 32K tokens. So run-agent
installs the version pinned in `actions/run-agent/claude-code.sh` and does not
wait for claude-code-action's own pin. Renovate keeps it current.

The agent session runs with every hook off (see run-agent's header), so a
time-capture tool wired through a repository's own hooks records nothing in
these runs. The notice is the record. To move every run
off a model at once, set the org variable `AGENT_MODEL_PIN` to a model id.
Every shared workflow forwards it to run-agent, and it wins over the policy
and over a caller's `model` input. A workflow that calls run-agent directly
forwards `model-pin: ${{ vars.AGENT_MODEL_PIN }}` itself. Unset it to go back to
the policy.

### Org additions to agent runs

Five org settings reach every agent run that a shared workflow starts, so a
tool the org uses in its agents is switched on once, not per repo.

| Setting | Kind | What it does |
|---|---|---|
| `AGENT_PLUGINS` | variable | Plugins added to the workflow's own, newline-separated |
| `AGENT_PLUGIN_MARKETPLACES` | variable | Marketplaces for those plugins |
| `AGENT_ENV` | variable | `KEY=VALUE` lines set for the agent |
| `AGENT_ENV_SECRET` | secret | The same, with the values masked. Its line wins when both name a key |
| `AGENT_HOOKS` | variable | Claude Code hooks for every run, as the JSON object a settings file's `hooks` holds |

The env reaches the agent and its hooks through claude-code-action's settings,
and never `GITHUB_ENV`, so the steps that publish after the agent do not see
it. run-agent refuses a key that would change the runner, the action or the
agent's credentials (`GITHUB_*`, `RUNNER_*`, `ANTHROPIC_*`, `CLAUDE_CODE_*`,
`PATH`, `HOME`, `GH_TOKEN`, `GIT_*`, `LD_*` and similar) and fails the step,
because a wrong key would be ignored without anyone noticing. The settings file
is deleted after the run.

Every run turns the repo's own hooks off (`disableAllHooks`), because the base
branch's hooks can name a script the PR head does not have. run-agent installs
`AGENT_HOOKS` as a managed settings drop-in instead, which that flag cannot turn
off, so a hook the org relies on in every repo (capture, audit) still runs. The
variable can carry hooks only: run-agent writes nothing but the `hooks` key and
fails the step on anything that is not an object of event lists. A hook command
should still exit 0 when the repo lacks the script it calls. Installing the
drop-in needs Linux and passwordless sudo; elsewhere the run warns and goes on
without the hooks. The drop-in is removed after the run.

Every run also sets `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS`, because
claude-code-action ends the run at the session's first result, before a
background subagent has reported. Subagents still run in parallel. A prompt
cannot count on `run_in_background`, for Bash commands included.

A workflow that calls run-agent directly forwards the five itself, as
`org-plugins`, `org-plugin-marketplaces`, `agent-env`, `agent-env-secret` and
`agent-hooks`.

## Versioning

Pin `@v1`. It is a moving tag, but it no longer moves on a merge: it moves when
a release is promoted (see [Releasing and channels](#releasing-and-channels)).
A breaking input change cuts `v2` rather than redefining `v1`.

Releases are cut by semantic-release from `main`, so the version comes from the
commit messages. `feat:` opens a minor, `fix:` a patch, and a breaking change
footer a major.

The major tag is derived from the version, so this works unchanged at `v2` and
beyond. Promoting `2.0.0` creates `v2` and **stops touching `v1`**, which freezes
at the last `1.x`. Callers pinned to `@v1` keep the old major until they choose
to move, which is the whole point of pinning a major.

One consequence to know before you cut a `v2`: `main` is the only release branch,
so once `2.0.0` ships there is no way to release a `1.x` patch. That needs a
maintenance branch added to `release.config.mjs`, for example
`branches: ["main", "1.x"]`, and it is easier to add before you need it than
during an incident.

`chore(deps)` also cuts a patch, which is specific to this repo. Renovate labels
every dependency update `chore(deps)`, and elsewhere that deliberately releases
nothing. Here the dependencies are the action versions these workflows run on, so
a bump that never reached a release would leave every caller on the old ones. A
plain `chore:` with no `deps` scope still releases nothing.

Do not pin `@main` even so. `@v1` still moves only when a release is promoted, so
a commit that releases nothing, a `docs:` or a `ci:` change, never reaches a
caller. `@main` picks up every commit. `@v1` is also a version you can name in a
rollback, and `@main` is not.

### Releasing and channels

A merge to `main` is no longer a rollout to everyone. A release moves through two
channels:

| Channel | Moved by | Who follows it |
|---|---|---|
| `next` | every release, right after `Self test` passes on the merge commit | a small set of canary repositories, which pin `@next` |
| `v1` | the `Promote` workflow, on purpose | every other caller, which pins `@v1` |

1. **Merge.** semantic-release cuts `vX.Y.Z` on `main`. `scripts/channel-tag.sh`
   then builds a child commit of that tag, which is not on `main`, where every
   `dodi-smart/.github/actions/*@v1` and `dodi-smart/.github/.github/workflows/*@v1`
   reference in `.github/workflows/*.yml` and `actions/**/action.yml` is rewritten
   to `@pinned/vX.Y.Z`, the tag of that same commit. That commit is tagged
   `pinned/vX.Y.Z` and `next` is force-moved onto it. Without the rewrite a caller
   on `@next` would run the new workflow but each action from whatever `v1` is at
   that moment. Pinning to `@vX.Y.Z` would not be enough either: that tag is the
   release commit, whose own references still say `@v1`, so an action called by
   a pinned action would run `v1`. Pointing every reference at the pinned commit's
   own tag makes `@next` one commit at every depth. Third-party references
   (`actions/checkout@v7`) and exact versions are never touched.
2. **Soak.** The canary repositories run the release on their own pull requests.
   Nobody else sees it.
3. **Promote.** Run the `Promote` workflow, which force-moves `v<major>` onto
   `pinned/vX.Y.Z`:

   ```bash
   gh workflow run promote.yml -R dodi-smart/.github                 # what next points at
   gh workflow run promote.yml -R dodi-smart/.github -f version=1.20.0
   ```

   The major is taken from the version, so promoting `2.0.0` moves `v2` and leaves
   `v1` alone. `next` stays one channel and always follows the newest release.
4. **Roll back.** Promote an older version: `-f version=1.19.2`. A version cut
   before channels existed has no pinned commit, so its own tag is used, and it
   behaves as it always did. To roll the canary back, move `next` by hand:
   `scripts/channel-tag.sh pin --version 1.19.2 --force`.

**Automatic promotion is off.** Set the repository variable `AUTO_PROMOTE` to
`true` and the hourly `Promote` schedule promotes `next` once it has been in
place for 24 hours (`AUTO_PROMOTE_MIN_AGE_HOURS` changes that). It never promotes
an older version over a newer one. After each release, `Publish release` also
dispatches `release-canary.yml` on the pinned commit, a full `pr-checks.yml` run
against that exact release (on a pull request, `pr-checks.yml` still calls the
previous release's actions) plus a run of `actions/zavet-check` that has to fail,
and the scheduled promotion waits for its
`release-canary` status to be `success`: a failed, unfinished or missing one holds
it, and the job summary says which. A manual promotion goes ahead and warns with
that status. The canary repositories' own runs are still not looked at, so turn
automatic promotion off or promote by hand when one is red.

**The first release after this was introduced moves only `next`.** `v1` stays on
the last release cut before channels, and every caller on `@v1` keeps working
exactly as it did. Until `Promote` is run, `v1` does not move at all, so nothing
merged since reaches a caller on `@v1`. The canary callers only start following
`next` when they change `@v1` to `@next`, which is a change in each of those
repositories and not in this one.

One thing pinning does not buy you here. `claude-code-action` refuses to run when
the workflow file differs from the default-branch copy, which is a correct
control, since a pull request could otherwise edit the reviewer to exfiltrate its
token. It means a change to an agent workflow cannot be exercised on the pull
request that makes it, only after merging.

## Shared semantic-release config

`semantic-release/` is an npm workspace in this repo that holds the org's
shared semantic-release configuration, `@dodi-smart/semantic-release-config`.
It carries the release rules, the changelog sections and the plugin suite,
pinned to versions that agree with each other, so a consuming repo does not
have to work that out on its own.

The package is never published to any registry. It reaches a consumer through
`actions/semantic-release-config`, which copies this checkout's root
manifests, lockfile and `semantic-release/` into a private prefix, installs
the plugin dependencies there, then links that prefix's `semantic-release`
directory into the consumer's `node_modules` by name. The checkout the
action was fetched with is left untouched, so nothing sharing it loses a
dependency. The shared `release.yml` runs that action automatically before
semantic-release, gated by its `shared-config` input (default `true`); a
caller whose `release-command` does not run semantic-release sets it `false`
to skip the install. A repo that hand-rolls its own release job adds one
step, after its own install and before semantic-release:

```yaml
- uses: dodi-smart/.github/actions/semantic-release-config@v1
```

`actions/semantic-release-config/test.sh` checks this the way `Self test`
runs it for the other actions: by resolving the linked package and its
plugins from a scratch consumer, not by reading the installer's output.

There are two ways to use the config once it is linked. Extend it whole, for
a single-package repo released from `main` with `develop` as a prerelease
channel. The default plugins are the commit analyzer, release notes,
changelog, npm, git and github; there is no back-merge plugin, because
`release.yml` merges the release branch back itself:

```json
// .releaserc.json
{ "extends": "@dodi-smart/semantic-release-config" }
```

Or compose, when the repo needs its own plugin list, for example a version
file to rewrite. No `extends` line: import the helpers you want and list
them.

```js
// release.config.mjs
import { branches, commitAnalyzer, releaseNotes, changelog, git, github } from "@dodi-smart/semantic-release-config";
export default {
  branches,
  plugins: [commitAnalyzer(), releaseNotes(), changelog, git({ assets: ["pubspec.yaml", "CHANGELOG.md"] }), github()],
};
```

`changelog`, `npm` and `git()` prepare on a stable release only, so a prerelease
commits nothing (`semantic-release/README.md` has the detail).
`git({ prerelease: true })` opts out; for
`changelog` and `npm`, compose the plain plugin with `plugin()`. The named
`backmerge` export is deprecated and no longer part of the default config; a
config that still lists it gets both it and the workflow's step.

A consumer installs `semantic-release` and nothing else. Every plugin the
config names is a dependency of the package itself, and the package arrives
by the link, not by an install, so nothing is added to the consumer's
`package.json` or its lockfile.

Updates arrive the way workflow updates do: someone merges a change here, the
release is promoted to `@v1`, and every consumer is on the new config the next time it
releases. There is no per-repo version to bump, and so no way for a consumer
to lag.

Watch for `effect`, not `hidden`. Changelog section entries used to hide a type
with a boolean `hidden` property; the preset that renders them now reads
`effect: "bump" | "hidden"` instead and does not warn on the old key, so a type
still carrying `hidden: true` renders anyway and leaks into the notes as an
untitled bullet. Compose your own `types` list with `effect`.

`commitAnalyzer({ releaseRules })` replaces a shared rule of the same type and
scope rather than adding beside it, because the analyzer treats a
`release: false` match as undecided and lets a later matching rule win; a
shared rule could otherwise never be turned off. `npm` is always in the
default config, since that config is for a Node package; a repo that is not
one, even with an incidental `package.json`, composes and leaves `npm` out.
`exec` is a plugin path with no options of its own; pass your own `*Cmd`
entries as `[exec, { successCmd: "..." }]`. `github()` takes
`{ releasedLabels }`; pass `github({ releasedLabels: false })` in a repo
without `release:prod` / `release:staging` labels.

Two plugins in `semantic-release/package.json` are pinned to exact versions,
because older ones cannot render this package's v10 changelog preset. An exact
pin makes each bump a pull request here, where the tests render real notes, and
every consumer picks it up on its next release, the same way any other change
here reaches them.

Every plugin this package exports is an absolute path, resolved from inside
this package, not a bare package name. That is what makes the composed form
work with no `extends`. semantic-release resolves a plugin named in a config
from its own directory first, so a bare name would get whatever copy
semantic-release itself depends on; the `extends` redirect only fixes that
for plugins the extended config lists, and `--extends <file>` on the command
line, the reusable release workflow's `modules` path, replaces the config's
own `extends` entirely. A path sidesteps all three. Both usage modes are
covered by real dry runs in the package's end-to-end test, run through the
installer.

## Review verdict

Every `pr-review.yml` run ends in a verdict that a workflow can read, besides
the comment a person reads. This is a contract: other workflows merge on it.

- **Commit status `review / verdict`** on the head commit the review read.
  `success` means approve. `failure` means changes, with the number of
  blocking findings in the description. No status means not reviewed, which
  every consumer treats as not approved. A push moves the head, so a new
  commit is unreviewed until reviewed again.
- **Artifact `review-verdict`** holding `review-verdict.json`:

  ```json
  {"verdict": "approve", "blocking": [], "sha": "<head sha>", "mode": "full"}
  ```

  `blocking` lists `{"path", "line", "summary"}` entries, the findings the
  reviewer would not merge with. `mode` is `full` for a whole pull request and
  `scoped` for a bot's trailered commits.

The `publish` job writes both from the agent's file and fails closed: a missing or
malformed file, an unknown verdict, or `approve` with a blocking finding all
become `changes`. The status is posted with the org App's token, because asking
for `statuses: write` in the workflow would break every caller that does not
grant it. The App needs the Commit statuses permission (read and write). Without
it the run warns and posts no status.

The agent never shares a job with the App key. The `review` job runs it with the
Claude token and that job's own GITHUB_TOKEN: this repo only, read access plus
`pull-requests: write` for the inline comments, gone when the job ends. So the
inline comments are github-actions[bot]'s. The agent's two files leave that job
as the `review-agent-output` artifact. `publish` runs no agent and no code from
the pull request, reads those files as untrusted text (size-capped, parsed with
jq, never placed in an expression), and is the only job that mints the App
token. A caller changes nothing: the secrets and permissions it passes today
still work, and this workflow no longer uses the `id-token: write` a caller
grants.

Who posted the status is part of the contract. `actions/merge-gate` counts
`review / verdict` only when its creator is the org App (`<app-slug>[bot]`, read
from `actions/app-token`, never written down), and of those the newest on the
head decides. The same context from anyone else, a person or another token with
statuses write, counts as no review, and the gate's reason names who posted it.
`actions/factory`'s `decide` (the fix loop) and `actions/request-review` read it
through the same reader, `actions/merge-gate/statuses.sh`: a verdict from anyone
else neither steers a fix round nor stops a review request. The App's login is
`actions/app-token`'s `login` output.

A bot's pull request is reviewed only when a bot applied `agent:review`, which
is what `actions/request-review` does with the org App token when the head has
no verdict yet. When the PR's commits carry a `scope-trailers` trailer
(`Deps-Verify-Round` by default), only those commits are reviewed, on sonnet
from their diff: the automation's own changes on top of another bot's work.
deps-verify requests one for every `deps:fixed` PR. No caller change is needed:
the caller's `labeled` trigger already covers it.

## Judge verdict

`judge.yml` gives a pull request a second judge from another model family than
the agents that wrote it: Grok, run as Grok Bot, acting as the GitHub App
`dodi-judge`. Grok Bot finds work on its own, through
its GitHub connector, and never runs on DODI's runners. This section is the
contract it writes to.

- **Request.** `agent:judge` on an open PR, from a person or the org App. The
  workflow sets the commit status `judge / verdict` to `pending` on the head,
  and again on every new head while the label stays. A PR with
  `agent:no-touch` is never requested.
- **Finding work.** Open PRs labelled `agent:judge` whose head has
  `judge / verdict` pending.
- **The verdict.** One PR review on the head commit, posted as
  `dodi-judge[bot]`, whose body holds exactly one fenced block:

  ````markdown
  ```dodi-judge-verdict
  {"verdict": "approve", "sha": "<head sha>", "scenarios": {"passed": 4, "total": 4}, "blocking": []}
  ```
  ````

  `verdict` is `approve` or `changes`. `sha` is the head the judge read.
  `scenarios` is optional, two whole numbers, for the hidden scenarios it ran.
  `blocking` lists `{"path", "line", "summary"}` findings it would not merge
  with. Prose and inline comments around the block are for people.
- **What is trusted.** Only a review whose author is exactly the judge login,
  of type `Bot`, whose commit and `sha` are both the current head. A review of
  an older commit is ignored and the request stays pending. Everything else
  fails closed to `failure`: no block or two blocks, a block that is not JSON,
  an unknown verdict, a malformed `blocking` or `scenarios`, `approve` with a
  blocking finding, or `approve` with fewer scenarios passed than run.
- **The status.** The org App posts `judge / verdict`: `success` for an
  approval, `failure` otherwise, with the counts in the description, and links
  the review. A request with no verdict after `timeout-minutes` (240 by default)
  ends in `error`. Every ending removes `agent:judge`.

The judge App has no statuses permission, so it can never post its own verdict.
The `factory` merge policy requires `judge / verdict` to be `success` for every
issue type but Chore, an unset type included, and
`pr-iterate` adds `agent:judge` once the review approves such a head. A repo
without the `judge.yml` caller gets no verdict, so its non-Chore agent PRs wait
for a person. Kill switch:
the variable `FACTORY_JUDGE` set to `false`. On a public repo an event whose
sender is not an org member, a collaborator with write access or an App changes
nothing (`actions/sender-check`), and no App token is minted for it.

## Dispatch

`dispatch.yml` starts implementation without a person applying
`agent:implement`. `factory.sh next` reads the facts and `pick` decides, with no
agent anywhere in the picker. The caller runs it on the events that can free a
slot or make an issue ready, with a schedule as the backstop. Adding a label
never makes an issue eligible, so only `unlabeled` is listed, and a bot's
review is skipped before a runner is booked:

```yaml
on:
  pull_request:        { types: [closed] }
  pull_request_review: { types: [submitted] }
  issues:              { types: [unlabeled, edited] }
  schedule:            [{ cron: '23 */3 * * *' }]
  workflow_dispatch:
jobs:
  dispatch:
    uses: dodi-smart/.github/.github/workflows/dispatch.yml@v1
    secrets: inherit
```

Each run dispatches at most one issue, and the first rule that holds wins:

1. **Kill switch.** The org or repo variable `FACTORY_DISPATCH` is anything but
   `true`, unset included: the job is skipped, and `next` checks it again
   before any read.
2. **WIP cap.** Open agent PRs plus issues carrying `agent:implement` reach
   `wip-cap` (default 2): hold. An agent PR is one the org App opened whose body
   says `Closes #n`, which implement always writes. The PRs alone at the cap
   hold before the issues are read.
3. **Review-wait ceiling.** The median hours the waiting agent PRs have waited
   reach `review-wait-ceiling` (default 24): hold. A PR waits while it is not a
   draft and no person has reviewed it, counted from when it was last marked
   ready, so the dispatcher never feeds a queue nobody drains.
4. **Monthly budget.** The repo's agent spend since the 1st (UTC) reaches the
   org or repo variable `FACTORY_BUDGET_USD`: hold. Unset holds before any read,
   so no repo dispatches without a budget. The spend is every `Agent run` notice
   on this month's runs of the repo's agent workflows; an unpriced run (`cost=?`)
   adds nothing, and the reason names how many there were. It is read last,
   since it opens every such run, 50 to a GraphQL query. A cost breaker never
   changes a field.
5. **Pick.** The open issue whose `Triage state` is `required-state` (default
   `Plan ready`, as in issue-implement) and whose `Agent mode` is `Autonomous`,
   highest Priority first (Urgent, High, Medium, Low, then unset), then the
   oldest, then the lowest number. Skipped: `agent:no-touch`, an issue carrying
   `agent:implement` or closed by an open agent PR, and an issue with an open
   "blocked by" issue in any repo of the org (GitHub's issue dependencies). When
   only blocked issues are left, the reason names them. issue-implement moves
   `Triage state` to `Ready for agent` before its agent runs, and to `Blocked`
   when a run opens no PR, so an issue is never started twice until a person
   sets it back to `Plan ready`.

**Dependencies across repos.** When a plan needs work in another repo first,
triage names it in a ```` ```blocked-by ```` block: the issue there, or a title
and one-line plan when none is known. A script step in the publishing job, as the org
App, links each one as "blocked by". A titled one is found by its exact title;
one that does not exist is listed in a comment for a person to file, since no
agent step creates an issue. Each new link leaves the blocker one comment
pointing at the plan, so the shared work is planned once, where its code lands. The
issue read runs on an org-wide `issues:read` App token, so a blocker in a repo
this one's token cannot see still counts. Triage's write token covers only the
repos the plan names, five at most, and none is minted when it names no usable
one. A name that is no repo of the org, or that the App is not installed on, is
reported as a warning on the run and stops no other link. A caller can pass
`blocker-repos` (repo names) to `issue-triage.yml` to refuse a blocker in any
other repo. Link issues by hand the same way;
the dispatcher reads the link, not the block.

The org App applies the label, because a `GITHUB_TOKEN` label starts no
workflow. A held run mints only a read-only token, for the App's login; the
write token is minted only to label. With no App configured nothing is
dispatched. On a public repo a run that a non-member without write access
started holds before any token is minted (`actions/sender-check`); the schedule
picks up whatever it would have dispatched. A read that fails holds. Runs never overlap in one repo, so two
cannot both see room under the cap. The job summary gives the decision, the
WIP, the median wait and the month's spend.

issue-implement accepts the request from the org App alone (`allowed-bots`), and
clears `agent:implement` whenever its gate stops a request, a bot's issue
included, so a stopped request never holds a WIP slot.

## API budget

A workflow that runs out of GitHub API calls fails in ways that do not name the cause, and
there is no page that shows who spent them. `actions/api-budget` makes it visible: one step once
the tokens exist, one as the last step.

```yaml
- if: vars.CI_OTLP_ENDPOINT != ''
  uses: dodi-smart/.github/actions/api-budget@v1
  with:
    phase: start
    app-token: ${{ steps.app.outputs.token }}   # optional
    otlp-endpoint: ${{ vars.CI_OTLP_ENDPOINT }}
    otlp-key: ${{ secrets.CI_OTLP_KEY }}
# ... the job ...
- if: always() && vars.CI_OTLP_ENDPOINT != ''
  uses: dodi-smart/.github/actions/api-budget@v1
  with:
    phase: end
    app-token: ${{ steps.app.outputs.token }}
    otlp-endpoint: ${{ vars.CI_OTLP_ENDPOINT }}
    otlp-key: ${{ secrets.CI_OTLP_KEY }}
```

The two identities have separate budgets: `GITHUB_TOKEN` has 1,000 requests an hour for each
repository, and an App installation has at least 5,000 for everything it does in the org.

**Turning it on.** Set the variable `CI_OTLP_ENDPOINT` (the receiver's https base URL, without
`/v1/logs`) and the secret `CI_OTLP_KEY`. Without either the action does nothing, so a pull
request from a fork is fine. A caller that lists its secrets has to add
`CI_OTLP_KEY: ${{ secrets.CI_OTLP_KEY }}`, and only once the version it pins declares it: an
undeclared secret stops the run at startup. The receiver learns the repository's name, so give
the secret only to repositories whose name may leave the org. Never use the action in a job
that runs an agent or a pull request's code.

`dispatch.yml`, the `gate` job of `pr-iterate.yml` and `deps-automerge.yml` use it, picked by
reading the calls they make. In `deps-automerge.yml` the App token is minted inside
`merge-gate`, so its rate-limit errors are logged and its budget is not.

| Line | Sent | Fields |
|---|---|---|
| `github.api_budget` | at the end, one per identity, resource (`core`, `graphql`, `search`) and counter | `identity` (`github-token`, `app`), `resource`, `counter` (`repo`, `org`), `limit`, `used`, `remaining`, `remaining_pct`, `reset`, `delta`, `used_since_start` |
| `github.api_rate_limited` | at the end, one per error, about 50 at most | `limit_kind` (`primary`, `secondary`, `unknown`), `status`, `retry_after_s`, `endpoint`, `identity` (also `person`, `unknown`), `resource` |

Both also carry `repository`, `workflow`, `job`, `run_id` and `run_attempt`.

- **`used_since_start` is an estimate, not what the job spent.** Jobs share a token, so calls
  other jobs made in the meantime are in it too. `delta` says how to read it: `estimate`;
  `window-reset` when the hour turned over in between, so the number is unknown and left out; or
  `no-start` when there was no first reading.
- **A token can have two hourly counters.** `GET /rate_limit` reports one. Calls to a repository
  can be charged to another, with its own reset, that only their own response headers show.
  `counter: repo` is that one, so it is what a workflow spends. A second line with `counter: org`
  is what the endpoint reports, sent only when it is a different counter and in use. This was
  measured with a person's token; for a CI token the lines themselves will show it.
- **The secondary limit is only visible as an error.** GitHub has no endpoint for it. After the
  start, `gh` in the job is `bin/gh`, which runs the real one unchanged and notes a rate-limit
  error, whichever script or step made the call. `gh` does not show the `retry-after` header, so
  `retry_after_s` is mostly absent.
- **The endpoint is a pattern.** Every segment that is not one of GitHub's own words becomes
  `{}`. The token, the URL, the response body and the error text are never sent.
- Each step costs an identity one REST call and one GraphQL point, and the end step's own are in
  `used_since_start`. The action reads once per step and never polls.
- Each request is limited to 3 seconds: at most 3 for the start and 6 for the end.

## Renovate

```json5
{ extends: ["github>dodi-smart/.github"] }
```

`default.json` carries only what is true of every repo. Ecosystem rules stay in
the repo that has that ecosystem, because a rule matching nothing is worse than
no rule: it reads as coverage.

The filename matters. For a bare `github>owner/repo`, Renovate fetches
`default.json` and no other name, then falls back to `renovate.json` -- which
extends this preset, so resolution goes circular and every repo silently drops
to stock defaults. Renovate parses a `.json` preset as JSONC, so it keeps its
comments.

Updates arrive weekly, before 6am on Monday. Branches outside that window are
left alone (`updateNotScheduled: false`) and rebased only on a conflict
(`rebaseWhen: conflicted`), so a repo's CI is not rerun all week by Renovate.
At most eight PRs are open at once; security PRs ignore the schedule and the
limit. Non-major Action bumps wait three days after release
before a PR opens, then automerge.

### Security hotfix preset

```json5
{
  extends: ["github>dodi-smart/.github", "github>dodi-smart/.github:security-hotfix"],
  baseBranchPatterns: ["develop", "main"],
}
```

For a repo on the security hotfix lane (see [The release branch only gets
releases](#the-release-branch-only-gets-releases)). `security-hotfix.json` makes
a vulnerability update a `fix`, so it cuts a patch release, and switches off
every other update whose base is `main`, so `main` gets security PRs only.

The repo has to set `baseBranchPatterns` itself: a repo's own setting wins over
a preset, and the default preset pins `["develop"]`, so the preset cannot add
`main`. Renovate takes vulnerabilities from Dependabot alerts, so those must be
on. The `deps` policy never merges a security PR on `main`, since it only
merges into the default branch; the `hotfix` step does, once the lane verdict,
the checks and an approving review agree (see [The release branch only gets
releases](#the-release-branch-only-gets-releases)). The filename is exact for the
same reason as `default.json`: `github>owner/repo:security-hotfix` fetches
`security-hotfix.json`.

### Dependency verification

`deps-verify.yml` gets the build verdict from the repo's own `pr-checks` run on
the PR's head commit, and builds nothing itself when that run exists. It then
hands the verdict and the failed jobs' logs to an agent. The agent reads the
release notes, looks for breaking or deprecated APIs this repo actually calls,
and fixes them when it can. The job posts one comment, rewritten on every run,
and sets exactly one label:

| Label | Means |
|---|---|
| `deps:verified` | CI green, nothing breaking reaches this repo |
| `deps:fixed` | Green after a fix commit on the branch. Read the fix before merging |
| `deps:needs-manual` | Still red, or a fix needs something the job may not do |

Why it reads CI instead of building:

- **A second build ran out of memory.** Building here as well ran a second full
  build of the same commit next to `pr-checks`, on the same runner hosts. The
  pair ran out of memory, and both reported a fine update as red.
- **One failure on infrastructure gets a retry.** A `pr-checks` run that failed
  on the runner (exit 137, a killed Gradle daemon, a lost runner, a full disk) or
  on a download (a curl, git, npm, Gradle or pub network error) is re-run once,
  failed jobs only. A second failure like that is reported as `red:infra`. The
  patterns match tool and runner messages, never a bare errno or HTTP status that
  a failing test may print; Self test runs them against sample logs both ways.
- **Only a repo with no `pr-checks` builds here.** When none of the repo's
  workflows calls `ci-workflow`, or it is set to `""`, the job builds the PR
  itself, isolated. That is read from the workflow files, not guessed from a
  timer.

The rules on fixes:

- A fix is code, plus the companion versions the update needs: the Gradle
  wrapper a new AGP requires, a peer dependency, the Kotlin that pairs with a
  Compose compiler. Only in the stack's version files (`setup-stack`'s
  `version-files`), each recorded and carried as a `Deps-Verify-Bump:`
  trailer. A version this update set is never changed.
- Lockfiles are never edited by hand. The stack's `lock` command regenerates
  the one next to a changed declaration, in a job of its own that holds no
  secret, and only the lockfiles it wrote go into the round.
- For a major, the agent reads the migration guide between the two versions,
  runs a codemod when the guide names one, and runs typecheck and test after
  changing code. Majors are never merged by automation.
- At most two fix rounds per PR. After that the job reports and stops.
- The `publish` job pushes, never the agent, through `actions/push-round`. It
  checks every commit's author and files first, and pushes with the org App's
  token, so the checks run on the new commit.
- The agent never shares a job with the App key. `verify` runs it with the
  Claude token and a read-only GITHUB_TOKEN, and hands its commits and three
  small files on through `actions/agent-handoff`. `publish` treats them as
  untrusted, runs no agent and nothing from the pull request, and is the only
  job that uses the key. A caller changes nothing, and this workflow no longer
  uses the `id-token: write` a caller grants.
- A fix may not delete, skip or loosen a test, delete a snapshot, or edit a
  workflow or lint, test or CI config to get green. push-round's guard refuses
  that round, as it refuses it in every agent lane, and the PR ends
  `needs-manual`.
- A round whose only problem is a gate file is not thrown away. The update's
  notes often ask for a config migration (a renamed lint rule, a deprecated
  option) beside the code fix. push-round (`hold-gate-files`) pushes the code
  and holds the gate files back: the comment shows their diff as a suggested
  patch for a person, and keeps showing it while it still applies to the branch.
  The label follows the build without it, so the PR is `needs-manual` only when
  what was pushed is still red. A round that also weakens a test is refused
  whole, as before.
- The commits carry the author the preset lists under `gitIgnoredAuthors`, so
  Renovate still owns the branch. If Renovate rebases and drops the fix, the next
  run makes it again.
- A fix is pushed only where Renovate ignores that author: the repo's Renovate
  config extends this preset, or lists the author in its own
  `gitIgnoredAuthors`. Anywhere else the agent commits nothing and the PR ends
  `needs-manual`, with the comment naming the file to change. A repo with no
  Renovate config is not held back.
- The push starts PR Checks on the fix, whose completion re-verifies the PR.
  That run's actor is the App that pushed, and the agent accepts it only when
  the head commit is a fix round of this job, or `pr-iterate`'s merge of the
  base into it.
- A fixed PR that goes stale is brought up to date by `pr-iterate`'s sweep (see
  below), never left `dirty`. Renovate cannot do it: with the shared preset it
  rebases outside its schedule only when asked, and a rebuild drops the fix.

A red build is `needs-manual` even when the agent finds the cause was already on
the base branch. The comment says so in one line.

Every run that proceeds ends with a verdict that says why: when the agent leaves no report, `actions/run-agent` writes `needs-manual` with the cause, and when `verify` itself dies (a lost runner, its timeout), `publish` does. A PR merged or closed while the job queued gets nothing published.

Which runner it takes:

- **Nothing waits for `pr-checks`.** The caller triggers on `pull_request` and
  on `workflow_run` for its PR Checks workflow. The short `gate` (light pool in a
  private repo, hosted in a public one) reads the
  `pr-checks` run on the head commit once. While it has not finished, the run
  stops there, and the run's completion starts verification again with the
  verdict ready. A runner failure is re-run the same way, once. No job holds a
  runner while CI runs; AGENTS.md has why.
- **A green build reads on a light runner.** The `verify` job runs on the light
  pool when the verdict is green, so a green PR never holds a heavy slot. It
  takes the heavy pool only to build or fix: a red or infra verdict, or a repo
  with no `pr-checks` that builds here. With an `apple` or `hosted`
  `runner-weight`, or explicit `runner-labels`, there is no lighter pool, so
  `verify` uses that selector either way.
- **A rebase of an unchanged update runs nothing.** The gate hashes the changed lines
  of every file except lockfiles and records the hash in the comment. When the
  build is green, the PR already carries `deps:verified` (or `deps:fixed` with its
  fix commits still on the branch) and the hash is the same, `verify` does not
  start, and the label and comment stay. The comment also names the commit it
  judged: `deps:verified` merges a head only when that comment says verified and
  that commit or that hash matches, so the label never carries over to a new
  diff. A changed diff, a missing record, or any
  red build goes to the agent, as does a repo that builds here, since there is no
  verdict to trust yet.
- **Lock file maintenance is judged by the build.** A green build with only
  lockfiles changed gets `deps:verified` and a one-line comment, with no agent
  and no `verify` job.
  A red one goes to the agent as before.

The caller listens for both events. `workflows:` names the caller's own PR
Checks workflow by its `name:`. Without the `workflow_run` trigger nothing starts
verification once `pr-checks` finishes:

```yaml
name: Dependency Verification
on:
  pull_request:
    # `labeled` is the safe manual re-run: apply `agent:review` to a Renovate PR.
    types: [opened, synchronize, reopened, labeled]
  # `branches:` keeps a human PR's checks from creating a run at all.
  workflow_run:
    workflows: [PR Checks]
    types: [completed]
    branches: ['renovate/**', 'dependabot/**']
jobs:
  verify:
    # Cheap pre-filter, so a human PR never starts a hosted job. The shared
    # workflow gates again on the resolved pull request.
    if: >-
      (github.event_name == 'pull_request'
        && contains(fromJson('["renovate[bot]","app/renovate","dependabot[bot]"]'), github.event.pull_request.user.login)
        && (github.event.action != 'labeled' || github.event.label.name == 'agent:review'))
      || (github.event_name == 'workflow_run'
        && github.event.workflow_run.event == 'pull_request'
        && !contains(fromJson('["cancelled","skipped"]'), github.event.workflow_run.conclusion))
    uses: dodi-smart/.github/.github/workflows/deps-verify.yml@v1
    secrets: inherit
    permissions:
      contents: read
      pull-requests: write
      actions: write
    with:
      stack: bun
```

`env` and `build-env` mean what they mean in `pr-checks`: same format, same
parser, and `build-env` reaches the build command only. They matter when the
agent reproduces a failure to fix it, and when the job builds on its own. Copy
the caller's `pr-checks` block across:

```yaml
    with:
      stack: bun
      env: |
        NEXT_PUBLIC_SUPABASE_URL=http://localhost:54321
      build-env: |
        NODE_OPTIONS=--max-old-space-size=4096
```

Commands run one per subshell, so `install: cd app && bun install` does not
leave the next step inside `app/`.

### Dependency automerge

`deps-automerge.yml` merges a dependency PR when the evidence is complete. It
runs no agent. Each run decides once through `actions/merge-gate`, the one
place any unattended merge in the org is decided; its rules and their order are
in `actions/merge-gate/gate.sh`. In short: a dependency bot's minor, patch or
lock file update (`deps-intent`'s `kind`), `deps:verified` or `deps:fixed` with
an approving `review / verdict`, the required check green on the head, only
allowed commit authors, no `agent:no-touch`, and `DEPS_AUTOMERGE` not `false`.
Majors never merge, and neither does an update whose base is not the repo's
default branch: a security update opened against the production branch is
merged by a person, so only the default branch takes unattended dependency
merges. The merge uses the org App's token, `--rebase`, pinned to
the head it read. Minor and patch updates also wait three days after release,
from the preset's `minimumReleaseAge`: the gate holds a PR while Renovate's
`renovate/stability-days` status is pending, because no branch rule requires
that status and GitHub would merge past it. Any poster's pending
`renovate/stability-days` holds the PR, and only that poster's own newer status
lifts it, so a status from someone else can hold a merge but never release one.
A PR that conflicts with its base does not merge either; the gate ticks
Renovate's rebase box with the App token, and the rebased head goes through
deps-verify again.

The second job, `backmerge`, merges the PR a hotfix release opens to bring the
release branch back into the default branch (`chore/backmerge-<tag>`) under
policy `backmerge`. Its rules are in `gate.sh`; it is a merge commit, never a
squash or a rebase. `agent:no-touch` still stops it first, and
`BACKMERGE_AUTOMERGE` set to `false` stops it without touching dependency
merges (`DEPS_AUTOMERGE` is the other switch). A back-merge that fails any rule
waits for a person. One labelled `backmerge:regenerated` (its lock file was
rebuilt rather than merged) also needs an approving `review / verdict`, which
merge-gate requests.

Two more jobs follow the same pattern. `hotfix` merges a security patch on the
hotfix lane into the release branch, and `sync` merges the org App's
`chore/standards-sync` PR when the render was pure. Each job has its own policy
and its own kill switch, so stopping one stops nothing else. Every kill switch
is an org variable, and anything but `false` is on.

| Job | Policy | PR | Merges when | Method | Kill switch |
|---|---|---|---|---|---|
| `merge` | `deps` | a dependency bot's, into the default branch | minor, patch or lock file; `deps:verified`, or `deps:fixed` and approved; release age met; no conflict; check green; allowed authors | rebase | `DEPS_AUTOMERGE` |
| `backmerge` | `backmerge` | `chore/backmerge-*`, into the default branch | no conflict; the head is a two-parent merge of the base and the release branch; check green; approved too with `backmerge:regenerated` | merge commit | `BACKMERGE_AUTOMERGE` |
| `hotfix` | `hotfix` | `fix/security-*` or Renovate's `[SECURITY]` update, into the release branch (`release-branch`, default `main`) | `target-guard`'s verdict is `lane`; no conflict; check green; approved. Any author | squash | `HOTFIX_AUTOMERGE` |
| `sync` | `standards-sync` | `chore/standards-sync` by the org App, into the default branch | `standards / verify` and `standards / render` are `success` (no new verify failure, a pure render); no conflict; check green; every commit by the App; approved, or `standards / exact` is `success` and nothing on the head is red | squash | `SYNC_AUTOMERGE` |

`factory` is the fifth policy; `pr-iterate.yml` lands through it, under
`FACTORY_AUTOMERGE`. When a policy needs `review / verdict` and the head has
none and no `agent:review` request is in flight, merge-gate applies `agent:review`
through `actions/request-review`. A lane PR is always reviewed.
An agent-touched sync (`standards / render` not `success`) is reviewed and then
waits for a person. A request is a label, never a merge.

A sync with `standards / exact` is a byte-for-byte copy of the templates, which
were reviewed when they merged, so it needs no review of its own. The review
agent could not give one when the sync changes `pr-review.yml`: it refuses to run
from a workflow file that differs from the default branch. In return every check
and status on the head must agree, not only the required check. A red one, a
review that asks for changes included, leaves the merge to a person.

The gate reads every status on the head from the commit's statuses list, which
names each one's creator. `review / verdict`, `standards / verify`,
`standards / render`, `standards / exact` and `judge / verdict` count only when the org App posted
them, and the newest of the App's decides; one from anyone else is treated as
missing, and the reason says so. `judge / verdict` is read by the `factory`
policy, for an issue that is not a Chore, and by `change-request` below.

The caller listens for every event that can complete the evidence:

```yaml
name: Dependency Automerge
on:
  # deps-verify set deps:verified or deps:fixed (with the App, so it fires), or
  # a back-merge got backmerge:regenerated.
  pull_request:
    types: [labeled]
  # pr-review posted review / verdict, Renovate's renovate/stability-days turned
  # green, the standards sync posted standards / verify or standards / render, or
  # evidence / gate turned green on it.
  status:
  # The required check finished after the verdict was set.
  workflow_run:
    workflows: [PR Checks]
    types: [completed]
    # Each job's own branches: dependency bots, the back-merge, the hotfix lane
    # and the standards sync.
    branches: ['renovate/**', 'dependabot/**', 'chore/backmerge-**', 'fix/security-**', 'chore/standards-sync']
jobs:
  merge:
    uses: dodi-smart/.github/.github/workflows/deps-automerge.yml@v1
    secrets: inherit
    permissions:
      contents: read
      pull-requests: read
      checks: read
      statuses: read
```

`required-check` takes another check run name when the repo's PR Checks caller
job is not called `checks`, and `release-branch` the release branch when it is
not `main` (the same value as `pr-checks.yml`'s `release-branch`): the hotfix
lane's base, and the branch a back-merge carries. The file
keeps its name although it now merges more than dependencies: every caller names
it at `@v1`, and a rename would move each of them for no change in behaviour.

### Change-request merge

`change-merge.yml` merges the org App's change-request PR. A change request is
a product change a person proposed and the owner confirmed; the
calling repository's change-requests workflow opens it on a
`change-request/<id>` branch, posts `change / recomputed` once its own tools,
run from the default branch, re-applied the operation to the base and got the
PR's tree, and labels it `agent:judge`. That workflow never merges. This one
decides through `actions/merge-gate`, policy `change-request`, and merges when
all of these hold:

| Rule | Refused when |
|---|---|
| not frozen | the repository variable `CHANGE_REQUESTS_FROZEN` is `true` (any case, but no surrounding spaces: the expression cannot trim them) |
| the head | is not `change-request/<something>` |
| the base | is not the default branch, or either is unreadable |
| the author | the PR or any commit is not the org App's, or the App's login is unreadable |
| no conflict | `mergeable_state` is `dirty` (the opening workflow returns the request) |
| the required check | is not `success` on the head |
| `change / recomputed` | is not `success` from the org App |
| `judge / verdict` | is not `success` from the org App, unless `change / judge-skipped` is `success` from the org App; a judge that asks for changes holds it either way |

A status from anyone else counts as missing, and the reason names who posted
it. No `review / verdict` is asked for. The merge is a squash under the PR's
title with the commits' trailers (`Refs:`, `Change-Request:`), pinned to the
head it read. `CHANGE_REQUESTS_FROZEN` is the same variable the change-requests
workflow reads, so one switch stops the next change and its merge; it stops
nothing else.

The caller passes only the two org App secrets, never `inherit`:

```yaml
name: Change Merge
on:
  # change / recomputed, change / judge-skipped or judge / verdict turned green.
  status:
  # The required check finished after the statuses were posted.
  workflow_run:
    workflows: [PR Checks]
    types: [completed]
    branches: ['change-request/**']
jobs:
  merge:
    uses: dodi-smart/.github/.github/workflows/change-merge.yml@v1
    secrets:
      GH_APP_CLIENT_ID: ${{ secrets.GH_APP_CLIENT_ID }}
      GH_APP_PRIVATE_KEY: ${{ secrets.GH_APP_PRIVATE_KEY }}
    permissions:
      contents: read
      pull-requests: read
      checks: read
      statuses: read
```

`required-check` takes another check run name when the repo's PR Checks caller
job is not called `checks`.

## Issue templates

| Template | For |
|---|---|
| Bug | Something behaves incorrectly |
| Feature | A capability that does not exist yet |
| Customer request (unrefined) | Raw customer ask. Paste it verbatim and let triage work out the questions. |
| Chore | Maintenance with no user-visible change |

Blank issues stay enabled. The `gh` CLI and agents create bare issues, and
forcing them through a form would break every scripted path.

## Pull request template

`.github/pull_request_template.md` is the org default for every repo without a
template of its own. It fits on one screen: why (three lines), what changed and
the issue it closes, the level, the order to review it in, how it was checked
with a link to the smoke evidence, and screenshots or "No UI change". A reviewer
cannot judge a screen from a diff. A repo with its own template keeps it, and
should carry the same `Level` and `Screenshots` headings, because the checklist
reads both.

## PR checklist

`pr-checklist.yml` keeps a pull request's checklist in a comment. The items
depend on the review level, which `actions/pr-level` computes:

| Level | When | Items before merge |
|---|---|---|
| L0 | Docs only; a dependency bot's PR or an automation PR on a back-merge or sync branch; the issue is a Chore | checks green, conventional title |
| L1 | Risk Low and Effort Low, fewer than 150 changed lines, no sensitive path | adds: issue linked, one conventional commit |
| L2 | everything else, unset fields included | adds: smoke evidence fresh, reviewer opened the smoke report, screenshots or "No UI change" |
| L3 | Risk High or Critical, Effort High, a sensitive path, a `sec:` label, a migration, or over 800 changed lines | adds: rollback path, migration rehearsed (with a migration), security findings closed |

Writing a higher level under `## Level` in the description raises it. A lower
one is ignored: fix the issue's Risk field instead. A change to
`.github/workflows` adds an item for the reviewer at any level, and a changed
env file adds one for the author. A standards sync that is an exact copy of the
templates (the org App's `standards / exact` on its head) does not get the
workflow item: a reviewer read those lines in the template. A sync an agent
edited, or one with a commit pushed on top, still does.

The comment has one section per role, each ending in a submit box. A tick on
an item counts for nothing until its section is submitted. Whoever ticks the
submit box vouches for the whole section as it stood at that tick:

| Section | Who submits it |
|---|---|
| Author | the pull request's author |
| Reviewer | a member of the team the `review_team` repository property names, not the author; with no team set, any person but the author. While the App has no Members: read, anyone with write access but the author, and the comment says so |
| Anyone | any person (the post-merge follow-ups) |

A submit by anyone else is unticked, with a note saying why. A submitted section
turns into text, each item ✓ or ✗, with who submitted it and when, and a Reopen
box that gives the boxes back as they were. A section that gains an item, for
example after a push raised the level, reopens itself, and so does one
submitted at another tree of the head commit: a push changed what it vouched
for. A squash keeps the tree, so it reopens nothing. A submit counts only at
the tree the list was last written at: a push that lands before the submit's
run undoes it, with a note to look at the change and tick it again. The script's own items
(the required check, the title, `Closes #n`, the commit count, the Screenshots
section) sit in a section of their own and follow the facts on every run,
whoever ticks or unticks them. The required check is shown there but not held
on: no event fires when the checks finish, so the rulesets and the gate read
the check itself. After the merge, a `post-merge` comment lists the follow-ups
and mentions whoever merged; any later event makes it if the `closed` run was
dropped.

Who did what comes from the comment's edit history, where GitHub keeps every
version with its editor, never from the event that started a run: anyone with
write access can edit the comment, so only the App's own versions count as
state, and each later version says who ticked what. Every run grades the whole
history, so when GitHub drops a queued run, the next one grades what it would
have. When the history cannot be read, the run writes nothing and counts no
submission. When it no longer reaches the App's last version (more than 100
edits since, or that version was deleted), the run starts every section open
again, with a note. When it cannot name who ticked a submit box, the box is
unticked with a request to tick it again. A run that finds the comment edited
while it graded leaves the write to the run for that edit. Only the App's own
comment counts: another bot, such as a pull request's own workflow, can post
one with the same marker. A comment edit starts a run only while a Submit or
Reopen box is ticked, so a tick on an item costs no runner. The reviewer check
needs the App's organization Members: read permission; without it the token is
minted anyway and the comment says who submits instead.

```yaml
# .github/workflows/pr-checklist.yml
name: PR checklist
on:
  pull_request_target: { types: [opened, reopened, ready_for_review, synchronize, edited, closed] }
  issue_comment: { types: [edited] }
jobs:
  checklist:
    uses: dodi-smart/.github/.github/workflows/pr-checklist.yml@v1
    secrets: inherit   # GH_APP_CLIENT_ID and GH_APP_PRIVATE_KEY: only the org App writes the comment
```

A repository changes the list in `.github/pr-checklist.yml`, read from the base
branch so a pull request cannot loosen its own:

```yaml
add:                      # an existing id is replaced
  - id: store-listing
    text: Store listing updated
    phase: post           # pre (before merge) or post
    levels: [L2, L3]
    who: author           # author, reviewer or anyone
remove: [screenshots]
levels:
  monitors-quiet: [L3]
```

`checklists/default.yml` documents every field. The ids `submit-*` and
`reopen-*` belong to the sections' own boxes. The workflow outputs `level`,
`result` and `complete` for a gate that combines it with the other evidence. It
posts no status of its own:

```json
{"phase": "pre", "level": "L2", "items": 7, "ticked": 6, "open": ["smoke-opened"],
 "complete": false, "history": true,
 "roles": {"author":   {"items": ["smoke-fresh"], "submitted": true, "submitted_by": "alice", "submitted_at": "2026-12-19T10:02:00Z"},
           "reviewer": {"items": ["smoke-opened"], "submitted": false, "submitted_by": "", "submitted_at": ""}}}
```

To grade the checklist inside another job, as a step, call `actions/task-list`
with `command: checklist`. It reads the comment's history and the facts and
renders the comment again; it writes nothing, so the caller writes `body-path`
with `sticky-comment` when `changed` is `"true"`:

```yaml
- id: app
  uses: dodi-smart/.github/actions/app-token@v1
  with: { client-id: ..., private-key: ..., permissions: 'contents:read issues:write pull-requests:write members:read' }
- id: existing
  uses: dodi-smart/.github/actions/sticky-comment@v1
  with: { key: pr-checklist, read: 'true', author: '${{ steps.app.outputs.app-slug }}', number: '${{ github.event.pull_request.number || github.event.issue.number }}' }
- id: checklist
  uses: dodi-smart/.github/actions/task-list@v1
  with:
    command: checklist
    level: ${{ steps.level.outputs.level }}         # actions/pr-level, which also gives
    reasons: ${{ steps.level.outputs.reasons }}     # issue-type, issue, files-path and pr-path
    phase: pre                                      # post for the post-merge list
    author: ${{ github.event.pull_request.user.login || github.event.issue.user.login }}
    comment-id: ${{ steps.existing.outputs.id }}    # empty: no comment yet, a new one is rendered
    comment-node-id: ${{ steps.existing.outputs.node-id }}
    app-slug: ${{ steps.app.outputs.app-slug }}     # only the App's comment counts
    members: ${{ steps.app.outputs.members }}
    properties: ${{ toJson(github.event.repository.custom_properties) }}
    pr-path: ${{ steps.level.outputs.pr-path }}
    token: ${{ steps.app.outputs.token }}
```

Outputs: `items`, `body-path`, `changed` and `result`. The other inputs
(`labels`, `issue-type`, `issue`, `files-path`, `mention`, `override`,
`required-check`) are listed in `actions/task-list/action.yml`.

## PR evidence

`pr-evidence.yml` posts the one status that gates a merge, `evidence / gate`,
on every pull request event, as the org App. Its description lists each part:

| Level | Holds the merge until |
|---|---|
| any | the required check is green on the head. While it runs the gate is pending, not failed |
| L0, L1 | the pre-merge checklist's result is complete. At L1 smoke is shown, not required |
| L2, L3 | also: a smoke summary by the pull request's author, for the head commit's tree, with a verdict other than `fail` |
| L3, with `quiz-required: true` | also: the quiz passed or a reviewer confirmed a walkthrough; at L2 the quiz stays advisory |

The smoke summary is the author's own comment with the `smoke-summary` marker
and a JSON block naming the `tree` it was run on. A rebase keeps the tree, so it
stays fresh; a new commit with new content does not.

Everything a reviewer reads is linked from the `pr-evidence` comment: the gate,
smoke, the review guide, the checklist, the quiz and, after the merge, the merge
record. An artifact opens as source until you choose **Preview** in the
**Artifacts** tab, so the comment says so and carries the guide's Markdown too.
Artifacts are views: none of them gates anything.

The review guide is written by a model, never on a push. A push only marks it
outdated in the index. `agent:evidence` always asks for a new one; the next
ready for review, review request or smoke summary from pr-ready brings one when
the change since the guide is more than about 30 lines outside tests and docs,
or the level rose. A guide the model could not write is marked so in the index,
and the next of those events, or `agent:evidence`, asks again. Once merged the App publishes `merge-record`: the level, the
checklist with who submitted each section and when, the quiz, the review
verdicts, smoke and the SHAs.

GitHub keeps one pending run per pull request and drops the one before it, so
nothing here hangs on a single event: a guide is asked for while the index
records none, the review team while it is not recorded as asked and no one but
the author has reviewed, and the merge record while a merged pull request has
none.

The evidence job grades the pre-merge checklist from the comment's edit history,
not the boxes in it, and posts the gate in the same job, so pr-checklist answers
only pull request events and the post-merge list (the caller's `if:` below).
The required check is read on the head, and `workflow_run` on PR Checks
refreshes the gate when it finishes: no event fires on the checklist comment
then, so its `checks-green` box lags.

`pr-quiz.yml` asks the review team 3 questions at L2, 5 at L3 and 7 at L3 with
Risk Critical, on decisions, wiring, data flow and failure behaviour. A reviewer
ticks one of four options per question, then **Submit answers**. Ticking options
grades nothing. The comment's edit history says who ticked Submit and what the
answers were in that edit; a submit by the author, a bot or anyone outside the
team is unticked with a note. While the App has not been granted Organization
Members, anyone with write access but the author stands in for the team, as on
the checklist. Each submit is one attempt: the comment freezes
the answers as text and says pass or fail, never which answer was wrong, with a
**Try again** box while an attempt remains. Two attempts, then new questions
once, then a "walkthrough done" box for a reviewer. A push big enough to
outdate the guide outdates the quiz too, and new questions come on the same
events as a new guide. A draft runs no quiz job, unless `agent:quiz` asks;
pushes made while it was a draft are weighed when it is marked ready.

After each write of the comment the App posts a `quiz / record` commit status
naming it. Only that body counts for the gate: an older one pasted back from
the comment's edit history reads as invalid. When the edit history no longer
reaches the App's last version, a walkthrough replaces the quiz.

```yaml
# .github/workflows/pr-evidence.yml, replacing a separate pr-checklist caller
name: PR evidence
on:
  pull_request_target: { types: [opened, reopened, ready_for_review, review_requested, synchronize, edited, labeled, closed] }
  issue_comment: { types: [created, edited] }
  workflow_run: { workflows: ['PR Checks'], types: [completed] }
jobs:
  # Builds the lists; a tick on the pre-merge one is graded by evidence.
  # Not on workflow_run: pr-checklist has nothing to do there. Folded: the
  # marker's `: ` ends a plain YAML value.
  checklist:
    if: >-
      github.event_name == 'pull_request_target'
      || (github.event_name == 'issue_comment'
        && contains(github.event.comment.body, '<!-- dodi-sticky: post-merge -->'))
    uses: dodi-smart/.github/.github/workflows/pr-checklist.yml@v1
    secrets: inherit
  quiz:
    uses: dodi-smart/.github/.github/workflows/pr-quiz.yml@v1
    secrets: inherit
  evidence:
    uses: dodi-smart/.github/.github/workflows/pr-evidence.yml@v1
    with:
      # quiz-required: true          # the quiz holds the merge at L3
      # guide: false                 # no model, everything else stays
      # required-check: checks / PR Checks
      # runner-weight: agent         # the guide's runner; light by default
    secrets: inherit
```

What it needs:

| | |
|---|---|
| Secrets | `GH_APP_CLIENT_ID` and `GH_APP_PRIVATE_KEY` (nothing is written without the App), `CLAUDE_CODE_OAUTH_TOKEN` for the guide and the questions, `PR_QUIZ_KEY` (a random string, at least 32 bytes) for the quiz |
| App permissions | Pull requests, Issues and Commit statuses: write (the gate and the quiz's record). Organization Members: read, to check a submit comes from the review team |
| Repository property | `review_team`: the slug of the team that reviews this repository. Empty: no review request, and any person but the author may submit the quiz |
| Labels | `agent:evidence` and `agent:quiz`, which ask for a new guide and new questions |
| Ruleset | require `evidence / gate`, pinned to the org App |
| Org plugins | the `review-guide` skill, through `AGENT_PLUGINS` and `AGENT_PLUGIN_MARKETPLACES` |

## Why `.github/.github/`

Not a typo, and not removable. A `uses:` value is `{owner}/{repo}/{path}@{ref}`.
This repo is *named* `.github`, and GitHub requires reusable workflows to live in
`.github/workflows/` of their source repo, so both segments contain it. Composite
actions have no such rule, so they take a single segment:
`dodi-smart/.github/actions/agent-gate@v1`.

## When nothing happens

Check **state** before contents. A `disabled_manually` workflow produces no runs,
no logs and no failures. Every signal a person looks for is absent, which reads
exactly like "nothing needed doing".

```bash
gh api /repos/dodi-smart/<repo>/actions/workflows --jq '.workflows[]|"\(.state)\t\(.name)"'
```

Otherwise: the pull request may change the workflow itself, see Versioning, or
`agent:no-touch` may be set, which is working as intended and is checked before
everything else, so nothing in the log will hint at it.

## Contributing

`Self test` runs on every pull request touching `actions/`, `.github/workflows/`
or the Renovate preset. It asserts the kill switch across every workflow shape,
checks the runner presets against the table above, parses every YAML file,
validates the Renovate preset, and runs `hk check --all`. That runs shellcheck,
arbitre (workflow correctness and security, config in
`.github/arbitre.yaml`), typos and the whitespace and merge-marker checks
defined in `hk.pkl`.

`Private names` reads the text around the files: the commit messages, title and
body of every pull request here, again on each edit. Its list is the
organisation secret `PRIVATE_NAMES`, one name per line, any case, each spelling
on its own line. The secret must be available to this repository, which is
public. When it is empty, or the pull request comes from a fork, the run passes
with a warning that nothing was checked, so read that text yourself before you
merge. It does not see text typed into the merge dialog.

### Mirror-sync merge

`mirror-merge.yml` merges the org App's mirror-sync PR. A mirror sync copies
files the calling repository mirrors from other repositories and regenerates
what depends on them. The caller's sync workflow runs on a schedule from its
default branch, rebuilds `chore/mirror-sync` from the base as the org App, and
posts `mirror / recomputed`: `success` when its own tools produced the PR's tree
and nothing in it widens who may read what, `failure` when a person must look.
That workflow never merges. This one decides through `actions/merge-gate`,
policy `mirror-sync`, and merges when all of these hold:

| Rule | Refused when |
|---|---|
| not frozen | the repository variable `MIRROR_SYNC_FROZEN` is `true` |
| the head | is not the caller's `branch` (`chore/mirror-sync` by default; only a `chore/` branch is accepted) |
| the base | is not the default branch, or either is unreadable |
| the author | the PR or any commit is not the org App's, or the App's login is unreadable |
| no conflict | `mergeable_state` is `dirty` (the next sync rebuilds the branch) |
| the required check | is not `success` on the head |
| `mirror / recomputed` | is not `success` from the org App |
| `review / verdict` | with `require-review: true` only: is not `success` from the org App (the gate requests it) |

By default no `review / verdict` is asked for: the recomputation stands in.
Two inputs widen who can call it without widening what it merges:

- `branch` names the sync branch when it is not `chore/mirror-sync`, for a sync
  another repository pushes in. The target, never the pushing repository, posts
  `mirror / recomputed`.
- `require-review: true` also needs pr-review to approve the head. Use it when
  the mirrored content changes runtime behaviour: the recomputation proves the
  copy is faithful, the review reads what the copy changes.

Whoever rebuilds the branch must not push it again when it already carries the
same content: a new head discards `mirror / recomputed` and the review, so a
daily re-push keeps the PR from ever merging. A sync commit names its source in
a `Mirror-Source: <owner/repo>@<sha>` trailer, so a recompute reads it with
`git interpret-trailers` rather than from prose. The merge is a
squash under the PR's title with the commits' trailers, pinned to the head it
read. The caller passes only the two org App secrets:

```yaml
name: Mirror Merge
on:
  status:
  workflow_run:
    workflows: [PR Checks]
    types: [completed]
    branches: [chore/mirror-sync]
permissions: {}
jobs:
  merge:
    uses: dodi-smart/.github/.github/workflows/mirror-merge.yml@v1
    secrets:
      GH_APP_CLIENT_ID: ${{ secrets.GH_APP_CLIENT_ID }}
      GH_APP_PRIVATE_KEY: ${{ secrets.GH_APP_PRIVATE_KEY }}
    permissions:
      contents: read
      pull-requests: read
      checks: read
      statuses: read
```

### Git hooks

Lint runs as git hooks through [hk](https://hk.jdx.dev), configured in `hk.pkl`. Running `mise install` turns them on for your clone: the `postinstall` hook in `mise.toml` runs `hk install --mise`. CI skips it. The hooks include a conventional-commit check on the message.

- Run the checks by hand with `hk check --all`, or fix what can be fixed with `hk fix --all`.
- Skip the hooks for one commit with `HK=0 git commit ...`.
- The hook config is shared by every worktree of the clone. On a branch without `hk.pkl` the hooks do nothing, as long as hk is available globally: `mise use -g aqua:jdx/hk@2.4.0`. Alternatively, install once per machine with `hk install --global --mise` (Git 2.54 or later), which skips repos without hk config.

Read `AGENTS.md` before changing anything. If you add a workflow, add its rule to
the table there with the one line that says why, and extend
`actions/agent-gate/test.sh` if it introduces a new gate shape.
