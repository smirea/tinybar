# Token history from Antigravity's own records, and the SSH hosts' Grok history

Token history and Stats didn't count Antigravity: Gemini had no local history Tinybar knew of, so a day spent in
Antigravity looked idle and the combined totals were short by whatever it did.

T3 Code counts it: each conversation is a SQLite database whose `steps` and `gen_metadata` rows hold protobuf metadata
with every model call's usage and ids. This covers the CLI, the IDE and the profiles T3 Code runs Antigravity with.

Tinybar reads them the same way, in `Usage/ForkHistory.swift`, into the same daily rows as the other logs. A database is
read whole whenever it or its WAL changes, in place rather than copied (one can be close to 100 MB). A call is known by any
of its ids, since Antigravity files it under its step and its generation, and a fuller later copy adds only the
difference. Each conversation's workspace gives the project. Step rows name the model only by number, so the number is
named from the same database's generation rows; newer models aren't in T3 Code's table.

The fork also read Grok's session updates this way until upstream did ([ADR 0015](0015-grok-token-history.md), ported
from here with fixes for forked sessions and subagents). Grok is now upstream's reader alone. A store that counted Grok
through the fork drops those rows once (`ForkSchema.swift`), and upstream's reader counts the logs again from the start.

## Pricing

Antigravity's Gemini, Claude and GPT models are priced from Google's, Anthropic's and OpenAI's models.dev tables.
Thinking and variant suffixes (`-low`, `-medium`, `-high`, `-xhigh`, `-thinking`, `-tiered`, `-trial`) share the base
model's price unless listed directly, and Google's names drop `-preview`. Models models.dev still doesn't list stay
unpriced and surface a notice in the Usage panel with an Update action to refresh models.dev prices.

## Consequences

- Stats counts Antigravity's tokens and cost with the other Providers'. Activity still comes from Claude Code and Codex
  only. Gemini charts in its spark's green, as its blue is Grok's.
- The format is undocumented and T3 Code's reader is the reference. If it changes, a database reads as nothing until the
  reader follows; it never stops the other sources.
- The SSH hosts' history counts too, under each host (FORK.md). Their Grok sessions go through upstream's reader, streamed
  like their Claude Code logs, with `grok_record` and its reported cost kept per machine. A long working directory that
  Grok names only in a `.cwd` file there has no Project. Antigravity's databases can't be opened over SSH, so each one
  that changed is snapshotted there with `sqlite3 .backup` (read-only, so a write mid-copy can't tear it), sent
  compressed, read here and deleted. The first read of a host copies all of them (about 430 MB, two minutes for
  `mini`); later ones copy only conversations that changed. A response already counted on another machine, as a copied
  session holds it, counts once, under the machine first read.
