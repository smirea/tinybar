# Grok Build 2.0: limits from `grok usage --json`, history from its `usage.json`

In December 2026 the Grok CLI moved to Grok Build 2.0 (`grok 2.0.x`, the `unified` channel). It is a new
binary (`~/.grok/bin/grok` → `agent-host`) that signs in through cursor.com, keeps that login in
`auth.json` as `cursor::session` for 60 days, and renews it itself. It still writes the x.ai login 1.x used
beside it, but nothing renews that one any more, so ADR 0012's read of
`cli-chat-proxy.grok.com/v1/billing` with it went to "Login expired" within six hours, and fork ADR 2's
`grok models` no longer refreshed it.

## Limits

2.0's `grok usage --json` prints the plan's report and exits, settling the login first:

```json
{"status":"ok","plan":"Ultra","period":"weekly","usedPercent":0.0397,"resetsAt":"2026-12-16T09:21:03Z",
 "payAsYouGo":{"mode":"disabled"},"partialFailure":null}
```

Tinybar runs it, as it runs `agy usage --json` (fork ADR 3), with the login folder as `GROK_HOME`. About
1.7 s, no prompt sent, and no daemon left running. `usedPercent` is a percent. The other statuses the
binary names (`managedByTeam`, `apiKey`, `modelEndpoint`, `selfMetered`, `noBillingData`) carry no plan
limit and show as an error saying which. Pay-as-you-go spend is `limited` with `usedCents` and
`limitCents`, or `unlimited` with `usedCents`. Signed out, it prints "Not signed in" on stderr and exits 1,
which reads as an expired login. A period already over is no reading, as in ADR 0012.

`GrokUsageAPI` and the token read are removed, with the custom-deployment checks that guarded where a token
went: Tinybar no longer sends one. `auth.json` is still read, without tokens, to tell whether a folder has a
login and whose. The email comes from the x.ai entry, as `cursor::session` has none.

## History

2.0 doesn't write `updates.jsonl`. Each session is a folder in `$GROK_HOME/agent-host/sessions/<id>` with
`usage.json`, rewritten whole after each turn, and `meta.json`, whose `workspacePaths[0]` is the project.
Each turn has a `turnId`, `endedAt` and tokens per model in `modelUsage`. Run against the real 2.0.15 CLI:

- `inputTokens` includes `cachedReadTokens`, as in 1.x, and `outputTokens` includes reasoning.
- A subagent's usage is its own entry in the parent's `turns` (`turnId` `usage:<child>:…`), and the
  session total is the plain sum. The child's own folder has no `usage.json`. Nothing is folded in twice.
- `--fork-session` copies the turns it carries with the same `turnId` and `endedAt`; a resume appends
  new ones.
- A 1.x session resumed in 2.0 gets a 2.0 folder whose `usage.json` holds only the new turns, and its
  `updates.jsonl` is left alone, so the two stores never overlap.
- No cost is recorded anywhere.

Each turn and model is one record keyed `grok2:<turnId>:<model>` in the fork's `fork_record`, read like
Antigravity's databases (fork ADR 4) whenever its stamp changes, here and on `RemoteHosts`. A turn sums
several model calls, so its Context Band is taken from one call's share.

With no logged cost, 2.0 tokens take models.dev's `xai` rates, by exact id only, since 1.x's Build
variants cost more than the model they name (ADR 0015). Other makers' models Grok Build serves take their
maker's table, as Antigravity's do. A row's CLI-logged cost still covers the 1.x tokens it was logged for,
and only the rest is priced. That rest includes 1.x turns that logged no cost, so those are priced now too
when models.dev knows the model.

## Consequences

- Limits need the 2.0 CLI. A 1.x CLI's `grok usage` needs its background service and fails with its
  own message.
- The legacy clean-up in `ForkSchema.migrateFork` deleted all Grok rows whenever `fork_record` held one
  for Grok, which 2.0's records now do. It runs on stores with a 1.x `updates.jsonl` cursor in
  `fork_cursor` instead, which is what it meant.
- `Scripts/verify-grok.py` keeps checking 1.x history against the real 1.0.96 CLI. Its limit and login
  checks tested the removed billing read and are gone; the unit tests hold real 2.0 output instead.
- `usage.json` is undocumented and rewritten whole, so a session is read again in full whenever it
  changes. Sessions are small (a few KB), and a changed format reads as nothing new rather than wrong
  numbers.
- Supersedes fork ADR 2, and the limits and logins parts of ADR 0012.
