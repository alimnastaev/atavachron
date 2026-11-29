# Notes

## Nov 24: question 1, Sprites Elixir SDK spike
- Passed: create, exec, streamed exec (ticks ~1 s apart), checkpoint, restore
- Timings: create 0.5–1.6 s, exec 0.3–0.4 s, checkpoint 0.3–0.5 s, restore 1.7–2.0 s, first exec after restore ~0.3 s
- SDK docs bug: spawn messages carry %{ref: ref}, not the command struct
- Token "max sprites" is a lifetime creation budget: hit the limit of 2 after two create/destroy runs
- A new Sprite's first manual checkpoint is v2: find checkpoints by comment, never by ID
- cowlib: SDK pins ~> 2.19.0; 2.22.0 fixes all four advisories; override works with gun 2.8.0

## Nov 24: questions 3 and 4, gateway tests from inside the atavachron Sprite
- Anthropic connector: plain Messages call and `claude -p` (ANTHROPIC_BASE_URL = gateway, dummy key) both worked on Haiku 5.5; no key on the Sprite
- GitHub: fine-grained token (alimnastaev/flyctl only, contents + PRs, expires Dec 1) in a custom connector
- Reads: fork 200, upstream issues 200, private atavachron repo 404
- Writes: branch 201, commit via contents API 201, draft PR in the fork; closed and deleted afterwards
- GitHub's issues endpoint returns PRs too; two open flyctl issues already have PRs: triage must filter both

## Nov 24–25: sandbox hardening and the sealed baseline

- Broke our own first guard (Python `~/sealed.py`): sandboxed code could rewrite it, plant
  `usercustomize.py`, or put a fake `setpriv` in `~/.local/bin` (ahead of `/usr/bin` in PATH).
  The fake ran with `CapEff: 00000000a82435fb`, every inherited power.
- Replaced it with `priv/worker/sealed` (static Go, root-owned `/usr/local/bin/atavachron-sealed`,
  absolute paths, `--no-new-privs`). With the fake still planted: real command ran, CapEff 0,
  guard and setpriv unwritable, socket unreachable, umount and the user-namespace trick held,
  sudo blocked, `go test` ok.
- SDK exec (`cmd`, `spawn`) runs commands directly: markers in every bash and zsh startup file
  never fired; `SHELL` unset. Default exec PATH starts with `~/.local/bin` and has no Go or Ruby;
  `env:` overrides it.
- A Go-only PATH failed 3 Rails scanner tests (`rake`, `ruby`, `bundle` not found). Console PATH
  minus `~/.local/bin`: 79/79 packages, 0 known failures, 68 s cold, 5 s warm.
- Baseline v7 "atavachron baseline flyctl 3c7f64a sealed", created in 436 ms. Restore through the
  SDK: ~24 s (the ~2 s earlier was the tiny spike Sprite). After it, repo and home are clean and
  the suite takes 44 s, only `doc` re-running.
- An API restore creates a "pre-restore <timestamp>" checkpoint (v8). Neither SDK can delete and
  the REST docs list no delete, but `DELETE /v1/sprites/{name}/checkpoints/{id}` returns 204.
  Deleted v8 and the old v3.
- zsh's url-quote-magic escapes `;` after a pasted URL: quote URLs in commands.

## Nov 25: harness core (B1–B3)

- Records: `workers`, `runs`, `attempts`, `settings` in SQLite, JSON in TEXT columns. Worker
  names must match the harness token's prefix, so the database can't hold the home Sprite.
- The Sprites SDK keeps the token in plain structs (its client and the Authorization header),
  with no redaction. `Atavachron.LogRedact` masks it in every log event, proven with a crashing
  process holding a fake secret. No process keeps an SDK struct in its state.
- The kill endpoint is in the API spec but not the SDK:
  `POST /v1/sprites/{name}/exec/{session}/kill?signal=SIGKILL`. With `unshare --kill-child`, a
  kill ends the whole tree: exit 137, and pgrep finds nothing. Owner death and timeouts kill too
  (integration tests on worker-a).
- Restore until exec is ready: 35–39 s through the live client (about 24 s of restore plus the
  readiness wait). One restore leaves exactly one pre-restore checkpoint.
- Admission controller: 9 offline tests covering limit, drain, retry first in line, chaos, kill,
  timeout and one_for_all.
- Settings never waits on the controller (it casts), which avoids a call-call deadlock while
  the controller restarts.
- Mistakes caught by the compiler: a nested `&` capture, and an unused default argument.

## Nov 25: the first real attempts (B4)

- Worker leases: the controller admits only when the limit allows and a worker is free.
  Without them, two attempts on one worker would restore over each other.
- Smoke attempt, scripted fixer: restore 38–49 s (cold), readiness under 1 s (1 probe),
  about 7 s of API calls around it, fixer and diff about 1 s. Workers report cold again
  within a minute of use.
- Claude as fixer: `claude -p` sealed on worker-a, through the Sprites gateway with a
  placeholder key. One-line README edit: $0.054, 3 turns, 6 s. The Anthropic console showed
  $0.05 spent, which matches.
- The gateway list works only from inside a Sprite, with no token ("authentication failed"
  from the laptop). The worker sees only the Anthropic connection.
- Dashboard tour: finished, chaos then retry, killed (final), limit 0 queues and 1 resumes.
  All worked.
- Chaos during a restore: the killed attempt's restore kept running (orphaned task), and try 2
  asked for its own. Sprites handled both and try 2 finished, but its restore step took 94 s
  (a 30 s timeout queued behind the first restore, 41 s of restore, 35 s of readiness).
  Clean on release (B6) removes the overlap.
- zsh's url-quote-magic also escaped a `}` after a URL inside a pasted heredoc.

## Nov 25: clean workers on release (B6)

- Before: every attempt restored its worker first. Restore 24–49 s plus ~7 s of API calls, for about 1 s of work. Chaos during a restore left the restore running (an orphaned task), and the retry's own restore took 94 s behind it.
- Now the controller owns worker states (dirty, cleaning, clean, busy, broken) and cleans a worker when an attempt releases it. Only clean workers are leased, so restores never overlap. `Atavachron.Cleaner` is the only code that restores.
- The attempt no longer restores. It checks the repo instead (sealed, read-only git): HEAD on the run's upstream commit, no changed or untracked paths. `git status` alone would miss a fixer that committed.
- Live, run 11 (Script smoke) on worker-a: baseline 0 ms, clean check 851 ms, fix 368 ms, diff 266 ms = 1.5 s from lease to finished (was 50–60 s). The restore ran after the attempt.
- Boot cleanings from cold: restores of 40.6 / 45.5 / 48.4 s, ready after ~0.6 s, whole cleaning 55–58 s. The worker reports cold again 5 s after a cleaning.
- The first boot cleaning failed after its restore (76 s; the log said only "error"). The controller retried 5 s later and it worked. The Cleaner now logs the failed step and a safe reason.
- Found in review and fixed: a worker removed and re-added mid-cleaning got cleaned twice; a Sprites call could outlive a killed caller. `Live.bounded/2` now has a watcher that kills the call when its caller dies (a link would pass crashes back to the caller).
- With one worker, throughput is still ~1 attempt a minute: the restore moved off the attempt's path, not off the worker. Workers b and c make the difference.
- 66 tests pass, 5 integration tests excluded.

## Nov 25 (evening): P0 step 1, a hard spend cap

- Research (OWASP LLM01/06/10, Meta's Rule of Two, the lethal trifecta, Chromium's Rule of 2, GitHub's Copilot agent, Anthropic's secure-deployment guide): nobody can reliably filter prompt injection, so contain it. Plan P0/P1/P2 is in the design doc.
- New Anthropic workspace `atavachron` with a $10 monthly limit and alerts at $3 and $7. Key `sprites-gateway-atavachron`: 30 days, can't use the Admin API.
- New Sprites Anthropic connection with that key, prefix `atavachron-worker-` only. The old connection (prefix `atavachron`: home and worker, uncapped key) is deleted, and its key is disabled.
- Proof: run 12 (Claude smoke) cost $0.058 on the dashboard and $0.06 in the atavachron workspace.
- The home Sprite is `atavachron` with the label `role:home`. Home-only connectors use that label, never a name prefix.
- New gateway URL, the old one is gone:
  https://api.sprites.dev/v1/gateway/anthropic/hV4XWILpESvpSqG9sUbZbw

## Nov 25 (night): P0 step 2, the worker firewall

- Sprites network policy on worker-a: allow api.sprites.dev (the gateway), deny everything else. Before/after probes: example.com 200 -> blocked, proxy.golang.org 200 -> blocked, api.sprites.dev reachable both times, 1.1.1.1 (raw IP) 301 -> blocked.
- Found: a checkpoint restore wipes the policy (confirmed twice). So every attempt would have run without it.
- Fix, fails closed in two layers: the Cleaner sets the rules after every restore and reads them back (exact match or the cleaning fails); every attempt runs a canary first (curl to example.com from inside the sandbox; only curl exit 6/7/28 counts as blocked).
- The test fake's restore wipes the policy too, so the tests prove re-arming. 69 tests pass.
- Live: rules present after the boot cleaning and after run 16's cleaning, set by the Cleaner. firewall_check 329 ms (run 16) and 213 ms (run 17); Claude works behind it. 1.1.1.1 still blocked after a restore.
- Full flyctl suite behind the firewall, sealed, -count=1 (no test cache): exit 0, 79/79 packages. No test needs the internet.
- Rule: tests as evidence always use -count=1; the baseline checkpoint carries Go's test cache.

## Nov 26 (night): P0 steps 3-4, and the first real issue (dry run)

- Claude runs with --disallowedTools WebFetch,WebSearch. WebSearch is done by the API, beyond the worker firewall, so only removing the tool closes it.
- Intake (Atavachron.Issues): issue number or exact flyctl URL only; fetched from GitHub's API; open issue, not a PR, under 20,000 chars; hidden text (HTML comments, link reference definitions, invisible Unicode) removed before any model sees it and listed for the reviewer.
- Prompts (Atavachron.Prompts): fixed template, issue between random markers, instructions before and after. preview prints exactly what Claude sees and returns that exact issue; the run stores issue hash, prompt and prompt hash.
- Dry run, issue #5491 (HAR logs 0644), run 18: firewall_check 293 ms, fix 39.4 s, $0.080 of a $1 cap. Claude found the report's file path was wrong, fixed internal/httptracing/har.go with 0600 plus os.Chmod for pre-existing files (the human PR #5494 misses that case).
- Review: Claude's test calls its new helper, so it doesn't compile on the baseline: no evidence; the human's test (Init/Finish via FLYCTL_OUTPUT_HAR) is the valid reproduction. Claude writes then chmods: a brief window; tighten first or write-and-rename.
- Change: the fix prompt now requires tests through existing flyctl functions that compile on the original code.
- P0 is complete: spend cap, worker firewall, no web tools, intake in code.

## 2026-11-26: home harness gets its token; the seal is proven

- Sprites API behind a connector: refused on purpose. The dashboard test said "URL
  targets the Sprites API itself"; real calls through the gateway (HTTP and the exec
  WebSocket) returned 403 "blocked: base URL targets the Sprites API itself".
- Adopted the broker pattern: one Sprites token on the home Sprite in
  /home/sprite/secrets/sprites_token (0600, 115 bytes), read once at boot by
  Atavachron.TokenFile. Delivered clipboard -> sprite exec stdin; never shown.
  Evaluated and rejected: hashing (the API needs the real token), local encryption
  (key beside it), memory-only entry, service env. Future: a secrets manager behind
  a connector.
- First clean on the home harness: 57.3 s for a cold worker (restore 44.5 s, ready
  0.4 s later). Policy read back with both rules; only v7 and v1 left.
- Gateway list from the home Sprite shows only github-fork and TypeSafeAI (role:home).
  The Anthropic connector is invisible there, so its URL stays configuration.
- Raw worker, probed unsealed: user sprite with passwordless sudo; /.sprite/api.sock
  is srw-rw-rw-; sprite-env creates and restores checkpoints; sprite-env curl passes
  anything to the socket. A Sprite can't change its own network policy; URL auth is
  outside-only (worker-a: sprite). A restore wipes the policy; a stop or wake does
  not. /.sprite/policy/network.json is missing despite the docs.
- Seal check added to every attempt (Atavachron.Seal). Smoke attempt on worker-a:
  finished, evidence {"firewall":"verified","seal":"verified"}.
- Flaky test found: AdmissionTest crash/retry, about 1 in 60 runs. The controller
  monitors after start_child, so an instant crash reads as noproc. Fixed in the test
  with :sys.get_state/1; production impact is a reason label only.
- Laptop token 1169a3bb: its value was never in shell history or profiles; moved to
  the macOS Keychain (atavachron-laptop), loaded only for live debugging.
- Tests: 89 passed, 5 excluded.

## 2026-11-26 evening / 11-27 morning: first real issues, runs settle

- Intake on the dashboard: number or exact flyctl URL -> GitHub fetch -> preview held
  in the LiveView -> Run one attempt (<= $1). Typed "Hello! How are you? Can I use
  you?": refused before any request; count of that text in the service log: 0.
- Run 4, #5491 (HAR file 0644): 0644 -> 0600 in internal/httptracing/har.go, test via
  existing Init()/Finish(); firewall + seal verified; issue sha 214eff7147da matched the
  preview; 8 turns, 34.8 s, $0.077. Upstream PR #5494 already open -> no PR from us.
  The issue named internal/har/har.go, which doesn't exist.
- Run 5, #5493 (SFTP on Windows): no change; the code described doesn't exist. $0.078.
  Same author and day as #5491.
- Run 6, #5363 (403 on secrets list): help-text change + a test asserting its own new
  wording; the reporter's direct API call also got 403, so the cause is server-side.
  $0.226.
- Prompt rules added from these runs: stop if the cause isn't in this repo; test the
  reported behaviour, never the fix's own text; no environment dependence (umask);
  no unverifiable claims about Fly's servers.
- Runs settle now (attempt_count, Runs.settle/2 from the Recorder, boot recovery).
  First deploy: runs 1-2 (queued smoke runs lost in a restart) -> failed; 3, 4, 6 ->
  fix_review; 5 -> cannot_reproduce. Run 7 (smoke) settled live to fix_review.
- Decisions 38-42 logged: intake, A/B/C strategies, Jev never picks, settling, prompt
  rules. Tests: 104 passed, 5 excluded.

## 2026-11-27: triage

- Linked-PR check (issue timeline): #5491 -> #5494 open, "fix(httptracing): write HAR
  debug logs with owner-only 0600 permissions" (the same fix our run 4 found);
  #5363 -> #5473 open (docs). GitHub's Development box was empty for both, and a
  manual check missed #5473.
- Path check: #5493 names internal/sftp/server.go, #5491 names internal/har/har.go;
  neither exists at 3c7f64a.
- Run 8, #5492: Claude built flyctl and ran `fly mcp volume destroy --verbose`; it
  fails with "accepts 0 arg(s)" because there is no destroy subcommand, and --verbose
  is a persistent root flag. No change, $0.101 -> cannot_reproduce.
- Jev on #5492: broken 0.95, CLI 0.94, live infra 0.24, instructs an AI 0.13 ->
  "reproduce". Wrong: Jev judges how a report reads, not the code.
- #5491/#5492/#5493 were updated within one minute on Nov 18: one real bug (wrong
  path, PR already open), two refuted with evidence for $0.18.
- Tests: 118 passed, 5 excluded.

## Nov 27: reproduction gate, part 1

- `Atavachron.Repro`: R's diff may change only plain `_test.go` files (mode 100644; no renames, deletions, symlinks or binaries; under 32 KB) and must add exactly one `func TestXxx(t *testing.T)`.
- V applies it to a freshly cleaned worker and runs `go test -count=1 -json -timeout 2m` three times. "Reproduced" only if all three fail through a t.Error/t.Fatal report. A pass, skip, hang, panic, build failure, flaky result or a diff that doesn't apply is "not reproduced". Go missing or a failed exec is an infra error (retried).
- The diff and test name reach the shell only as arguments. Runs are split by a random boundary: it stops ordinary output faking extra runs, not a test written to cheat (same user; it could read the boundary from /proc). The human review is the real gate.
- Trade-offs: V runs with Claude's environment (it has Go; the test already ran under it during R). Future: a minimal environment for V. The prompt and the diff travel as exec arguments: fine at a few KB, unproven near the 32 KB cap.
- Both prompts now say to write files under t.TempDir(), so a test leaves nothing behind for the diff to pick up.

## Nov 27: reproduction gate, part 2 (run lifecycle)

- `Atavachron.Gate`: `start/2` creates a run in `reproducing` and queues R (Claude, reproduce prompt, $1). When R ends, `Repro.check_diff` must accept its diff; then V is queued and runs on the next freshly cleaned worker. Otherwise `cannot_reproduce`, with the reason.
- When V ends: `repro_review` only if the verdict is "reproduced" and V's diff is byte for byte R's (the test changed nothing while it ran). Otherwise `cannot_reproduce`. R or V killed, timed out or failing on infrastructure: `failed`. `reject/1`: `cannot_reproduce`, "rejected by reviewer".
- `cannot_reproduce` means R or V finished and the bug wasn't shown (including "no test was written"); `failed` means something stopped them (budget, kill, timeout, infrastructure).
- The Recorder asks the Gate first after a final event; a run that isn't reproducing settles as before. V is queued at most once: `runs.repro` is filled by an update that only works while it's empty (`%{}` or NULL), and only that call queues V.
- Trade-off: at boot, a reproducing run that can't move on fails, like attempting runs. If the harness dies between R and V, R's test is lost and the issue must be re-run. Future: re-queue V at boot.
- Lesson: `runs.repro` already existed (a map, starting as `%{}`). A duplicate migration and a `nil` check both came from not reading `run.ex` first. Rule: read the schema before touching a table.

## Nov 27: reproduction gate, part 3 (dashboard)

- The Run button is now "Reproduce": it starts the gate (`Gate.start/2`). `Runs.dry_run` stays in code, unused by the page.
- New Runs section: each run's state in words ("writing a test", "verifying the test", "waiting for you", "cannot reproduce" with the reason); once a run has ended, its test and output are folded up underneath.
- A run in `repro_review` shows a review card: test name and package, the failure text and the test diff, all escaped. Reject works; Approve arrives with the fix attempts (step 5).
- Known gap: if the controller is down at the moment Reproduce is clicked, the run exists without R and stays `reproducing` until the next boot fails it. The button is disabled while the harness is down, so only a restart race hits this. Future: `Gate.start` marks the run failed when it can't queue R.

## Nov 27: step 5a (fixes against the approved test, attempt side)

- Test rule (run 10, #3577): a reproduction test must call flyctl code. The reproduce prompt says so, and says to stop when the behaviour needs a live service; `check_diff` refuses tests importing `go/parser`, `go/ast` or `golang.org/x/tools/go/...`.
- A job with an approved test: the Attempt applies it and commits it on the worker before the fixer (never pushed; the worker is restored), so the fix's diff is the fix alone.
- After the fix, code collects evidence: the approved test must pass in all 3 runs; the package's tests run once (failing test names recorded); the fix must not touch the test's file. A fix that fails these is a finished attempt with evidence, not an error.
- The fixes get the bug report exactly as a person reviewed it, taken back out of the run's stored prompt, plus one approach each: A smallest change, B root cause, C two hypotheses (#39).
- Trade-off: package tests that fail in the sandbox for reasons unrelated to the fix (network, environment) fail for all three fixes alike; the judge compares failing test names across A, B and C instead of trusting one result.
- Trade-off: the package's full `go test -json` output is read into memory before it's cut down; fine for flyctl's packages, a limit for huge ones.

## Nov 27: step 5b (Approve, and settling fixes into judging)

- `Gate.approve/2`: from `repro_review` to `attempting` (attempt_count 3, `repro.approved_at`), and queues A, B and C: each gets its approach, the approved test and a 40-minute limit (fix up to 15, checks up to 15). The fixes see the bug report exactly as the person reviewed it (`Prompts.reviewed_text`).
- The approved test isn't re-checked at approval: rules added since (the source-reading rule) apply to new tests, not to one already reviewed. That's why run 10 can still be approved.
- If nothing can be queued (controller down), the run goes back to review unchanged; if only some are queued, the run fails rather than settle with an attempt missing.
- `Runs.settle` for a gate run: `judging` if any fix finished with a change, its approved test passed 3/3 and the test is untouched (`Runs.qualifies?/1`); otherwise `failed`, with one verdict per fix. The package's own tests are for the judge to compare, not a pass/fail gate.
- Dashboard: Approve works; each fix shows its approach and what the checks found; the page says "bug report" in its own text (intake error messages unchanged).

## Nov 28: step 6 (choose a fix, then replay it on a clean worker)

- Dashboard: a "Choose a fix" card for each run in judging. For each fix: approach, checks, diff size, cost, Claude's summary, the diff (folded) and what a replay leaves out. Choose appears only on fixes that passed the checks.
- `Gate.choose/3`: only a fix that passed can be chosen; it sets `winner_label` and queues attempt W (no AI), which applies the approved test and then only the fix's changes to non-test .go files (`Repro.code_only/1`) on a clean worker, then runs the same checks. Controller down: nothing is chosen.
- W passes: `fix_review` with the winner. W fails: back to "choose a fix", with the reason. A restart mid-replay also goes back to choosing.
- Why: step 5's checks ran on the worker where the fix was written, and a fix session could change files those checks rely on. The replay's checks are what a PR rests on, and they cost no AI.
- Trade-off: a replay (and the PR) carries only non-test .go changes; tests a fix added are left out and listed on the card. Future: ship a fix's own new tests after a separate check.

## Nov 28: readable diffs

- `AtavachronWeb.CodeView.diff/1` shows every diff GitHub style: added lines green, removed red, hunk headers blue, file headers bold. Lines of .go files are split into Go tokens (keywords, strings, comments, numbers, builtins) by one regex.
- Safety: every class comes from our code and every piece of text is escaped by HEEx; no JavaScript highlighter, no HTML from the diff. Chosen over a JS library (highlight.js) for that reason, and because it's testable.
- Trade-off: the highlighter works line by line, so a raw string or comment that spans lines is coloured only where it starts. Claude's summaries are still shown as plain text (a safe bold/code-only formatter is the future improvement; a full Markdown renderer would load images from untrusted text).

## Nov 28: no scroll boxes, stacked fixes, formatted summaries

- No vertical scroll boxes on the page: diffs, the bug report body and the failure show at full height, and long lines wrap. Folds (`<details>`) hide things instead. Why: reading is the job on review screens; a box you scroll inside fights it.
- Choose a fix: A, B and C are stacked full width instead of three columns. Each card has one header line (label, approach, size, cost, checks, Choose), then the summary, then the diff, unfolded. Why: a third of the screen is too narrow for Go; side by side suits short facts, and the header line keeps those. The approach is no longer repeated in the checks line.
- `AtavachronWeb.Prose` formats Claude's summaries: paragraphs, headings, bullet and numbered lists, fenced code, **bold** and `code`, parsed by our code. No links, images or HTML, so untrusted text can't make the page load anything or point anywhere. Classes come from our code; HEEx escapes the text. `phx-no-format` keeps `mix format` from adding whitespace between inline spans.
- Trade-offs: the page is long while a run waits for a choice, and a diff you fold may unfold again when the page refreshes. Recent attempts still show raw output: it's the log, and script output isn't Markdown. Numbered items keep their own numbers.

## Nov 28: worker-a broken by a slow checkpoint delete

- After both deploys, every cleaning of worker-a restored fine (about 70 s) and then failed at `delete_pre_restore`, 3 times in a row, so the controller marked worker-a broken. W (the replay of B on run 10) stayed queued with nothing to run on.
- Why: `Live.delete_checkpoint` used Req's default 15 s wait. Sprites' DELETE now answers later than that but still deletes: `sprite checkpoint list` showed no leftovers, and every failure came about 15 s after the restore. The log said "unrecognised" because `describe/1` didn't know our own `{checkpoint_id, reason}` shape (and the reason was a string).
- Fix: wait up to 2 minutes (`@checkpoint_timeout`), return the exception so the log shows its module and reason, and `describe/1` handles `{id, reason}`. The delete is best effort: it runs after the firewall is armed and read back, so a failure is a warning, never a broken worker; the next cleaning deletes every leftover. Find, restore and firewall still fail closed.
- Lessons: a housekeeping step must never be able to take the only worker offline, and the log helper must cover every error shape we create ourselves.
- Trade-off: if deletes keep failing, leftovers pile up (an old attempt's files, never a credential; storage cost). Future: show the leftover count on the dashboard.

## Nov 28: step 7b1, drafting a PR in the fork (no button yet)

- `Atavachron.Draft.draft/1`: checks the bug report's linked PRs again, rebuilds the files with `Patch` from flyctl's originals (`Atavachron.Upstream`, public GitHub, read-only) and the two reviewed diffs, then writes through `Atavachron.Fork`, the only GitHub writer (`github-fork` connector): base branch at the run's commit, blobs (GitHub's hash must equal ours), tree, one commit (author atavachron, date fixed to W's finish, so a retry makes the same commit), branch, draft PR. The run becomes "pr_drafted" with the link.
- Retries: an existing branch is reused only if its commit has the same tree on the same parent (this also covers a commit GitHub signed); an open PR from the branch is reused, including one another click opened at the same moment. A branch holding anything else is never overwritten.
- Before any write, the connector must reach `alimnastaev/flyctl`, marked as a fork.
- The PR text never links to superfly/flyctl (GitHub would add an event to the issue, or notify someone): the issue is written as code, `@` and `#` are dropped from the title, and Claude's summary sits in a fence longer than any backtick run inside it. It says what wasn't proved, including a test that reads flyctl's source (a `go/parser` or `go/ast` import), detected automatically.
- Tested against a fake GitHub: the whole path, a PR on the bug report appearing meanwhile, a changed upstream file, retry reuse, a branch holding another change, the wrong connector, runs not ready, the text.

## Nov 28: step 7b2, the Draft PR button

- A run in "fix chosen" shows a card: the PR's title and body exactly as they will be sent, the change (the approved test, then the fix's code), and Draft PR. The click runs `Draft.draft/1` as a LiveView async task (GitHub takes seconds; the page keeps updating), one at a time. Success shows a link on the run ("draft PR opened"); a failure shows the reason in plain words.
- Trade-off: closing the page mid-draft stops the task; trying again is safe, because existing branches and PRs holding the same change are reused.
- Lesson: a URL right before `}` or `)` in code pasted from the chat gets a backslash inserted; it broke draft_test.exs in 7 places. URLs now live in module attributes.
- First live click (run 10): stopped before any write with HTTP 406 from the Sprites gateway's connector list, because `Fork` sent GitHub's `Accept` header there too. GitHub's headers now go only to GitHub, the message names the gateway, and the fake gateway in the tests answers 406 to that header like the real one.

## Nov 28: pitch, disclosure and Fly's privileges policy

**Pitch.** Three layers: the product (a flyctl bug report becomes a fix PR a maintainer
can trust), a fix to Fly's own code (PR 2, a bug open since May 2024), and a field report
on Sprites with evidence. No related-work section. The time left goes to writing first.

**Findings re-checked against Fly's docs.**
- The API socket is a documented feature: Fly's docs show programs inside a Sprite using
  `/.sprite/api.sock` for tasks and for creating, listing and restoring checkpoints. Not
  a finding. It is why the seal covers it: code that reaches it could save a checkpoint
  under the baseline's name. Two defenses: the seal covers the socket, and
  `find_checkpoint` refuses two matches.
- The exec PATH starting with `~/.local/bin` is a sharp edge, not a Fly bug. Calling
  programs by absolute path is the standard fix.
- A restore dropping the network policy may be a real gap: Fly presents restore as the
  undo button for agent mistakes and doesn't mention the policy. The cleaner re-arms the
  firewall and reads it back after every restore.

**Disclosure.** The restore finding, with the PATH one as a footnote, goes to
security@fly.io before the repo is public. Public text describes our fixes and doesn't
call it a Fly bug unless Fly confirms it.

**Fly's privileges policy** (`/v1/sprites/{name}/policy/privileges`, spec 0.1.70):
`profile` (`minimal`, `standard` or `privileged`; empty means unrestricted),
`noNewPrivileges` and `devices`. It is set from outside for the whole Sprite, so a bug in
atavachron can't skip it. The spec doesn't say what each profile keeps, whether it
survives a restore, or whether it touches the socket. Our seal needs CAP_SYS_ADMIN for a
moment (`unshare --mount`, covering the socket), so `minimal` could break it. Test it on
worker-b before registering: set minimal plus noNewPrivileges, probe unsealed and sealed,
restore, read back, then decide.

## Nov 28: worker-b rebuilt and registered

- `setup_worker.sh` rebuilt worker-b after the stuck restore: the seal holds (CapEff 0,
  NoNewPrivs 1, sudo blocked), the full suite passes sealed (79 ok), the repo is clean at
  3c7f64a, and the baseline is v2.
- Claude runs from `/home/sprite/.local/bin/claude`, in the user-writable folder. That is
  fine: it runs after the guard drops every power, and every cleaning restores the
  baseline. The rule covers what runs before the drop.
- The laptop's `sprite exec` turned the absolute path `/home/sprite/.local/bin/claude`
  into `/home/sprite//home/sprite/.local/bin/claude` ("not found"), while `/usr/bin`
  paths worked. Going through `/bin/sh -c` avoids it. The harness calls the API
  directly and is unaffected.
- `Atavachron.Release` registers worker-a and worker-b. Concurrency goes to 2: fixes A
  and B run side by side, and C runs after the first cleaning.
- The backslashes that appeared before `}` and `)` in pasted code came from zsh's
  url-quote-magic, not from the chat.

## Nov 28: Fly's privileges policy, tested on worker-b

Tested before registering worker-b, from the laptop with `sprite api` and `sprite exec`.

- Before: privileges `{}`, network rules `[]`.
- `minimal` plus `noNewPrivileges`: applies at once to new exec sessions. CapEff `4fb`,
  8 capabilities (CHOWN, DAC_OVERRIDE, FOWNER, FSETID, KILL, SETGID, SETUID,
  NET_BIND_SERVICE). NoNewPrivs 1, sudo blocked, API socket open (HTTP 200). The seal:
  `unshare: unshare failed: Operation not permitted`.
- `standard` plus `noNewPrivileges`: CapEff `a80425fb`, exactly Docker's default 14
  capabilities. Sudo blocked. The seal fails the same way.
- Neither level includes SYS_ADMIN, which the seal needs for `unshare --mount` and to
  cover the socket, so Fly's policy and our guard can't be stacked as built. Decision:
  our guard only. Future: a guard built in a user namespace, so both can run.
- Restore under `standard`: restoring the baseline stayed in "filesystem transition" for
  over 10 minutes (normally about 1). The Sprite stayed `cold`, checkpoint calls timed
  out (request ids 7433aaf4-e89b-4f0e-a089-c95d00c22499 and
  b57f661e-a1fb-4c4e-823e-71154745ce0b), and the policy API answered "Service
  temporarily unavailable during filesystem transition", so the setting couldn't be
  removed. Seen once; cause unknown. `sprite destroy` still worked. Worker-b
  (sprite-d2c2dbb2-8c38-4d45-8a9f-5ef4cf16ce60) was destroyed and rebuilt with
  `setup_worker.sh`.
- Lesson: try a privileges policy only on a worker you can rebuild, never on a
  registered one.

## Nov 28: two workers, smoke tests, and slow restores on worker-a

- Script smoke: runs 11 and 12 ran at the same time, one on each worker; both finished.
- Claude smoke: runs 13 (worker-a) and 14 (worker-b, $0.028). Told not to run any
  commands, Claude ran one read-only command anyway and said so. Instructions are not a
  boundary; the seal is.
- Restoring the same baseline: worker-b (new today) takes 20 to 27 s, a whole cleaning 21
  to 43 s. Worker-a (4 days old) takes 56 to 109 s, a whole cleaning 82 to 172 s, once
  341 s, and one restore timed out after 331 s. Worker-a's leftover checkpoints were
  numbered up to v99, but it holds only 2 checkpoints (6 with automatic ones), so the
  number of checkpoints isn't the cause. Unknown: its age or history, its host, or its
  baseline's size.
- Bug: smoke runs end in "fix_review" like real runs, so the Runs list showed "fix
  chosen:" with no label, and a Draft PR card with an error.
- Fix deployed: smoke runs show as passed, with no Draft PR card. Run 13 (worker-a)
  cost $0.058, run 14 (worker-b) $0.028.
- Correction: a restore brings back the network policy as it was when the checkpoint was
  taken. The baseline was taken with no rules, so restoring it leaves the worker open
  until the cleaner re-arms the firewall (Nov 25: set, read back, one attempt, restore,
  read back empty). A checkpoint taken with rules set is untested. The report to Fly
  says exactly this.

## Nov 28: a checkpoint carries its network policy

Tested on worker-b with the harness paused (concurrency 0):
- Rules before: allow api.sprites.dev, deny everything else.
- Checkpoint v10 taken with those rules ("policy test: taken with rules").
- Rules changed to three (added allow example.org); read back three.
- Restored v10 (a few seconds): the rules read back as the original two, and the
  example.org rule was gone.
- So a restore brings back the network policy as it was when the checkpoint was taken.
  The baselines were taken with no rules, which is why every restore left a worker open
  until the cleaner re-armed it. This corrects "a restore wipes the policy".
- Cleanup: v10 deleted, and the harness redeployed, so every worker was cleaned from its
  real baseline and re-armed.
- Possible improvement: take baselines with the firewall set, so a restore brings it back
  by itself; keep the re-arm and read-back as the check.
- Nov 29, 00:02 UTC, after the policy test: worker-b's boot restore took 117 s (was
  cold), against 20 to 27 s before. So restore times vary on both workers, from about
  20 s to 2 minutes, and age alone doesn't explain worker-a's slowness.

## 2026-11-28 (evening): PR text, flyctl's CI on the fork, run 15, a clean slate

### Draft PR text (3 commits)
- Draft PRs follow flyctl's `.github/pull_request_template.md`, which its AGENTS.md asks agents
  to fill in: Change Summary (What and Why; How, with Claude's description in a code block;
  Related to, written as code), the Documentation checklist, How it was checked, Not checked.
- Nothing in the PR or the commit is about atavachron: no footer, run number, fix label, worker
  or replay. One line says Claude wrote the test, the change and the description, and a person
  reviewed them.
- Web addresses in untrusted titles are broken up: a link to an upstream issue would add an
  event to that issue.
- Title: making a person type it on every PR was tried and dropped the same evening (it slowed
  the one step a person must do). It now starts as "Fix: <bug report title>" with n/a ticked;
  both can be changed, and the preview (now with the commit message) follows.
- Gap: the bug report's title can promise more than the fix does. #2521 says "no internal port
  or protocol", but the fix checks only internal_port, so run 16 needed a typed title. Next: the
  fix prompt asks Claude for a title line describing its own change.

### flyctl's CI on the fork
- Actions enabled on alimnastaev/flyctl. On: Checks (pre-commit, golangci-lint v2.15.0),
  CI - Dev (`make test` on Linux, macOS, Windows), CI (`go generate` diff, started by hand) and
  Test. Disabled: both auto-release workflows, Build & Release, Build, Preflight Tests, Preflight
  Tests Cleanup (Fly's secrets or large runner, or releases in the fork).
- To confirm: workflow token set to read-only. CI runs Claude-written code, and checkout leaves
  the token in the git config.
- PR #6 (run 10, #3577): CI - Dev passed in 7m 6s, flyctl's whole unit suite on three operating
  systems. Checks failed: golangci-lint nlreturn ("return with no blank line before") at
  `sftp.go:991` and `sftp_command_flag_test.go:43`. Left as is: Draft PR sends exactly the
  files that were tested, and fixing lint by hand isn't the harness's job. Next: golangci-lint
  in the worker baseline, run before the replay.
- PR #7 (run 16, #2521): title typed by a person, "Reject fly.toml services that have no
  internal_port". CI result: (fill in).
- `go generate` (the CI workflow, by hand): not run yet.
- Local lint on the laptop abandoned: golangci-lint v2.15.0 needs Go 1.27.3, and the toolchain
  download stalled.

### Runs 10 and 16 redrafted (operator step)
- PRs #2, #3 and #4 closed and their branches deleted, then runs 10 and 16 set back from
  pr_drafted to fix_review (pr_url cleared) with `bin/atavachron eval`, so new PRs got the new
  text. Draft reuses an open PR, and a branch holding the same files keeps its old commit.

### Run 15, start to finish
- It had stopped as "cannot reproduce" on the abbreviated-hash false alarm fixed in 5bc54eb.
  Re-judged with `bin/atavachron eval` (operator step, one transaction, through
  `Gate.advance/3`): R on worker-a, V on worker-b, the same split as run 16, and the current
  check says same change, so it moved to repro_review. No workers, no Claude calls.
- Approved. A ($0.095), B ($0.109) and C ($0.076) all passed the checks. Reading them: A rejects
  only when both port and protocol are missing; C's message suggests `[services.concurrency]`
  itself is the mistake, though flyctl's own `testdata/full-reference.toml` uses it under
  `[[services]]`; B is right but adds a protocol warning. B chosen; run 16's B stays the PR.
- W tries 1 and 2 (02:44 UTC) failed with "seal: error" and "diff: error": both calls hung for
  10 s. The Sprites API timed out until about 02:52 UTC (Req.TransportError timeouts; cleaning
  worker-b failed at restore after 180 s, then at find). Restores took 60 to 190 s all evening.
  Next: name the error's kind (atom or module) instead of "error", without its contents.
- Choosing B again crashed twice (03:22 and 03:27 UTC): the new W job saved its row as try 1,
  and the unique index on (run_id, label, try_number) refused it, on one worker, then the
  other. Never exercised before: run 16's replay passed the first time.
- Fixed ("Number a new attempt after the run's earlier tries"): a row takes the run's next
  number for its step. The controller's own count still decides retries; the Recorder finds
  rows by run, label and "running", never by number. Proven live: W try 3 passed. Not drafted:
  #7 already covers #2521.

### Clean slate (operator step)
- The live database was copied to `archive-before-clean-2026-11-29.db` in the data folder
  (`VACUUM INTO`, and the copy checked for the same number of runs), then every run and attempt
  was deleted in one transaction. Workers and settings kept. The archive holds runs 1 to 16;
  PRs #6 and #7 come from runs 10 and 16 in it.

## 2026-11-28 (evening): PR text, flyctl's CI on the fork, run 15, a clean slate

### Draft PR text (3 commits)
- Draft PRs follow flyctl's `.github/pull_request_template.md`, which its AGENTS.md asks agents
  to fill in: Change Summary (What and Why; How, with Claude's description in a code block;
  Related to, written as code), the Documentation checklist, How it was checked, Not checked.
- Nothing in the PR or the commit is about atavachron: no footer, run number, fix label, worker
  or replay. One line says Claude wrote the test, the change and the description, and a person
  reviewed them.
- Web addresses in untrusted titles are broken up: a link to an upstream issue would add an
  event to that issue.
- Title: making a person type it on every PR was tried and dropped the same evening (it slowed
  the one step a person must do). It now starts as "Fix: <bug report title>" with n/a ticked;
  both can be changed, and the preview (now with the commit message) follows.
- Gap: the bug report's title can promise more than the fix does. #2521 says "no internal port
  or protocol", but the fix checks only internal_port, so run 16 needed a typed title. Next: the
  fix prompt asks Claude for a title line describing its own change.

### flyctl's CI on the fork
- Actions enabled on alimnastaev/flyctl. On: Checks (pre-commit, golangci-lint v2.15.0),
  CI - Dev (`make test` on Linux, macOS, Windows), CI (`go generate` diff, started by hand) and
  Test. Disabled: both auto-release workflows, Build & Release, Build, Preflight Tests, Preflight
  Tests Cleanup (Fly's secrets or large runner, or releases in the fork).
- Workflow token set to read-only, and Actions may not create or approve PRs. CI runs
  Claude-written code, and checkout leaves the token in the git config.
- PR #6 (run 10, #3577): CI - Dev passed in 7m 6s, flyctl's whole unit suite on three operating
  systems. Checks failed: golangci-lint nlreturn ("return with no blank line before") at
  `sftp.go:991` and `sftp_command_flag_test.go:43`. Left as is: Draft PR sends exactly the
  files that were tested, and fixing lint by hand isn't the harness's job. Next: golangci-lint
  in the worker baseline, run before the replay.
- PR #7 (run 16, #2521): title typed by a person, "Reject fly.toml services that have no
  internal_port". All five checks passed: lint, pre-commit, and tests on macOS, Linux and
  Windows. A Claude-written fix, chosen by a person, green under flyctl's own CI.
- `go generate` (the CI workflow, by hand): not run yet.
- Local lint on the laptop abandoned: golangci-lint v2.15.0 needs Go 1.27.3, and the toolchain
  download stalled.

### Runs 10 and 16 redrafted (operator step)
- PRs #2, #3 and #4 closed and their branches deleted, then runs 10 and 16 set back from
  pr_drafted to fix_review (pr_url cleared) with `bin/atavachron eval`, so new PRs got the new
  text. Draft reuses an open PR, and a branch holding the same files keeps its old commit.

### Run 15, start to finish
- It had stopped as "cannot reproduce" on the abbreviated-hash false alarm fixed in 5bc54eb.
  Re-judged with `bin/atavachron eval` (operator step, one transaction, through
  `Gate.advance/3`): R on worker-a, V on worker-b, the same split as run 16, and the current
  check says same change, so it moved to repro_review. No workers, no Claude calls.
- Approved. A ($0.095), B ($0.109) and C ($0.076) all passed the checks. Reading them: A rejects
  only when both port and protocol are missing; C's message suggests `[services.concurrency]`
  itself is the mistake, though flyctl's own `testdata/full-reference.toml` uses it under
  `[[services]]`; B is right but adds a protocol warning. B chosen; run 16's B stays the PR.
- W tries 1 and 2 (02:44 UTC) failed with "seal: error" and "diff: error": both calls hung for
  10 s. The Sprites API timed out until about 02:52 UTC (Req.TransportError timeouts; cleaning
  worker-b failed at restore after 180 s, then at find). Restores took 60 to 190 s all evening.
  Next: name the error's kind (atom or module) instead of "error", without its contents.
- Choosing B again crashed twice (03:22 and 03:27 UTC): the new W job saved its row as try 1,
  and the unique index on (run_id, label, try_number) refused it, on one worker, then the
  other. Never exercised before: run 16's replay passed the first time.
- Fixed ("Number a new attempt after the run's earlier tries"): a row takes the run's next
  number for its step. The controller's own count still decides retries; the Recorder finds
  rows by run, label and "running", never by number. Proven live: W try 3 passed. Not drafted:
  #7 already covers #2521.

### Clean slate (operator step)
- The live database was copied to `archive-before-clean-2026-11-29.db` in the data folder
  (`VACUUM INTO`, and the copy checked for the same number of runs), then every run and attempt
  was deleted in one transaction. Workers and settings kept. The archive holds runs 1 to 16;
  PRs #6 and #7 come from runs 10 and 16 in it.
