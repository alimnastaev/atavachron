# atavachron

**From a flyctl bug report to a fix that passes flyctl's own CI: a failing test first, three sandboxed fixes, and a person in charge.**

[Demo video, 1:44](https://x.com/alimnastaev/status/2127151516406464684) · [Draft PR #8](https://github.com/alimnastaev/flyctl/pull/8) · [its CI checks, all passing](https://github.com/alimnastaev/flyctl/pull/8/checks) · Fly.io Hacksgiving 2026

## The problem

An AI agent can write a plausible pull request in minutes. A maintainer can't trust it: nothing shows the bug was real, nothing shows the change fixes that bug and only that bug, and the agent graded its own work. So the PR waits in a review queue and often costs the maintainer more time than it saves.

## What atavachron does

It makes an AI-written fix earn its way to a pull request, with evidence at every step.

1. **Proof first.** Claude writes one failing test for the bug report. Code runs it 3 times on a clean, sandboxed Sprite, and a person approves it. No test, no fix.
2. **More than one answer.** Three fixes with three strategies run in parallel, each on its own Sprite, each checked by code against the approved test.
3. **A person chooses.** Passing the same checks doesn't make fixes equal, so a person reads them side by side.
4. **Clean replay, then a draft PR.** The chosen fix is replayed alone on a clean Sprite, then becomes a draft PR in a fork, in flyctl's own template. flyctl's CI is the outside referee. Nothing is posted to `superfly/flyctl`.

## Results

- **flyctl #2521** (a service with no internal port or protocol is accepted; open since July 2023): from bug report to [draft PR #8](https://github.com/alimnastaev/flyctl/pull/8) in about 30 minutes, reviews included, for $0.28 of Claude usage. All five of flyctl's CI checks pass: lint, pre-commit, and the full test suite on Linux, macOS and Windows. The PR title is Claude's, written for its own change.
- **flyctl #3577** (`fly ssh sftp shell -C` is ignored): it can only be shown over a live SSH connection, which the sandbox doesn't have. atavachron wrote no test, said why, and spent nothing on fixes ($0.07). Saying no is a result.
- **Why proof comes first:** of 17 open flyctl bug reports checked against the code during the week, only 2 were real bugs in flyctl's code. The rest were already fixed, on Fly's servers, needed live infrastructure, or were questions. Paying for fixes before proving the bug would have wasted most of the money.

## Why Sprites

- **Checkpoints make "clean" cheap and checkable.** Every attempt starts from the same baseline checkpoint, and a restore after it wipes whatever the AI-written code did.
- **Connectors keep keys off the machines.** Workers run AI-written code with no credentials: the Sprites gateway adds the Anthropic key, and GitHub writes go through a fork-only connector on the home Sprite.
- **Network policy locks the workers in.** A worker can reach only the gateway.

Built on 3 Sprites (one home, two workers) with 3 connectors (Anthropic, TypeSafeAI's Jev, a custom GitHub one), between November 24 and 29, 2026: see the commit history and [NOTES.md](NOTES.md).

## Questions a reviewer might ask

- **Where is the agent, if a person decides?** The agents do the work: Claude Code writes the test and the fixes on its own, and Jev triages. The harness decides what runs where. A person makes the four calls that end with their name on a PR: Reproduce, Approve, Choose, Draft PR.
- **Why not let a model pick the best fix?** The fixes were written after reading untrusted text, and a diff can argue for itself; a test result can't. In the #2521 runs, a fix that passed every check was still wrong: its error message called the documented config layout a mistake.
- **Why three fixes, not one?** Identical prompts tend to fail the same way. Three strategies (smallest change, root cause, two hypotheses) give a person real alternatives, at 7 to 9 cents each.
- **Why not open the PR upstream?** Maintainers' time. Drafts stay in the fork; taking one upstream is a separate, human step.
- **What stops a malicious bug report?** It's treated as data: fetched by code, hidden text stripped, fenced in the prompt. Workers are sealed, hold no credentials and can reach nothing but the Sprites gateway, and a person approves both the test and the fix. See [SECURITY.md](SECURITY.md).
- **What if the bug can't be reproduced?** The run stops and says why, before any fix is paid for (#3577).
- **Does it work beyond flyctl?** Not yet: it's built for Go and pinned to one flyctl commit. Another repository needs its own worker baseline.
- **Can I run it?** It needs a Sprites org, three connectors and a token, so the fastest look is the demo video and PR #8. The 200+ tests run offline: `mix test`.

## How a run works, in detail

```mermaid
%%{init: {"theme": "neutral"}}%%
flowchart LR
  I["Bug report number"] --> P["Preview<br/>exactly the text Claude will see,<br/>PRs that reference it, advice"]
  P -->|"person: Reproduce"| R["R: Claude writes one failing test<br/>(sandboxed Sprite)"]
  R --> V["V: code runs it 3 times<br/>on a clean Sprite"]
  V -->|"person: Approve"| F["A, B, C: three fixes,<br/>three strategies, in parallel"]
  F --> K["Code checks each:<br/>approved test 3/3, package tests,<br/>test file untouched"]
  K -->|"person: Choose"| W["W: the chosen fix alone,<br/>replayed on a clean Sprite"]
  W -->|"person: Draft PR"| D["Draft PR in the fork,<br/>flyctl's template"]
  D --> CI["flyctl's own CI"]
```

1. **Intake.** You give an issue number. The harness fetches the issue from GitHub itself (text is never pasted), refuses anything that isn't an open flyctl issue, and strips what a reader of github.com wouldn't see (HTML comments, invisible or direction-changing Unicode), listing what it removed. The preview shows the body exactly as Claude will see it, marked untrusted.
2. **Triage, before any model is paid.** Code looks up pull requests that reference the issue (from its timeline, which catches PRs that only mention it) and blocks the run if one is open or merged. A small model (Jev, from TypeSafeAI) scores a few fixed yes/no questions, for example "needs live Fly infrastructure"; code turns the scores into advice. It never decides anything.
3. **Reproduce (R, then V).** Claude Code, on a sandboxed Sprite, writes exactly one Go test and no fix. Code accepts it only if it changes nothing but `_test.go` files, adds exactly one test, and calls flyctl's code rather than parsing its source. Then V applies that test to a freshly restored Sprite and runs it three times: every run must build and fail on an assertion.
4. **A person approves the test.** The dashboard shows the test and its failure. Nothing is fixed until someone agrees the test shows the reported bug.
5. **Three fixes (A, B, C).** Each gets the approved test committed first and one strategy: *smallest change*, *root cause*, or *two hypotheses* (name two causes, check both, fix the one the evidence supports). Claude must run `gofmt` and `go vet` and follow flyctl's lint rules, and ends its summary with a commit title for its own change. Code then checks: the approved test passes 3 of 3, the package's tests pass, and the test file is untouched. Claude never grades its own work.
6. **A person chooses.** Passing the same checks doesn't make fixes equal, so the dashboard shows each summary, title and diff side by side. In the #2521 run, B also edited a test fixture; the card says those files are left out of the replay.
7. **Replay (W, no AI).** Only the chosen fix's changes to non-test `.go` files are applied, on top of the approved test, on a clean Sprite, with the same checks. The checks a fix ran on its own Sprite are provisional; the replay is the evidence a PR rests on.
8. **Draft PR.** The files are rebuilt from flyctl's originals and the reviewed diffs, and every file's git blob hash must match what was tested. The PR follows flyctl's `.github/pull_request_template.md`, as its `AGENTS.md` asks. It is a draft, in `alimnastaev/flyctl`, against a branch pinned to the commit the Sprites were built on.

## Architecture

```mermaid
%%{init: {"theme": "neutral"}}%%
flowchart TB
  subgraph home["Home Sprite"]
    UI["Phoenix LiveView dashboard"]
    CTRL["Admission controller<br/>queue, concurrency limit, worker states"]
    CLEAN["Cleaner<br/>restore checkpoint, re-arm network policy"]
    DB[("SQLite<br/>runs, attempts, evidence")]
  end
  subgraph workers["Worker Sprites (no credentials)"]
    WA["atavachron-worker-a"]
    WB["atavachron-worker-b"]
  end
  GW["Sprites connector gateway<br/>Anthropic key, fork-only GitHub token, Jev"]
  UI --> CTRL --> WA & WB
  CLEAN --> WA & WB
  WA & WB -->|"Claude Code, via the gateway"| GW
  home -->|"draft PRs, fork only"| GW
```

- **One controller decides everything.** The admission controller owns the concurrency limit, the queue, the running attempts and each worker's state (`dirty`, `cleaning`, `clean`, `busy`, and `broken` after three failed restores in a row). An attempt starts only when the limit allows it *and* a worker is clean. Attempts run under a supervisor; a crash is retried on a clean worker, a timeout or a kill ends it.
- **Every attempt starts from a checkpoint.** After every attempt, the worker is restored to its baseline checkpoint (flyctl at a pinned commit, Go modules cached, the seal installed). Only clean workers are leased, so restores never overlap with work.
- **Stack:** Elixir, Phoenix LiveView, SQLite (Ecto), the Sprites SDK. More than 200 tests run offline against a fake Sprite client.

## Dashboard controls

Besides the run cards (Reproduce, Approve, Choose, Draft PR), the dashboard has controls for the machinery itself. They exist for two reasons: to check that the whole path works before spending money on a real bug report, and to show, not just claim, that the harness recovers when an attempt fails.

| Control | What it does | Why it exists |
| --- | --- | --- |
| **Concurrency** slider (0 to 3) | Sets how many attempts may run at once. Raising it starts queued attempts, one per clean worker. Lowering it stops nothing: running attempts finish and new ones wait. 0 pauses. | The limit is a policy and the workers are capacity, so they're separate: at most as many attempts run as there are clean workers, whatever the limit. Lowering drains, so slowing down never throws work away. |
| **Smoke test: Script** (free) | Queues a run whose "fix" is a fixed shell command that appends one line to flyctl's `README.md` on a worker. | Checks the whole path without AI and without a bug report: leasing a clean worker, the firewall and seal proofs, running a command sealed, reading the diff, then cleaning the worker. Useful after a deploy or a worker rebuild. |
| **Smoke test: Claude** (at most $0.30) | The same, but Claude Code makes the one-line change, with a $0.30 budget. | Checks the paid path end to end: Claude Code running sealed on a worker, reaching Anthropic only through the Sprites gateway with a placeholder key, within its budget. |
| **Chaos: kill a random attempt** | Kills a random running attempt, including its command on the worker, as if it had crashed. Enabled only while an attempt runs. | Fault injection. The controller treats it like a crash: the attempt is retried first in line, on a clean worker, up to its retry limit. It shows the supervision design working, live. |
| **kill** (on each running attempt) | Ends that attempt for good: its command and everything it started on the worker are killed. | A person's decision to stop something. Unlike Chaos, a kill is never retried. |

Smoke runs touch only a throwaway copy of flyctl on a worker, which the cleaning restores. They end as passed, never become pull requests, and get no Draft PR card.

## Sprites connectors

Every third-party call goes through the Sprites connector gateway, which injects the credential, so no key ever sits on a Sprite.

| Connector | Used by | What for | Limits |
| --- | --- | --- | --- |
| **Anthropic** | worker Sprites only | Claude Code writes tests and fixes | Workers see a placeholder key; the key's Anthropic workspace has a monthly spend limit |
| **TypeSafeAI** (Jev) | home Sprite only | yes/no scores at triage, shown as advice | Allow list: two API paths |
| **Custom API** (`github-fork`) | home Sprite only | branches, one commit and a draft PR in the fork | Fine-grained token for `alimnastaev/flyctl` only; allow list holds only the paths used; nothing can update an existing branch; reading `superfly/flyctl` through it is refused |

## Safety model

The bug report is written by a member of the public, so everything downstream of it is treated as possibly hostile.

- **Workers hold no credentials.** Claude Code's Anthropic key is injected by the Sprites gateway; the worker only sees a placeholder. The only GitHub token is a fine-grained token for the fork, held by a gateway connector whose allow list holds only the paths atavachron uses.
- **Every worker command runs sealed:** private mount and PID namespaces, then a root-owned guard that hides the Sprite API socket, sets `no_new_privs` and drops every capability. Before any untrusted text reaches a worker, a probe checks from inside the sandbox that `sudo` fails, the socket is unreachable, the capability set is empty and `no_new_privs` is set. Anything missing stops the attempt.
- **Network policy:** a worker can reach only the Sprites API, where the gateway lives. A restored checkpoint brings back the network policy it was taken with, so after every restore the cleaner sets the policy and reads it back; anything but an exact match marks the cleaning failed, and the worker isn't leased. Each attempt also checks from inside the sandbox that the policy is enforced.
- **Explicit paths.** The exec API's default PATH starts with a folder the Sprite's user can write to, so every worker command gets atavachron's own PATH, and its tools are called by absolute path.
- **Reported to Fly.io first.** The restore behaviour and the PATH one were reported privately to Fly.io's security team on November 29, 2026, before this repository was public. See [SECURITY.md](SECURITY.md).
- **Untrusted text is data.** Bug reports enter prompts only inside a block with a random boundary, with our instructions before and after. Model output and test output are stored cut short and always shown escaped. Claude's text in a PR sits in a code block, so it can't link or @mention.
- **Nothing reaches upstream.** All writes go to `alimnastaev/flyctl`, as drafts. PR text writes issue references as code and breaks up web addresses, so GitHub can't add events to upstream issues. Upstreaming is a separate, human step.
- **Secrets stay out of logs.** The home Sprite holds one Sprites token, scoped to the workers, in a file it refuses to load if anyone but its owner can read it. A logger filter redacts it from every log event, crash reports included, and drops an event rather than risk printing it.
- **Spending is capped.** Each Claude attempt runs with a budget (`--max-budget-usd 1`), and the Anthropic workspace has a monthly limit. A full run on a real bug (test, three fixes, replay) cost about $0.30 in Claude usage.

## What I learned building it

- **Show the gate saying no.** A harness that always produces a fix is less trustworthy than one that can say "this can't be proven here". #3577 needs a live SSH session; the honest result is no test at all.
- **Passing checks isn't the end of review.** In every #2521 run, at least one fix passed every check and was still the wrong choice: an error message pointing at the documented config layout as the mistake, a protocol check that would break working configs, a fixture edit that only made a test pass on its own worker.
- **An outside referee catches what your own checks miss.** An earlier draft PR (#6, for #3577) passed flyctl's tests on all three operating systems but failed its lint on two missing blank lines before `return`. The prompts now carry flyctl's lint rules, and PR #8 passes everything.
- **The replay earns its place.** Fixes are judged on the worker that wrote them; only the clean replay of the chosen fix counts as evidence.
- **Comparing diffs across machines is subtle.** Git abbreviates blob hashes based on repository size, so the same change looked different on two workers until diffs used `--full-index` and compared hashes by prefix.
- **Rare paths need tests too.** Choosing a fix again after its replay failed crashed on a unique index until new attempts continued the run's numbering; it surfaced live, and the fix was proven on the same run.

## Limits and next steps

- **Two bug reports is a demonstration, not a benchmark.** One went all the way to a green PR and one was honestly refused. Next: a backlog check that runs the gate over many open bug reports, with a spending cap, and reports how many it could prove.
- **Lint runs only as instructions.** golangci-lint isn't installed on the workers, so Claude follows flyctl's lint rules by hand and runs `gofmt` and `go vet`. Next: golangci-lint in the worker baseline, run with `--fix` on the approved test and each fix before the replay.
- **The baseline is pinned.** The workers are built on one flyctl commit; bugs in newer code need a newer baseline.
- **Bugs that need live Fly infrastructure can't be reproduced.** That's by design: workers have no credentials and almost no network.
- **Feeding CI back in.** When flyctl's CI flags something on a draft PR, the harness could read the annotations and queue a small follow-up attempt.
- **Long-polling.** Through the Sprites address, the dashboard sometimes falls back to long-polling and needs a reload.
- **Issue comments aren't used yet.** Only titles and bodies; comments would come only from maintainers.

## Running it

atavachron runs on Fly.io Sprites: one home Sprite runs the Phoenix app and its SQLite database; two worker Sprites are created from a baseline checkpoint with flyctl checked out at a fixed commit. The home Sprite needs a Sprites token scoped to the workers (a file only its owner can read), and Sprites connectors for Anthropic, the fork's GitHub token and Jev.

```bash
mix deps.get
mix test   # offline, against a fake Sprite client
```

- `scripts/setup_worker.sh <name>` creates a worker Sprite and its baseline checkpoint.
- `scripts/deploy_home.sh` builds the release on the home Sprite and restarts its service.

The service reads `SPRITES_TOKEN_FILE`, `DATABASE_PATH`, `ANTHROPIC_GATEWAY_URL`, `PHX_HOST` and `PORT`.

## More to read

- [NOTES.md](NOTES.md): the build log, day by day, with the measurements, the mistakes and what changed because of them.
- [docs/DESIGN.md](docs/DESIGN.md): the design plan as it was written during the week, and its 75 decisions, each with why and what was rejected.
- [SECURITY.md](SECURITY.md): how to report a problem, what the design promises, the security work it draws on (OWASP, the Rule of Two, the lethal trifecta and more), and the Sprites behaviour reported to Fly.io.
- [llms.txt](llms.txt): a map of this repository for AI assistants.

## License

MIT. See [LICENSE](LICENSE).
