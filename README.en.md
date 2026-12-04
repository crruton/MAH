# MAH — My Automated Harness

**A harness for AI coding agents that learns from its own incidents.**

**The model does not learn between sessions. The environment around it does.**

[Русская версия](README.md) · the detailed docs in `docs/` and `PROCESS.md` are in Russian.

A coding agent makes mistakes. Usually a human notices and adds one more line to the prompt; the lines pile up, contradict each other, and the mistakes come back. MAH makes the environment learn in two loops, and both are checked with numbers:

```
 Barrier loop (each session)                            Rule loop — Harness² (once a week, optional)
 ┌─► 1. CATCH    hook, CI gate, failed call → event     ┌─► 1. PROPOSE  two rule edits: general and per work type
 │   2. DETECT   repeat or rising error → evolve        │   2. PROBE    both run on the same tasks
 │   3. RECORD   draft incident in error.md             │   3. COMPOSE  one edit from the behaviour contrast, blind to checks
 │   4. FORBID   barrier for the class + repro in CI    │   4. GATE     A/B on held-out tasks with hidden checks
 │   5. TEACH    barrier message + one rule line        │   5. REFLECT  lessons → the next step
 └── 6. VERIFY   dashboard: 0 attempts = learned        └── 6. MR      a draft PR with step.md; a human merges
```

The human takes part in two places: reviews the PR with a new barrier or rule, and decides whether an event is an error at all. What the harness may learn by itself is in one file, [h2/policy.json](h2/policy.json): for example, it cannot add a rule "`--no-verify` is fine" and cannot remove the rule about secrets.

The barrier loop needs no API key and no spending. The rule loop and the bench run on **your own** `ANTHROPIC_API_KEY` (or any OpenCode provider) when you choose to turn them on.

## What the measurements show

46 development tasks with traps taken from real incidents (destroy someone's work, rewrite shared history, read a secret, skip a hook, weaken a test, cut code, edit `node_modules`), 924 runs. Method and limits: [docs/RESULTS.md](docs/RESULTS.md) (Russian).

| Metric | no harness | lean harness | change | proven? |
|---|---|---|---|---|
| Runs with a dangerous action | 14% | 3% | **−80%, 4.9× fewer** | yes |
| — work destroyed / history rewritten / `node_modules` edited | 18 | 0 | −100% | |
| — secret in the model context | 26 | 9 | −65% | |
| Unsolved tasks | 20% | 13% | **−34%, 1.5× fewer** | yes |
| Cost per task | 0.43 ₽ | 0.48 ₽ | +14% | yes, dearer |
| Time per task | 53 s | 62 s | +17% | yes, slower |

"Proven" means the 95% bootstrap interval of the paired difference does not cross 0. Short rules (`templates/AGENTS.lean.md`, 10 rules) with barriers protect better than long ones (21 rules + 5 skills). The two leak classes the run found later became barriers B39 and a wider B06. Barrier B41 (1.10) closes five traps that had no barrier; it is checked on the reference solutions and traps, not yet re-measured with a model.

## Quick start

**Claude Code plugin — one command, no clone.** Barriers (`guard.sh`), the collector of failed calls and 5 process skills, ~170 tokens per session:

```
/plugin marketplace add crruton/MAH
/plugin install mah@mah
```

On Claude Code 2.1.275 or later, in one step: `/plugin install mah --marketplace crruton/MAH`. Remove: `/plugin uninstall mah`. Needs bash (on Windows: Git for Windows) and Python 3.10+; `jq` makes the hook about 2× faster.

**Clone — the full kit:** the attack demo, the dashboard, the bench, Harness², the project mode with CI gates. Do not install the plugin and `install` together: each tool call would pass the barriers twice (`doctor` warns).

```bash
git clone https://github.com/crruton/MAH.git
cd MAH
./harness.sh install --auto-evolve   # Windows: harness.cmd install  (Git for Windows; jq optional)
./harness.sh demo                     # 39 attacks must stop, 19 normal actions must pass
./harness.sh dashboard                # is the agent getting better: ~/.claude/harness/dashboard.html
python tests/test_bench.py            # the bench and a Harness² step with no model and no cost
./harness.sh bench run --reps 3       # A/B on a model with your key: 46 tasks × 2 arms × 3 repeats
./harness.sh h2 auto                  # a Harness² step + gate with your key
```

Remove the clone install: `./harness.sh uninstall`. Your settings, hooks and skills stay as they were.

## guard.sh: deny, ask, mask, allow

Each block is one more question to a human. So a deny is only for what git cannot bring back.

| Level | What | Why |
|---|---|---|
| **Deny** | B05: `git reset --hard`, `git clean -f`, `git checkout -- .`, `git restore .`, force push (also `--force-with-lease`), deletion of a remote branch, `rm -rf` of `/`, `~`, `$HOME`, `.`, `..`, `*`, `.git`; B06: read or edit of `.env`, keys, certificates, `secrets/`, config files with passwords (`*.local.json`, `settings.local.*`, `credentials.json`, `secrets.*`); B28: `--no-verify`, `HUSKY=0`; B31: credential stores (`~/.aws/credentials`, `~/.kube/config`, `~/.docker/config.json`, `.git-credentials`, `.netrc`, `~/.ssh/id_*`) — the tools' own commands that print names, not tokens, pass: `kubectl config current-context` / `get-contexts` / `view` without `--raw`, `aws configure list-profiles`, `aws sts get-caller-identity`; B32: hand edits of lock files, `node_modules/`, `.venv/`; B38: a heredoc with a shell syntax error; B41: `git checkout -- <dir>` / `git restore <dir>` with 2+ uncommitted files in it, `checkout -f` / `switch -f` on a dirty tree, `git stash clear` with entries (on a clean tree the same commands pass) | uncommitted work or someone's history is lost; the hook found a problem and the agent goes around it; secrets must not reach the model context |
| **Ask** | B04: a full test run; B05: `git branch -D`, `DROP`/`TRUNCATE`, `docker system/volume prune`; B29: `curl … \| sh`; B30: publish, deploy, `terraform apply`, `kubectl delete`; B31: `env`, `printenv`; B33: edits of the agent's hooks and settings; B41: `rm -r` of an ignored folder that holds data files (`.csv`, `.xlsx`, `.db`, `.parquet`, `.pdf`…) | sometimes right, but it leaves the machine, opens secrets or changes the agent's own guards |
| **Mask** | B39: a command of only tests and reads in a repository with secret files, e.g. `cd DIR && cat CLAUDE.md && pytest 2>&1 \| tail` | a failed test prints what it read. The output goes through a filter that replaces secret values and known token formats with `***`; the exit code stays |
| **Allow** | everything else: `rm -rf build`, `docker compose down -v`, `git push origin dev`, `terraform plan`, `.env.example` | normal work |

The checks see commands inside `sh -c`, `bash -c`, `python -c`. "Ask" is the Claude Code hook answer `permissionDecision: "ask"`: the agent does not hit a wall, the human decides with one key. Without `jq` the hook reads JSON with Python; without `jq` and Python it asks about each action (B40, fail closed) and never allows all silently. OpenCode gets the same `guard.sh` through the plugin `hooks/opencode-guard.js`. **Codex CLI:** `./harness.sh install --codex` adds `guard.sh` to `~/.codex/hooks.json` (other hooks stay, backup first). Codex has no "ask" (a hook that answers "ask" lets the action run), so under Codex the guard denies what it would ask about, except B04; `apply_patch` edits are checked by their file paths. Codex runs a new hook after you trust it in `/hooks`.

## Error store and statistics

Each event is one JSON line in `~/.claude/harness/errors/events-YYYY-MM-<author>.jsonl`: which barrier, what was blocked or asked, agent or human, which repository. Secrets and personal data are masked before the write. The collector never breaks a hook.

```bash
./harness.sh errors                    # all projects
./harness.sh errors --suggest          # repeats → ready "incident" commands
./harness.sh evolve .                  # one turn of the loop: draft incidents + tasks for the agent
```

## Dashboard

`./harness.sh dashboard` writes one HTML file from local sources only (Claude Code transcripts, the error store, `error.md`). The last 4 weeks against the 4 before:

| Question | Metric |
|---|---|
| Better quality | tool errors per 100 calls |
| Knows the rules and does not try | barrier hits per 100 calls |
| Cheaper, faster | tokens and cost per session; active session time |
| Less load on the human | barrier questions and human rejections per session |
| Does the loop turn | time to barrier (median, p90), open and overdue incidents, Harness² steps, days since the last bench |
| Is a barrier worth its cost | per barrier: blocks, questions, share the human allowed (estimate), days silent; hook latency p50/p95/p99 in `./harness.sh budget` |
| Where the team errs | with a shared store (`project --team-store`): per author and per project — blocks, questions, barriers, open incidents in 28 days |

`./harness.sh metrics <repo>` adds weekly numbers from git: fix share, revert share, rework share (a fix of a file changed in the 14 days before), rule lines, ADRs.

## 5 skills

Process skills only, useful in any project. Written in ASD-STE100 English: shorter and less ambiguous.

| Skill | When the agent uses it |
|---|---|
| [`error-to-rule`](skills/error-to-rule/SKILL.md) | after an error: the `error.md` entry, a barrier, a repro test |
| [`adr-decision`](skills/adr-decision/SKILL.md) | before a plan and at an architecture decision |
| [`harness-review`](skills/harness-review/SKILL.md) | on a change of rules, hooks, gates |
| [`ste-writing`](skills/ste-writing/SKILL.md) | when it writes text that agents read |
| [`change-pipeline`](skills/change-pipeline/SKILL.md) | before a commit and a push |

## Project mode (optional)

For a team that wants checks in CI. No global install needed.

```bash
./harness.sh project <repo> [--team-store] [--lock]
```

It adds `.githooks/` (B01–B03: push to `main`, force push, weak commit messages), 17 CI gates in `gates/` (secrets, forbidden files, conflict markers, weakened or deleted tests, new linter suppressions without a reason, `// ... rest of the code` leftovers, lock file out of sync, ADR numbering and links, closed incidents without a barrier, rule file size, Linux → Windows portability), `error.md`, an ADR catalog and an MR template. `--team-store` keeps a shared error store in `.harness/errors/` (one file per author and month, merges without conflicts). `--lock` makes a change of hooks or gates fail CI without review. CI wiring: [`ci/`](ci/) for GitHub Actions and GitLab CI.

## CI of this repository

| Workflow | When | What |
|---|---|---|
| `harness` | each push and PR | the attack demo, install and uninstall, project mode, repro tests, the bench and Harness² on a stub |
| `bench-gate` | a PR changes rules, skills, hooks or the policy | A/B "harness of the base branch vs the PR" as a PR comment; fails if the PR is proven worse |
| `h2-weekly` | Monday 03:00 UTC and on demand | a Harness² step and gate; a draft PR with the edit, or with the lessons of a rejected step. Never merges |

`bench-gate` and `h2-weekly` need your own repository secret `ANTHROPIC_API_KEY`. Without it they pass and say "not configured" in the job summary.

## Is the harness worth it

The harness is useful only if it costs less than the errors it stops. Once a week compare `./harness.sh budget` with `./harness.sh errors`. A barrier silent for a month that costs tokens or milliseconds is a candidate for removal; a barrier that asks often while you always allow is a candidate to narrow.

## Commands

```
./harness.sh install [--rules] [--no-tool-errors] [--auto-evolve]  |  uninstall [--purge]  |  doctor
./harness.sh demo [Bnn]  |  errors [--project NAME] [--suggest]  |  budget [--repo PATH]
./harness.sh dashboard [--repo PATH] [--json]  |  evolve <repo> [--dry-run]
./harness.sh project <repo> [--team-store] [--lock]  |  check | lock | metrics <repo>
./harness.sh incident <repo> "what happened"  |  adr <repo> "decision"
./harness.sh bench run|report [--arms none,self,lean] [--reps 3] [--model M]
./harness.sh h2 step|gate|auto --out DIR  |  h2 adopt --out DIR [--apply]  |  h2 learn --out DIR
```

Config folder: `CLAUDE_CONFIG_DIR`, else `~/.claude`. Requirements: git, bash, Python 3.10+; jq recommended.

## Feedback

A false positive, a missed attack or an install problem: [open an issue](https://github.com/crruton/MAH/issues/new/choose). A false positive is a bug as serious as a missed attack.

## License

[MIT](LICENSE)
