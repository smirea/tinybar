# Using a Banked Reset from the popover

ADR 0001 kept Tinybar from calling anything that changes account state, Banked Resets included. Using a Codex reset meant leaving the menu bar for the Codex CLI or ChatGPT, at the moment a limit runs out, which is when Tinybar is already open.

So the Codex card's Banked Resets line has a button that uses one. It goes through the Codex CLI's own app-server, `account/rateLimitResetCredit/consume`, run with the Account's `CODEX_HOME`. The CLI uses and renews its own login, as it does for the app-server fallback, so Tinybar still never sends a request that changes state with a token it read. Each attempt carries an idempotency key, kept for a retry after an error, so a retried request can't spend a second reset. The backend picks which reset to use.

The button is confirmed in place, never on the first click. When the window a reset refills that has the least left still has more than 20%, a second confirmation names how much would be thrown away.

## Claude (added 2026-12-24)

The user asked to use Claude's resets from the popover too. Claude Code can do it only in its terminal screen (`/limit-reset`), so Tinybar sends the request that command sends: `POST /api/organizations/<organization>/reset_rate_limits` with the grant's id and a request id, using Claude Code's token, read as in fork ADR 3 and so never with a Keychain dialog. T3 Code uses the same request. This is the only state-changing request Tinybar sends with a token it read, and only after the user confirms in place. (Recorded by claude-code/claude-opus-5-6, medium.)

Claude's resets differ (some refill only Fable's window) and the request names one, so each has its own button. The second confirmation looks at the windows that reset refills. A used reset is taken off the known ones at once rather than asked for again, as that endpoint is tightly rate limited. An answer Tinybar doesn't know counts as unconfirmed, never as success.

## Considered options

- **Posting to `chatgpt.com` with the token Tinybar reads**: one request less, but it would be Tinybar's own write with a borrowed token, which ADR 0001 rules out, and the CLI offers a way.
- **Driving Claude Code's `/limit-reset` screen in a pseudo-terminal**: no request of Tinybar's own, but scraping a screen to press a button that spends something is fragile.

## Consequences

- A Codex Account read only through the browser session has no button: that session may not be the CLI's login.
- The button needs the Codex CLI installed; without it the press fails with a message in place.
- Every other part of ADR 0001 stands: Tinybar still never refreshes a token or sends a prompt.
