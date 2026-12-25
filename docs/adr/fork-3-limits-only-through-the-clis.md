# Claude and Codex limits only through their CLIs

ADR 0001 read Claude Code's and Codex's stored tokens and called their usage endpoints directly, letting a login go Stale once it expired until the user ran the CLI again. Claude Code's access token lasts eight hours, so the Claude card went Stale every night and on any day spent in other tools, and "run `claude` once" became a chore several times a week.

T3 Code shows the same limits without ever going Stale, because it never reads a token:

- **Claude**: it starts `claude` in its Agent SDK mode (stream-json over stdio), sends the `initialize` and `get_usage` control requests, and never sends a prompt. Claude Code settles its own login before it reads usage, refreshing and saving an expired one.
- **Codex**: it starts `codex app-server` and asks `account/read`, then `account/rateLimits/read`. The CLI refreshes its own login while answering.
- It finds both CLIs on the PATH of an interactive login shell (`$SHELL -ilc`), so it runs the same CLI the user does.

Tinybar now does exactly that, and nothing else, for both: no Keychain or `auth.json` token read, no direct call to `api.anthropic.com` or `chatgpt.com`, and no browser-cookie fallback. The stored logins are still looked at, without their tokens, to tell whether a Provider has one and whose it is. Each check starts one short-lived process per login, about 0.3 s for `claude` with settings files, hooks, MCP servers, the IDE connection and session saving turned off.

## Exception: Claude's Banked Resets

`get_usage` always answers `cedar_ember: null`, and no other CLI command reports the resets a login holds without a terminal screen to scrape. So after a CLI read, at most every 30 minutes, Tinybar reads Claude Code's access token and makes one GET to `/api/oauth/usage?cedar_ember=1`, only for the resets. (Using one is fork ADR 1.) The limits never depend on it: with no token, an expired one or a failed request, the card just keeps the resets it last knew of, so no login goes Stale over it.

The user allowed this on 2026-12-24 only if it stays under the hood, with no permission request or popup. macOS asks when a program outside an item's access list reads it, or when the Keychain is locked. Claude Code writes its item with `/usr/bin/security`, which puts that tool on the list, so Tinybar reads through it, and first checks the lock state and the access list, which never asks. If either would lead to a dialog it skips the read. (Recorded by claude-code/claude-opus-5-6, medium.)

The interval matters: asked on every check while testing, the endpoint answered 429, and `get_usage` itself then came back without the model-specific window.

## Considered options

- **Reading the token directly and the CLI only once it expired**: one process fewer per check for most of the day, but two ways to read the same limits, and the browser fallback beside them. Removed for one path that also renews the login.
- **Refreshing with the stored refresh token**: Tinybar would race the CLI for a single-use token and write its credential store, which ADR 0001 rules out.
- **`claude auth status`**: reports the login without settling it, so an expired token stays expired.

## Consequences

- Polling renews Claude and Codex logins, as it already did for Grok (fork ADR 2) and claude-swap (ADR 0010). Tinybar still never sends a refresh token or writes a credential itself.
- A login the CLI can't renew (revoked, signed out, CLI missing) still goes Stale with the same hint.
- Claude's plan is the name Claude Code reports ("Ultra"), not one derived from the stored rate-limit tier. Claude's Banked Resets are the exception below.
- `get_usage` is marked experimental in the Agent SDK. If it changes shape, the Claude card shows an error until Tinybar follows.
- Removing the upstream files for the direct and browser paths makes the daily rebase onto upstream conflict when upstream edits them.
- CLIProxyAPI accounts (upstream's ADR 0016) aren't CLI logins, so there is no CLI to ask. They keep upstream's direct reads with the token CLIProxyAPI stores (`ClaudeUsageAPI`, `CodexUsageAPI`), which stay for them alone.
- CLIs are found on the login shell's PATH first (`Paths.locateCLI`), and the app adds that PATH to its own at launch, so a CLI that is a node script finds the node a terminal would. Upstream's install-folder lists come after.
