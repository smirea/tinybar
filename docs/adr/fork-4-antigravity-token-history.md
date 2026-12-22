# Antigravity token history extensions, and the SSH hosts' Grok and Antigravity history

Before upstream added Antigravity CLI token history ([ADR 0017](0017-gemini-token-history.md)), the fork read
Antigravity's conversation databases itself in `Usage/ForkHistory.swift` (and before [ADR 0015](0015-grok-token-history.md),
Grok 1.x's session updates too). Both readers are now upstream's alone:

- A store that counted Grok 1.x through the fork drops those rows once (`ForkSchema.swift`), and upstream's reader counts
  the logs again from the start.
- A store that counted Antigravity through the fork (`fork_cursor` entries ending in `.db`) drops those legacy Gemini rows
  once (`ForkSchema.swift`), and upstream's `GeminiHistory` reader counts the databases again from the start (with its
  incremental `sqlite3_blob_read` parser, 2 MB SQLite cache bound, and per-generation cursor).

The fork keeps three extensions on top of upstream's `GeminiHistory`:

1. **Auto-discovered local roots**: alongside `~/.gemini/antigravity-cli` and user-added folders in Settings → Other
   logins, `GeminiHistory.conversationsRoots` also picks up T3 Code's Antigravity profiles
   (`~/.t3/userdata/providers/antigravity/*/antigravity-acp`), `ANTIGRAVITY_DATA_DIR`, `~/.gemini/antigravity{,-ide,-backup}`,
   and `~/.config/antigravity` whenever their `conversations` directory exists.
2. **Remote SSH hosts**: `RemoteLogs.antigravityDatabases` finds changed databases on each host in `RemoteHosts`, copies
   each changed one as a compressed `sqlite3 .backup` snapshot, and feeds it to upstream's `GeminiHistory.read` under that
   host's `machine` name, sharing `gemini_cursor` and `gemini_response` with local databases so a conversation copied across
   machines counts once.
3. **Maker and variant pricing**: Antigravity's Gemini, Claude and GPT models are priced from Google's, Anthropic's and
   OpenAI's models.dev tables. Thinking and variant suffixes (`-minimal`, `-low`, `-medium`, `-high`, `-xhigh`,
   `-thinking`, `-tiered`, `-trial`) share the base model's price unless listed directly, Google's names drop
   `-preview`, and Antigravity's `gemini-4-*` names fall back to unversioned `gemini-*` ids (e.g. `gemini-4-helium` →
   `gemini-helium`). Models models.dev still doesn't list stay unpriced and surface a notice in the Usage panel with an
   Update action to refresh models.dev prices.

## Consequences

- Stats counts Antigravity's tokens and cost with the other Providers'. Activity still comes from Claude Code and Codex
  only. Upstream also adopted Gemini's spark green (`#00B95C`) and grok.com's blue (`#1084FE`).
- The SSH hosts' Grok 1.x sessions continue to go through upstream's reader, streamed like their Claude Code logs, with
  `grok_record` and its reported cost kept per machine. A long working directory that Grok names only in a `.cwd` file
  there has no Project.
- Antigravity's databases can't be opened over SSH, so each one that changed is snapshotted there with `sqlite3 .backup`
  (read-only, so a write mid-copy can't tear it), sent compressed, read here and deleted. Later polls only copy databases
  whose size/mtime or WAL changed, and only read generations past `gemini_cursor.next`. A response already counted on
  another machine counts once, under the machine first read.
