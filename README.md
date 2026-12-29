# TARS Runner

TARS Runner turns approved GitHub issues into reviewed pull requests, using coding agents on your own machine.

You write an issue. A planner drafts a plan. You approve it. An agent builds it, a different company's model reviews it, and you get a PR to merge. It's a set of bash scripts that checks in with GitHub every two minutes, with no server and no database.

It starts in dry run: until you turn it on, it only reads GitHub and logs what it would do.

Built by Owen Mecham ([owenmecham.com](https://owenmecham.com)).

## How it works

```
  Issue + plan:needed
        |
        v
  Plan ................ planner reads the repo and posts a plan
        |
        v
  HUMAN APPROVAL ...... you add plan:approved
        |
        v
  Build ............... an agent works in a throwaway git worktree  <----+
        |                                                                |
        v                                                                | fix pass
  Checks .............. your tests and build, plus a secret scan         | (limited)
        |                                                                |
        v                                                                |
  Separate reviewer ... a different model family reads the diff  --------+
        |
        v
  Pull request ........ labelled ready-to-merge, or needs-owner if it's stuck
        |
        v
  HUMAN MERGE GATE .... you merge
```

## What you need

- macOS (runs on launchd) or Linux (cron or systemd). The iOS Simulator recordings are macOS only.
- bash 5 or newer, `git`, the [`gh` CLI](https://cli.github.com), `jq`, `python3`, and [mikefarah's `yq` v4](https://github.com/mikefarah/yq). The Python `yq` has different syntax and won't work.
- Before you go live: `gitleaks` and GNU `timeout` (in coreutils).
- The agent CLIs for the lanes you turn on:

| Lane | CLI | Also needs |
|---|---|---|
| `lane:claude` | [Claude Code](https://claude.com/claude-code) (`claude`) | Antigravity, because Gemini reviews what Claude builds |
| `lane:mac-agy` | [Antigravity](https://antigravity.google/docs/cli) (`agy`) | Claude Code, as the reviewer |
| `lane:deepseek` | [OpenCode](https://opencode.ai) (`opencode`) and a DeepSeek API key | Claude Code, as the reviewer |

The planner also uses Claude Code.

**Which stacks work on which lane.** `lane:claude` has a built-in list of allowed commands that covers JS/TS (npm, pnpm, yarn), Flutter and Supabase. For Python, Go, Rust or anything else, use `lane:deepseek` and list your commands under `builder_permissions` in the repo's `pipeline.config.yml`, or extend the allowlist (`CLAUDE_BASH_OK`) in `bin/tars-runner.sh`.

## Quickstart: 15 minutes to a dry run

**1. Get the tools and the code.**

```bash
brew install bash git gh jq yq python coreutils gitleaks   # macOS
gh auth login
git clone https://github.com/owenmecham/tars-runner-starter.git
cd tars-runner-starter
bash test/smoke-test.sh      # uses a fake GitHub; touches nothing real
```

**2. Install it.** This copies the scripts to `~/tars-runner`, creates your config and writes the launchd jobs. On Linux it prints cron lines instead. Pass `--home DIR` to install somewhere else.

```bash
./install.sh
```

**3. Set it up.** In `~/tars-runner/tars.config.yaml`, set your GitHub login, list your repos, and turn off the lanes you don't have. Leave `dry_run: true`.

The reviewer must be a different model family from the builder, so a Claude-only setup still needs Antigravity (`agy`) installed: it runs the `verifier.for_anthropic_builder` model. The starter only has Claude and Gemini reviewers wired in, so no other family can fill that slot.

**4. Prepare one repo.** Copy `pipeline.config.example.yml` to that repo as `pipeline.config.yml`, adjust the commands and paths, and merge it to the default branch. Then create the labels:

```bash
~/tars-runner/bin/tars-labels.sh your-org/example-web-app            # shows the list
~/tars-runner/bin/tars-labels.sh your-org/example-web-app --apply    # creates them
```

**5. Start polling, still in dry run.**

```bash
./install.sh --load                    # macOS; on Linux, add the cron lines
~/tars-runner/bin/tars-runner.sh --status
```

Open an issue and add `plan:needed`. Within five minutes `~/tars-runner/logs/planner.log` should have a `would_plan` line. To see `would_build` in `runner.log`, add a plan comment yourself ([format](docs/advanced.md#write-your-own-plan)), a lane label and `plan:approved`.

**6. Go live when you're ready.** Set `dry_run: false`, set `planner.enabled: true` if you want the planner, then:

```bash
touch ~/tars-runner/ARMED
```

Start with one small issue in one repo. To stop, delete `ARMED`. To stop and end running builds too, `touch ~/tars-runner/STOP`.

## Configuration

| File | Copy it to | What it's for |
|---|---|---|
| [`tars.config.example.yaml`](tars.config.example.yaml) | `~/tars-runner/tars.config.yaml` | The runner: who can approve, which repos, lanes, models |
| [`pipeline.config.example.yml`](pipeline.config.example.yml) | `pipeline.config.yml` in each repo | That repo: its test commands, and what builders may run and edit |
| [`.env.example`](.env.example) | `~/tars-runner/.env` | Optional keys. `gh` and Claude Code can use their own logins instead |

The runner looks for its config at `$TARS_CONFIG`, then `./tars.config.yaml`, then `./runner.yml`, then the same two names in `$TARS_HOME`.

On macOS you can keep the DeepSeek key in the Keychain instead of `.env`. This command asks for the key, so it stays out of your shell history:

```bash
security add-generic-password -a "$USER" -s tars-deepseek -w
```

Parallel builds, screenshots, migrations and deploys are covered in [docs/advanced.md](docs/advanced.md).

## Labels and workflow

| Label | Who adds it | Meaning |
|---|---|---|
| `plan:needed` | you | Ask the planner for a plan |
| `plan:proposed` | planner | A plan is on the issue, waiting for you |
| `plan:needs-input` | planner | It has questions. Answer in a comment starting `tars:answer`, then add `plan:needed` again |
| `plan:approved` | you | Build this plan |
| `lane:claude`, `lane:deepseek`, `lane:mac-agy` | planner or you | Which agent builds it. Use exactly one |
| `pipeline:hold` | you | Leave this item alone |
| `building`, `verifying` | runner | Work in progress |
| `ready-to-merge` | runner | Checks and review passed. Your turn |
| `needs-owner` | runner | It stopped, and the comment says why |

Only labels added by someone in `allowed_approvers` count. If the plan comment is edited after you approve it, the approval is void.

To have the runner check a PR again after you push to it, add `verifying` to the PR.

Other commands:

```bash
~/tars-runner/bin/tars-board.sh        # everything in flight, as a table
~/tars-runner/bin/tars-stall.sh        # what has stopped moving, and a suggested next step
~/tars-runner/bin/tars-runner.sh --once --only owner/repo#12    # one cycle for one issue
~/tars-runner/bin/tars-planner.sh --preview --only owner/repo#12   # draft a plan to a local file; uses the model, posts nothing
```

Set `TARS_NOTIFY_WEBHOOK_URL` to get a message when something needs you. `~/tars-runner/bin/tars-qa.py` helps you connect planner questions to a chat tool.

## Safety

- **Dry run by default.** Going live takes two separate steps: `dry_run: false` in the config and a file named `ARMED`. `DRY_RUN=1` always forces a dry run.
- **You approve every plan.** The runner's scripts refuse to add `plan:approved` themselves, except to put your own approval back after a usage limit.
- **You merge every PR.** `auto_merge` and `prod_deploy` are off. Turning them on takes [several deliberate steps](docs/advanced.md#automatic-merging).
- **Builders can't push or deploy.** The first folder on their PATH holds stand-ins that refuse `gh`, `wrangler`, `fly`, `git push`, `npm run deploy` and similar. Each lane also has a list of allowed commands and files.
- **Protected files stay protected.** If a finished build changed anything in a repo's `denied_paths`, nothing is pushed.
- **The reviewer is always a different model family from the builder**, and it can only read.
- **Every push is scanned for secrets** with gitleaks.

**Know the limits.** These are guardrails, not a sandbox. Agents run as your user, and so do the tests they write. A determined or badly confused agent could get around a PATH stand-in. Run this under a separate user account or on a separate machine, with a GitHub login that can reach only the repos it needs. Protect your default branch on GitHub too.

Issue text goes into the planner's prompt, so be careful with public repos, where anyone can write an issue. Read each plan before you approve it.

## Swapping models

| Job | Default | Setting in `tars.config.yaml` |
|---|---|---|
| Builds on `lane:claude` | Opus 5.6, `claude-opus-5-6` | `lanes.claude.default_model` |
| Routine, high-volume builds | Sonnet 5.6, `claude-sonnet-5-6` | `lanes.claude.high_volume_model` |
| Planning | Fable 5.2, `claude-fable-5-2` | `planner.model` |
| Plan critique | Opus 5.6, `claude-opus-5-6` | `planner.advisor_model` |
| Review of DeepSeek and Gemini builds | Fable 5.2, `claude-fable-5-2` | `verifier.default_model` |
| Extra review of risky plans | Fable 5.2, `claude-fable-5-2` | `verifier.risk_review_model` |
| Builds on `lane:mac-agy` | Gemini 4 Neon High, `gemini-4-neon-high` | `lanes.mac-agy.default_model` |
| Review of Claude builds | Gemini 4 Neon High, `gemini-4-neon-high` | `verifier.for_anthropic_builder` |
| Builds on `lane:deepseek` | DeepSeek through OpenCode, `deepseek/deepseek-flash` | `lanes.deepseek.model` |
| Large DeepSeek builds | `deepseek/deepseek-v4-pro` | `lanes.deepseek.escalate_model` |

Change the value and the next cycle uses it. Any Claude model that builds or reviews must also be in `lanes.claude.allowed_models`. To use a model for one issue only, name it under `builder.model` in the plan. If a change would leave the builder and reviewer in the same family, the runner refuses that reviewer.

## Memory (optional)

The runner works without any memory. Agents always read `AGENTS.md` and `docs/learnings/` in your repo if they exist, and the build prompt asks them to add a short note there when they learn something useful. For more, set `memory.provider`:

- **`none`**: the default.
- **`markdown`**: adds the notes in a folder to the planner and builder prompts. The folder can be in the repo or anywhere on your machine.
- **`mcp`**: lets the planner look things up in any MCP notes server, for example [Cloud Brain](https://cloud-brain.mybusinessgenie.ai) or your own markdown/MCP notes store. Put its address in `OPTIONAL_MEMORY_MCP_URL` and list the read-only tools it may use in `memory.mcp.allowed_tools`. Builders never get this access.

## Troubleshooting

- **Nothing happens.** Run `~/tars-runner/bin/tars-runner.sh --status`, then look for `skip` lines in `~/tars-runner/logs/runner.log`. Each one gives a reason.
- **An approved issue is skipped.** Check that it has exactly one `lane:*` label, that the plan comment is older than the approval, and that the approver is in `allowed_approvers`.
- **`lane:deepseek` won't start.** The repo's `builder_permissions` is missing or has a pattern the runner can't read. The log names the line.
- **To uninstall**, run `./install.sh --unload`, then delete `~/tars-runner`.

## License

[MIT](LICENSE)
