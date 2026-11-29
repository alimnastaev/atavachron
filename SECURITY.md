# Security

atavachron reads bug reports written by the public and runs AI-written code, so it is built to
assume both are hostile. This page says how to report a problem, what the design promises, and the security work it
draws on.

## Reporting a problem

Please use **GitHub's private vulnerability reporting** on this repository ("Security" tab, then
"Report a vulnerability"). Don't open a public issue for anything that could let someone:

- get text from a bug report treated as instructions, or out of its escaped display;
- run code outside a worker's seal, or reach the network from a worker beyond the Sprites API;
- read a credential, or find one in a log, a database row or a pull request;
- make the harness write anywhere except draft PRs in `alimnastaev/flyctl`.

If what you found is in Fly.io's platform rather than in this code, please report it to Fly.io
directly, at <security@fly.io>.

## What the design promises

- **Workers hold no credentials.** The Anthropic key and the fork's GitHub token live in Sprites
  gateway connectors; a worker sees placeholders only.
- **Every worker command is sealed** (private namespaces, every capability dropped, `no_new_privs`,
  the Sprite API socket hidden), and a probe proves it from inside the sandbox before any untrusted
  text arrives.
- **Workers reach only the Sprites API.** The network policy is set and read back after every
  restore, and checked from inside the sandbox before each attempt.
- **Every attempt starts from a clean checkpoint**, and only clean workers take work.
- **Untrusted text is data.** It enters prompts inside a random boundary and is always displayed
  escaped. In PR text, Claude's words sit in a code block, issue references are written as code and
  web addresses are broken up.
- **Writes go to one place:** draft PRs in `alimnastaev/flyctl`, through a connector whose token is
  limited to that repository and whose allow list holds only the paths used. Nothing is posted to
  `superfly/flyctl`.
- **One secret on the home Sprite:** a Sprites token scoped to the worker Sprites, in a file that is
  refused unless only its owner can read it, redacted from every log event.
- **Spending is capped** per attempt and by the Anthropic workspace's monthly limit.

## What the design draws on

Nobody has a filter that reliably stops prompt injection, so atavachron doesn't try to make the
model obey. It limits what an obeying model can reach, keeps every decision in code, and puts a
person in front of anything that matters.

**The Rule of Two, session by session.** An agent session should have at most two of: untrusted
input, access to sensitive systems or data, and the power to change state or talk to the outside.
All three only with a person's approval.

| Session | Untrusted input | Sensitive access | Changes state or talks out | Result |
| --- | --- | --- | --- | --- |
| Claude on a worker (the test, the fixes) | yes: the bug report | no: no credentials, the API socket covered, only public flyctl code | only the Anthropic gateway, with spend caps | two of three, the third narrowed and capped |
| Jev at triage | yes | no | no: yes/no scores, and code acts | one of three |
| Harness code on the home Sprite | stores and shows the text, never runs it | yes: the connectors | yes: restores workers, drafts PRs | two of three |
| Drafting the PR | the diff came from untrusted input | write access to the fork | opens a PR | all three, so a person must click |

**Sources.** Each one maps to a control in this design.

1. [OWASP LLM01:2025 Prompt Injection](https://genai.owasp.org/llmrisk/llm01-prompt-injection/):
   untrusted content marked as such, output checked by deterministic code, least privilege, a
   person's approval, adversarial testing.
2. [OWASP LLM06:2025 Excessive Agency](https://genai.owasp.org/llmrisk/llm062025-excessive-agency/):
   no open-ended tools (Claude runs without web tools); authorization enforced outside the model.
3. [OWASP LLM10:2025 Unbounded Consumption](https://genai.owasp.org/llmrisk/llm102025-unbounded-consumption/):
   "denial of wallet"; a budget per attempt, a workspace spend limit, timeouts, a restricted network.
4. [Meta: Agents Rule of Two](https://ai.meta.com/blog/practical-ai-agent-security/): the session-by-session check above.
5. [Simon Willison: The lethal trifecta](https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/):
   no private data where untrusted content is read.
6. [Chromium: The Rule of 2](https://chromium.googlesource.com/chromium/src/+/main/docs/security/rule-of-2.md):
   reduce privilege, and normalize untrusted input (hidden text is stripped from a bug report
   before any model sees it).
7. [Design Patterns for Securing LLM Agents against Prompt Injections](https://arxiv.org/abs/2506.08837v3):
   control flow in fixed code; models constrained to narrow outputs, such as Jev's yes/no.
8. [GitHub: Risks and mitigations for Copilot cloud agent](https://docs.github.com/en/copilot/concepts/agents/cloud-agent/risks-and-mitigations):
   trusted triggers only, hidden text filtered, a firewall, drafts reviewed by a person.
9. [Anthropic: Securely deploying AI agents](https://code.claude.com/docs/en/agent-sdk/secure-deployment):
   credentials in a proxy outside the agent's boundary (here, the Sprites gateway); network and
   filesystem isolation.
10. [Trail of Bits: Prompt injection engineering against GitHub Copilot](https://blog.trailofbits.com/2025/08/06/prompt-injection-engineering-for-attackers-exploiting-github-copilot/):
    a reasonable-looking diff can hide a backdoor. No check removes that risk; a person reads
    every diff before a PR, and upstreaming stays a separate human step.
11. [Anthropic: Creating and managing workspaces](https://support.claude.com/en/articles/9796807-creating-and-managing-workspaces):
    a monthly spend limit per workspace, the hard cap behind every Claude call.
12. [Sprites: Networking](https://docs.sprites.dev/concepts/networking/): egress allowlists for the workers.

## Sprites behaviour reported to Fly.io

Two Sprites behaviours that this design works around were reported privately to Fly.io's security
team on November 29, 2026, before this repository was made public:

- **A restore brings back the network policy the checkpoint was taken with.** The worker baselines
  were taken before any policy existed, so after every restore the cleaner sets the policy again
  and reads it back; anything but an exact match fails the cleaning, and the worker isn't used.
  Each attempt also checks from inside the sandbox that the policy holds.
- **The exec API's PATH starts with a folder the Sprite's user can write to** (`~/.local/bin`).
  atavachron passes its own PATH without it and calls its tools by absolute path.

Neither is described here as a bug: that's for Fly.io to say.

## After the hackathon

The fork's GitHub token expires on December 24, 2026, and the Sprites token will be revoked by the
same date; after that the live harness stops. The code stays as a reference; running it again needs
new credentials.
