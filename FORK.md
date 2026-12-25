# Fork

This fork of [ThiloReintjes/tinybar](https://github.com/ThiloReintjes/tinybar) also counts the Claude Code, Codex, Grok and
Antigravity usage of other machines, read over SSH.

- Hosts are in `Sources/TinybarCore/Usage/RemoteHosts.swift`: names from `~/.ssh/config` that connect without a prompt.
- `RemoteLogs.swift` lists and streams `~/.claude/projects` and `~/.codex/{sessions,archived_sessions}` on each host.
  Their cursors use paths like `/@devbox/.claude/projects/…`. A host that is offline is skipped and caught up later.
  Each remote log commits on its own, and one that fails or sends nothing for 30 s is skipped until the next ingest,
  so a flaky link (`devbox` is over Tailscale) never holds up or rolls back this Mac's logs. SSH compresses, which
  doubles a far host's throughput.
- It also streams `~/.grok/sessions` through upstream's Grok reader and copies each changed Antigravity database as a
  compressed `sqlite3 .backup` snapshot, read here through upstream's `GeminiHistory` reader and deleted
  ([fork ADR 4](docs/adr/fork-4-antigravity-token-history.md)).
- The rest of the diff is a few hooks in `UsageStore.swift`, `GeminiHistory.swift` and `GrokHistoryIngest.swift`, kept
  small so the daily rebase stays clean. The fork's columns and legacy clean-ups are run by `ForkSchema.swift` after
  upstream's migrations, on upstream's schema version.

The Codex and Claude cards can also use a banked reset, through `codex app-server` and Claude Code's own claim request ([fork ADR 1](docs/adr/fork-1-using-codex-banked-resets.md)).
Antigravity limits come from `agy usage --json`, the probe T3 Code reads since 0.1.14, instead of `agy -p /usage`;
an unused bucket's 1970 reset counts as not started (`Gemini/GeminiProvider.swift`).
Grok limits come from Grok Build 2.0's `grok usage --json`, and its token history from
`~/.grok/agent-host/sessions/*/usage.json`, here and on `RemoteHosts`, priced at models.dev's `xai` rates
([fork ADR 5](docs/adr/fork-5-grok-build-2.md)). That replaced upstream's billing read with the x.ai token, which 2.0 no
longer renews, and fork ADR 2's `grok models`.
Claude and Codex limits come only through their CLIs, as T3 Code reads them: `claude` in SDK mode and `codex app-server`.
The CLIs renew their own logins, so those cards don't go stale; the token reads and browser fallback are gone, except one
silent read of Claude Code's token to ask for Claude's banked resets, which `get_usage` leaves out, and the
HTTP reads stay only for CLIProxyAPI accounts ([fork ADR 3](docs/adr/fork-3-limits-only-through-the-clis.md)).
Antigravity's conversation databases are read through upstream's `GeminiHistory` reader (ADR 0017), extended by the fork
to auto-discover T3 Code's Antigravity profiles and other local Antigravity folders, copy changed databases from
`RemoteHosts`, and price Gemini/Claude/GPT and `-tiered`/`-trial` variants from their makers' models.dev tables
([fork ADR 4](docs/adr/fork-4-antigravity-token-history.md)).
Fork ADRs are numbered `fork-N` so upstream's numbering never collides with them.
The overview defaults to Bars: a row per Limit Window with its pace notch, share left and signed Reserve as time
(`ForkViews.swift`). Hover over a bar on the overview or a provider page to see how long until its next
reset, when known. Settings → Overview switches back to the upstream rings.

`Scripts/install.sh` builds, signs with the local Apple Development identity and replaces `/Applications/Tinybar.app`.
`fork-sync` (in `~/code/scripts`) rebases `main` onto `upstream/main` every day at noon, pushes, and reinstalls.
The upstream updater is off: no release checks, update pill or notification. Don't install the Homebrew cask alongside it,
it would put the upstream app back.
