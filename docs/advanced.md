# Advanced settings

You don't need anything here to get started. Everything on this page is off, or has a sensible default, until you set it. Unless a section says otherwise, settings go in `tars.config.yaml`.

- [Approvers and logins](#approvers-and-logins)
- [Write your own plan](#write-your-own-plan)
- [Repo toolchains](#repo-toolchains)
- [Parallel builds in one repo](#parallel-builds-in-one-repo)
- [Extra check commands](#extra-check-commands)
- [Evidence: screenshots and recordings](#evidence-screenshots-and-recordings)
- [Database migrations](#database-migrations)
- [Hard stops](#hard-stops)
- [Automatic merging](#automatic-merging)
- [Staging deploys](#staging-deploys)
- [Production deploys](#production-deploys)
- [Everything else](#everything-else)

## Approvers and logins

```yaml
runner_github_login: "your-bot-account"      # the login gh runs as; default: owner_github_login
planner_logins: ["your-github-username", "your-bot-account"]   # whose plan comments count
allowed_approvers_by_repo:                   # replaces allowed_approvers for that repo
  your-org/example-web-app: ["your-github-username", "a-teammate"]
deploy_approvers_by_repo:                    # who may add deploy:approved; default: the owner
  your-org/example-web-app: ["your-github-username"]
```

An approval counts only when all of this is true: an allowed login added `plan:approved`, the newest plan comment is by a `planner_logins` login, and that comment wasn't posted or edited after the approval. If you edit a plan, remove `plan:approved` and add it again.

A separate bot account for the runner is a good idea. GitHub then shows clearly what you did and what the runner did, and you can review its PRs as yourself.

## Write your own plan

You don't have to use the planner. Post a comment on the issue that starts with the marker and has one fenced `yaml` block:

````markdown
<!-- tars-plan v1 -->
**Goal:** show the last sync time in the footer.

**Acceptance criteria**
1. The footer shows "Synced <time>" and `npm test` covers it.

```yaml
builder: {model: claude-opus-5-6}
size: small
risk: []
touches: [src/components/Footer.tsx, tests/footer.test.ts]
units:
  - id: U1
    title: Footer sync time
    ac: ["The footer shows the sync time"]
    evidence: []
```
````

Then add one `lane:*` label and `plan:approved`. The `builder` line is only needed on `lane:claude`, and only to pick a model other than the default.

## Repo toolchains

```yaml
repo_toolchains:
  your-org/example-web-app: {node: 22}
```

The runner puts `$TARS_HOME/toolchains/node22/bin` first on the PATH for that repo. Create the folder and link the tools the repo needs:

```bash
mkdir -p ~/tars-runner/toolchains/node22/bin
for t in node npm npx corepack pnpm; do
  p=$(command -v "$t") && ln -sf "$p" ~/tars-runner/toolchains/node22/bin/"$t"
done
```

If the folder is missing, the runner logs an error and leaves the issue approved.

## Parallel builds in one repo

```yaml
max_parallel_jobs: 4
repo_limits:
  your-org/example-web-app:
    max_jobs: 2                        # replaces max_jobs_per_repo here
    append_paths: ["src/routes/index.ts", "docs/", "re:\\.test\\.ts$"]
    format_command: "npx prettier --write {files}"
```

Two plans in one repo run together only when their `touches` lists don't overlap. `append_paths` names files where separate additions can be merged safely: exact files, folders ending in `/`, or `re:` patterns. `format_command` runs on files the runner itself had to merge or renumber.

## Extra check commands

`pipeline.config.yml` also accepts `app_install`, `app_test`, `app_build` and `e2e` under `commands`. The order is install, app_install, test, app_test, typecheck, build, app_build, e2e. The runner installs Chromium for Playwright before `e2e`.

The runner refuses a check command that deploys, pushes or merges. One exception: a real `wrangler deploy` check runs when `prod_deploy: true` is set **and** a deploy approver has both added `deploy:approved` to the issue and commented `deploy-approved by <name>`.

## Evidence: screenshots and recordings

For UI work the runner can start your app, run your capture command against it, and link the results on the PR. It does this twice: once on the default branch (before) and once on the finished build (after).

In the repo's `pipeline.config.yml`:

```yaml
evidence:
  capture_command: "npm run evidence"   # reads EVIDENCE_BASE_URL, EVIDENCE_PHASE and EVIDENCE_OUT
  server_command: "npm run preview -- --port {port}"
  viewports: [390, 1440]
  capture_timeout_min: 20
```

Your command writes its files to `EVIDENCE_OUT`. The runner expects screenshots named `<phase>-<route>-<viewport>.png`, such as `after-home-390.png`.

**The runner publishes captures to a `pipeline-evidence` branch in the same repo**, so anyone who can read the repo can see them. Capture test data only.

For `project.type: flutter`, set `sim_command` instead. The runner boots an iOS Simulator (macOS only), records it and passes `SIM_UDID`. Set `evidence.simulator` to choose the device. `android: true` with `android_avd` also records an Android emulator.

Runner-wide defaults in `tars.config.yaml`: `evidence.enabled` (true), `port` (8787), `ready_timeout_s` (90), `capture_timeout_min` (45), `copy_branch_spec_to_before` (true), `rerun_failed` (true).

## Database migrations

The runner builds plans that add numbered migrations (`0042_name.sql`) in number order. If your repo has a script that renumbers a migration, the runner can assign the number at merge time, so parallel builds don't collide. In `pipeline.config.yml`:

```yaml
migrations:
  dir: packages/db/migrations
  renumber_command: "node scripts/renumber-migration.mjs {file} {number}"
  plumbing_paths: ["packages/db/migrations/meta/**"]   # generated files: on a conflict, take the default branch's side
```

The runner never applies migrations to a real database.

## Hard stops

The runner scans every PR for changes that deserve a person's attention: migrations that alter access or delete data, auth and permission code, billing code, secrets, and workflow or deploy config. With `auto_merge: false` it lists them on the PR. With `auto_merge: true` they block the merge. Check a PR yourself with:

```bash
bin/tars-runner.sh --hard-stops owner/repo#123
```

Tighten it with:

```yaml
hard_stops:
  all_migrations: true                  # every migration needs a human
  all_migrations_repos: [your-org/example-web-app]   # or only in these repos
  extra_paths: ["src/pricing/**"]
  prod_refs: ["prod-db\\.example\\.com"]             # regexes that identify production
```

## Automatic merging

**The default is that you merge every PR.** We suggest keeping it that way until you've read a few dozen of the runner's PRs. To let the runner merge, you need all of these:

1. `auto_merge: true` in `tars.config.yaml`.
2. Live mode (`dry_run: false` and `ARMED`).
3. One of the policies below for the repo.

Whichever policy you use, the runner merges only the exact commit that passed. The checks, secret scan, review and CI must all be green, with no hard stop, no unresolved review thread and no `merge:owner` or `class:prod` label.

**Policy A: small, low-risk classes.** In the repo's `pipeline.config.yml`, set `automerge.mode: "on"` and list `allowed_classes` (`docs`, `personal`, `other`). `max_changed_lines` and `never_paths` also apply.

**Policy B: merges that don't reach production.** For repos where merging deploys only to staging, or nowhere:

```yaml
merge_policy:
  your-org/example-web-app:
    auto: staging_first
    prod_deploy_paths: ["marketing/**"]   # merging these ships to production, so a human merges
```

**Policy C: every listed repo.** Applies policy B to each repo in `repos` that has no `merge_policy`, except those with `project.merge_deploys_to_prod: true`:

```yaml
verified_automerge:
  enabled: true
  require_ui_proof: true                # UI changes need evidence or an e2e check
  honor_never_paths: true               # also obey each repo's automerge.never_paths
  exclude_repos: [your-org/example-mobile-app]
```

`never_auto_merge_repos: [...]` rules a repo out under every policy. `merge_policy.<repo>.admin_override: true` merges with admin rights past branch protection, so avoid it if you can.

## Staging deploys

The runner can start a staging workflow whenever a branch moves:

```yaml
staging_deploy:
  your-org/example-web-app:
    workflow: deploy-staging.yml        # the file name must contain "staging"
    ref: main
    sha_input: sha                      # the workflow input that receives the commit
```

This runs in live mode only.

## Production deploys

**Off by default.** The runner deploys to production only when all three are true: `prod_deploy: true`, the repo's block has `enabled: true`, and a dry run has passed for that exact block.

```yaml
prod_deploy: true
prod_deploy_settings:
  branch: main
  repos:
    your-org/example-web-app:
      enabled: true
      staging_workflow: deploy-staging.yml
      staging_smoke:
        - {url: "https://staging.example.com/", status: 200, contains: ["Welcome"]}
      dry_run_command: "npm ci && npm run build && npx wrangler deploy --dry-run"
      deploy_command: "npm ci && npm run build && npx wrangler deploy"
      rollback_command: redeploy_previous
      smoke:
        - {url: "https://www.example.com/", status: 200, contains: ["Welcome"], not_contains: ["Application error"]}
      validate_window_s: 120
      timeout_min: 30
```

1. Test the block: `bin/tars-runner.sh --prod-deploy-dry-run your-org/example-web-app`. The staging step runs for real; nothing is deployed to production. Any edit to the block means running this again.
2. In live mode the runner first records the current commit as "in production" and deploys nothing. The next merge is the first one it deploys.
3. For each new commit it waits for CI, scans for hard stops, checks staging, deploys, then checks the live site. If that fails, it rolls back and reports.

A hard stop holds the deploy for you. After you deploy by hand, run `bin/tars-runner.sh --prod-deploy-ack your-org/example-web-app`.

If your own workflow deploys on merge, set `deploy_workflow: deploy.yml` instead of `deploy_command`. The runner then only validates the site and rolls back. That needs a custom `rollback_command` and a `rollback_check_command`.

Deploy commands can't call `gh`, `psql`, `supabase`, `git push` or secret commands. They do run with your user's own logins, so use an account with only the access it needs.

## Everything else

| Setting | Default | What it does |
|---|---|---|
| `discovery.enabled`, `.owners`, `.interval_min` | off | Finds repos of these owners that have `project.enabled: true`. A found repo is never auto-merged without its own `merge_policy` |
| `heartbeat_remote`, `heartbeat_repo`, `heartbeat_variable`, `heartbeat_every_min` | off | In live mode, writes the last poll time to a repo variable so you can monitor the runner |
| `package_policy.enabled` | `true` | Lets builders add, update and remove packages |
| `lanes.<lane>.quota_backoff_min` | 60 | Minutes a lane rests after a usage limit |
| `lanes.deepseek.avoid_peak` | off | Holds DeepSeek work during its peak-price hours, or moves it to `fallback_lane`. A `priority` label skips the wait |
| `lanes.claude.builder_passes`, `builder_passes_ceiling` | fix_loop values | Fix passes for one lane; works for any lane |
| `merge_gate.ci_wait_min` | 20 | How long to wait for the PR's CI |
| `merge_gate.no_ci_wait_s` | 180 | How long to wait for CI to appear before treating the repo as having none |
| `merge_gate.max_resyncs` | 3 | How often to update a PR that fell behind the default branch |
| `fix_loop.conflict_pass`, `max_conflict_passes` | `true`, 2 | Lets the builder resolve merge conflicts |
| `migrations.lock_wait_min` | 90 | How long a migration PR waits for another one to merge |
| `plan_marker` | `<!-- tars-plan v1 -->` | The text that marks a plan comment |

Set the GitHub repo variable `PIPELINE_ENABLED` to `false` to make the runner skip a repo without touching its files.

`TARS_ENV_FILE` points the scripts at a different `.env`. `GH_BIN`, `CLAUDE_BIN`, `OPENCODE_BIN`, `TIMEOUT_BIN` and `CURL_BIN` point at specific binaries.
