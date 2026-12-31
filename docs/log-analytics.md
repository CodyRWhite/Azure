# Log Analytics

A good query is worth keeping somewhere better than a browser tab. This is how queries, alert rules and workbooks are kept as
code. The first ones are still planned.

Looking for device data to query? [Enhanced Inventory](enhanced-inventory.md) fills the tables, and brings three workbooks.

## Queries

There's one query per `.kql` file in `log-analytics/queries/`. It starts with a comment that says what it answers, which
tables it reads and which time range it's meant for:

```kusto
// Which computers stopped reporting?
// Tables: Heartbeat. Time range: the last day.
Heartbeat
| where TimeGenerated > ago(1d)
| summarize LastSeen = max(TimeGenerated) by Computer
| where LastSeen < ago(1h)
```

**Filter on time first**, and then on what removes the most rows. That keeps a query fast, and cheap where scanned data is
billed.

## Alert Rules

Alert rules are deployed from `log-analytics/alerts/`. Each one names the query it uses, how often it runs, and what to do
when it fires.

If nobody has to act on an alert, it belongs in a workbook instead.

## Workbooks

Export a workbook as JSON to `log-analytics/workbooks/`. Take out subscription and workspace IDs **before** you commit it. The
checks refuse IDs that they don't know.

## Results Stay Out

Query results can hold names, addresses and other personal data. **Never** commit them, not even as an example. Make up data
for tests.
