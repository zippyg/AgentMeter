# Usage export for other tools

AgentMeter writes this Mac's 30-day token and cost totals to:

```
~/Library/Application Support/AgentMeter/agentmeter-usage.json
```

It sits next to `agentmeter-summary.json`, which holds the live limits. This file holds what the
Analytics tab shows for Claude, Codex and Gemini. AgentMeter refreshes the file when cost
tracking is on. Mode 0600, readable by this user only.

## Schema 1

```
{
  "schemaVersion": 1,
  "generatedAt": "2026-11-05T15:52:00Z",
  "windowDays": 30,
  "all":    Scope or null,
  "claude": Scope or null,
  "codex":  Scope or null,
  "gemini": Scope or null
}
```

A `Scope`:

| Field | Meaning |
| --- | --- |
| `tokens`, `costUSD` | 30-day totals |
| `todayTokens`, `todayCostUSD` | today, local time |
| `byUser` | one row per macOS user sharing counters |
| `bySubscription` | Claude subscription totals by claude-swap account name |
| `byEngine` | Totals by engine |
| `topModels` | per model |
| `tokenTypes` | input, output, cache read, cache write |
| `dailyTokens` | one number per day, oldest first |
| `dailyGemini` | optional Gemini daily breakdown and ledger availability |

Each row is `{"label": "...", "tokens": 123, "costUSD": 1.23}`.

Claude and Codex costs are API-equivalent estimates. Gemini API estimates come from the spend
ledger. Ultra calls contribute zero dollars. Labels are display names, and the writer checks the
file for secret-shaped data.

The Gemini breakdown gives daily call counts, measured tokens and known cost for `ultra`, `api`
and its `overflow` subset. Calls with null counters still count as calls. The `unpriced` count
tracks calls with incomplete cost estimates. Write lanes count on their completion day, and
`successfulLanes` counts lanes whose exit code was zero. All dates in Analytics use local time.

## Examples

```
jq '.claude.bySubscription' ~/Library/Application\ Support/AgentMeter/agentmeter-usage.json
```

```
jq -r '.all | "\(.todayTokens) tokens today, $\(.todayCostUSD)"' ~/Library/Application\ Support/AgentMeter/agentmeter-usage.json
```

```
jq '.codex.topModels[:3]' ~/Library/Application\ Support/AgentMeter/agentmeter-usage.json
```
