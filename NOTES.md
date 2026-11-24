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
