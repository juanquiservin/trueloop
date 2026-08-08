# Contributing to TRUELOOP

## Before anything

```powershell
pwsh -File scripts\selftest.ps1
```

47 tests, zero tokens, zero API calls. If they don't pass on `main` for you, that's the
bug worth reporting, and everything else can wait.

## The one rule

**Every change must keep the selftest green on both interpreters.** CI runs the suite on
Windows PowerShell 5.1 and PowerShell 7 for every push and PR. A red run is not a
formality; those tests cover the things that fail silently.

If your change adds behavior that could break silently, it needs a test in
`scripts/selftest.ps1`. "Silently" means: the loop keeps running and looks fine while
doing the wrong thing. That's the entire category the suite exists for.

## Encoding, and why it matters here

Scripts are **UTF-8 with BOM**. This is not cosmetic. Windows PowerShell 5.1 decodes
`.ps1` files with the ANSI codepage, which turns an em dash into a character sequence
ending in `U+201D`. PowerShell treats that as a string delimiter, opens a string that
never closes, and reports a misleading `MissingEndCurlyBrace` on a line that is fine.

If your editor strips the BOM, 5.1 users get a syntax error on a file you never touched.

Markdown files are UTF-8 without BOM.

## Design principles a PR should not violate

These are the load-bearing decisions. A PR that breaks one needs to argue why in the
description, not just pass tests.

1. **The loop lives outside the model.** It's a process. That's what lets it sleep through
   a rate limit. Don't move loop control into a prompt.
2. **Whoever builds is never the judge.** Builder and QA stay in separate sessions with
   separate memory. Don't let the verifier see the builder's reasoning.
3. **State lives on disk.** `.trueloop/` is the authority. If a fresh agent can't resume
   from the files alone, the state is written wrong.
4. **Every failed iteration must produce new information.** No blind retries.
5. **No cap is infinite.** Don't add an unbounded mode.

## Adding a mindset

The bar is one sentence: **what concrete failure does this catch that no existing mindset
would?** No good answer, no merge. A mindset that overlaps an existing one makes the team
worse, because it splits attention without adding coverage.

New mindsets need the full contract in `references/mindsets.md`: purpose, key questions,
red flags, success criteria, stop condition.

## Translations

Docs are English. The agent prompts under `agents/`, `references/` and `templates/` are
Spanish. Translation PRs are welcome, with one condition: **translate meaning, not words.**
These are tuned prompts, and a literal machine translation degrades behavior that currently
passes the suite. Translate one file per PR so it can be reviewed properly.

## Pull requests

- Branch from `main`, one concern per PR.
- Say what failure the change prevents, not just what it does.
- Note if you changed anything under `scripts/lib.ps1`. It's dot-sourced at runtime by
  `trueloop.ps1` and `worker.ps1`, so breakage there shows up mid-loop, not at startup.
- Don't reformat files you aren't changing.

## Reporting security issues

Don't open a public issue. Use GitHub's private vulnerability reporting on this repo.

## License

Contributions are accepted under the repository's [Business Source License 1.1](LICENSE).
By opening a PR you agree your contribution can be distributed under those terms, including
its conversion to Apache 2.0 on the Change Date.
