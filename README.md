<div align="center">

# TRUELOOP

### Your agent stops at the rate limit. This one sleeps through it and wakes up where it left off.

An agentic loop OS for [Claude Code](https://claude.com/claude-code) on Windows.
A Planner writes the spec. A Builder builds it. A QA agent **with separate memory** tries to prove it's broken.
It repeats until the evidence says done.

[![selftest](https://github.com/juanquiservin/trueloop/actions/workflows/selftest.yml/badge.svg)](https://github.com/juanquiservin/trueloop/actions/workflows/selftest.yml)
[![tests](https://img.shields.io/badge/tests-47%20passing-3fb950)](#validation)
[![tokens](https://img.shields.io/badge/test%20cost-0%20tokens-3fb950)](#validation)
[![powershell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE)](#install)
[![license](https://img.shields.io/badge/license-BSL%201.1-d29922)](LICENSE)

<img src="assets/hero.svg" alt="Four terminal panes: orchestrator, planner, builder and QA running in parallel" width="100%">

</div>

---

## The problem nobody fixes

You've done this. You ask an AI to build something real. It writes code, tells you it works, and it doesn't.
You paste the error. It apologizes. It "fixes" it. Round eleven, you hit your usage limit and everything evaporates.

The failure isn't the model. It's that **the loop lives inside the model.**

| What breaks | Why | What TRUELOOP does |
|---|---|---|
| Agent forgets everything | Context window is the only memory | State lives in `.trueloop/` on disk |
| Agent grades its own work | Same session, same blind spots | QA runs in a **separate session with fresh memory** |
| Rate limit kills the run | No process survives the model | Loop is a PowerShell process. It **sleeps and resumes** |
| Infinite loops burn money | No cap, no stall detection | Every cap is finite. Two dead rounds and it **stops itself** |
| "It works" with no proof | Vibes | Objective acceptance criteria or it doesn't close |

---

## Install

```powershell
# 1 · audit your machine — changes nothing
pwsh -File scripts\preflight.ps1

# 2 · validate the system — 47 tests, zero tokens, no API calls
pwsh -File scripts\selftest.ps1

# 3 · install
pwsh -File scripts\install.ps1 -ConfigDir "$env:USERPROFILE\.claude"
```

Restart Claude Code. Done.

> **Windows PowerShell 5.1 works too.** Swap `pwsh` for `powershell`. Both are covered in CI.

The installer **backs up your `settings.json` before touching it**, merges additively (never overwrites),
and **refuses to install into a work profile** unless you pass `-Force`.

---

## Use it

```
/trueloop build the booking module with an admin panel
```

It interviews you first, proposes the team, shows you the launch summary, and **waits for your GO**
before opening a single pane.

| Command | What it does |
|---|---|
| `/trueloop <goal>` | Interview, compose team, open panes, run the loop |
| `/trueloop --manual <goal>` | Hands you 3 prompts to paste yourself. Zero scripts. |
| `/trueloop-status` | Phase, iteration, per-agent state, QA verdict, blockers, spend |
| `/trueloop-say <msg>` | Live feedback to the team without interrupting it |
| `/trueloop-council <decision>` | A council of mindsets attacks one hard decision |
| `/trueloop-stop` | Clean stop with a git checkpoint |
| `/trueloop-report` | Final handoff: what shipped, what didn't, how to run it |

---

## How the loop actually turns

```mermaid
flowchart LR
    A["your goal"] --> B["PLANNER<br/>spec + acceptance criteria"]
    B --> C["BUILDER<br/>one task at a time"]
    C --> D{"QA<br/>fresh memory<br/>every iteration"}
    D -->|FAIL| E["findings to disk"]
    E --> F{"new information?"}
    F -->|yes| C
    F -->|"no, twice"| G["STALLED<br/>stop and escalate"]
    D -->|PASS| H["DONE<br/>evidence, not vibes"]

    style A fill:#1f6feb,stroke:#58a6ff,color:#fff
    style D fill:#8b1a1a,stroke:#f85149,color:#fff
    style G fill:#7d4e00,stroke:#d29922,color:#fff
    style H fill:#1a7f37,stroke:#3fb950,color:#fff
```

**The builder is never the judge.** QA starts from a blank context every single iteration, on purpose.
An AI that grades its own homework passes every time.

---

## Five design decisions

<table>
<tr><td width="40" align="center"><b>1</b></td><td>

**The loop lives outside the model.**
It's a PowerShell process, not an agent remembering to iterate. That's the whole trick: **a process can sleep for three hours waiting for a limit reset.** A model can't. Everything else follows from this.

</td></tr>
<tr><td align="center"><b>2</b></td><td>

**Whoever builds is never the judge.**
Builder and QA are different sessions with different memory. The verifier cannot see the builder's reasoning, because sharing it is exactly how you get rubber stamps.

</td></tr>
<tr><td align="center"><b>3</b></td><td>

**State lives on disk.**
`.trueloop/` is the authority; model context is scratch space. Kill any agent mid-iteration. A fresh one reads `HANDOFF.md` and continues without noticing.

</td></tr>
<tr><td align="center"><b>4</b></td><td>

**Every failed iteration must produce new information.**
Same git tree + same QA finding = that wasn't work, that was an expensive rerun. Two of those and the loop halts at `STALLED` instead of burning budget on luck.

</td></tr>
<tr><td align="center"><b>5</b></td><td>

**No cap is infinite.**
12 iterations · $10 · 6 hours · 40 turns per call. All configurable, none unlimited. A loop without a ceiling is a hole in your wallet with a progress bar.

</td></tr>
</table>

---

## The rate-limit circuit breaker

Five different failures. Five different recoveries. Confusing them is the classic mistake:

| Failure | Recovery |
|---|---|
| **Context** limit | Persist to disk, start a fresh agent from `HANDOFF.md` |
| **Account** limit | **Pause at zero tokens** until reset + 2 min buffer |
| **API** error | Exponential backoff, 3 attempts |
| **Network** down | Wait and retry, consuming nothing |
| **Agent** died | Rebuild from disk state |

When it detects an account limit it stops immediately (**zero blind retries**), extracts the reset time
from the message, checkpoints git, writes state, and sleeps with a visible countdown. At the exact hour
it rebuilds the team and resumes the pending task.

If it **can't** read a reset time, it says so and falls back to conservative backoff (20 → 40 → 60 min)
instead of faking precision or hammering the API.

With `-Watchdog task` it registers a Windows Scheduled Task, so the resume survives closing the
terminal or rebooting.

---

## 40 mindsets, 20 installed as subagents

Core (`orchestrator` · `planner` · `builder` · `qa`) plus a full catalog:

| Group | Mindsets |
|---|---|
| **Executive** | ceo · cfo · cto · coo · cmo · chief-of-staff |
| **Product** | product · ux · user-researcher · content · a11y |
| **Engineering** | frontend · backend · database · devops · performance · mobile · data-engineer · ml-engineer · integrations |
| **Risk** | security · privacy · legal · devils-advocate · red-team · cost-guardian |
| **Market** | growth · data-analyst · sales-engineer · customer-success · competitive |
| **Meta** | researcher · docs · learning-curator · historian · simplifier |

They aren't costumes. They're **lenses** — each exists to catch a class of failure the others can't see.
Each ships a full contract: purpose, key questions, red flags, success criteria, stop condition.

The rule that governs them: before spawning any mindset, answer
*"what concrete failure of THIS project will it catch that no other would?"*
No good answer, no spawn. **Three focused agents beat five scattered ones.**

---

## Councils

When the problem is a **decision**, not a task:

```
/trueloop-council should we charge per seat or per usage?
```

3–5 mindsets attack it **in parallel and blind to each other** (independence is what prevents anchoring),
then a synthesis that **does not average**: it names where they agree, where they collide, and why.
The collision is usually the valuable part.

Ends with a clear recommendation, its conditions, and the signal that would invalidate it. Never "it depends."

---

## Anatomy of `.trueloop/`

```
.trueloop/
├── PROJECT.md        the human's ORIGINAL goal · never rewritten
├── SPEC.md           spec + objective acceptance criteria
├── STATE.json        machine state · source of truth
├── TASKS.md          checkboxes · dependencies · closing criteria
├── DECISIONS.md      what was decided, what was rejected, why, when
├── QA.md             findings with evidence and reproduction
├── HANDOFF.md        cold-start brief · the most important file
├── LEARNINGS.md      what happened · why · fix · prevention
├── FEEDBACK.md       <- where /trueloop-say lands
├── USAGE_STATE.json  circuit breaker state
└── RUN_LOG.md        append-only journal
```

Everything is text. Everything is readable and editable by hand. If the loop does something weird you can
see exactly what and why, which is more than most multi-agent systems can say.

---

## Validation

```powershell
pwsh -File scripts\selftest.ps1
```

**47 tests. Zero tokens. Zero API calls. Zero secrets.** They cover what breaks silently: rate-limit
detection in all four formats, atomic state writes, cold recovery, anti-stall hashing, verdict routing,
agent IPC, and that git **never** commits to `main`.

Rate limits are **simulated**. The suite never burns a real account to prove a point — which also means
the breaker's behavior against your provider's exact live message is the one thing only a real run confirms.

CI runs the full suite on every push against **both** Windows PowerShell 5.1 and PowerShell 7.

---

## What TRUELOOP is NOT

- **Not an excuse to run more agents.** If the work is trivial, the skill tells you *"this doesn't need a loop"* and just does it. That's also TRUELOOP.
- **Not a way to stop thinking.** It removes repetitive prompting, not understanding. That's why `/trueloop-report` exists, and why it starts by comparing against your original goal.
- **Not autonomous forever.** Every cap is finite by design.

---

## Requirements

| | |
|---|---|
| OS | Windows 10 / 11 |
| Shell | PowerShell 5.1 or 7+ |
| Required | [Claude Code](https://claude.com/claude-code) on your `PATH` |
| Recommended | `git` (checkpoints and rollback), Windows Terminal (split panes) |

---

## Language note

Docs are English. The agent prompts and mindset library under `agents/`, `references/` and `templates/`
are currently **Spanish** — that's the language they were written and tuned in, and they work as-is
because the model reads both. Translation is tracked as an open task; PRs welcome.

---

## License

**Business Source License 1.1** — source available, not open source.

- **Use it, fork it, learn from it, build your own thing with it.** Free.
- Internal use at your company. Free.
- Selling it, or offering it as a hosted or commercial product: not permitted.
- Converts automatically to **Apache 2.0** on the Change Date in [`LICENSE`](LICENSE).

Want a commercial license? Open an issue or reach out to [@juanquiservin](https://github.com/juanquiservin).

---

<div align="center">

**The human defines intent. The system designs execution.**
**Specialists do the work. Independent agents verify it.**
**State outlives the agents. The loop stops when the evidence says done.**

If this saved you a rate limit, star it.

</div>
