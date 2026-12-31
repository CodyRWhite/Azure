# Log Analytics

How queries, alert rules and workbooks are kept as code.

## Queries

One query per `.kql` file in `log-analytics/queries/`. It starts with a comment that says what it answers, which tables it
reads and which time range it is meant for:

```kusto
// Which computers stopped reporting?
// Tables: Heartbeat. Time range: the last day.
Heartbeat
| where TimeGenerated > ago(1d)
| summarize LastSeen = max(TimeGenerated) by Computer
| where LastSeen < ago(1h)
```

Filter on time first, and then on what removes the most rows. That keeps a query fast, and cheap where scanned data is billed.

## Alert rules

Alert rules are deployed from `log-analytics/alerts/`. Each one names the query it uses, how often it runs, and what to do
when it fires. An alert that nobody has to act on belongs in a workbook instead.

## Workbooks

Export a workbook as JSON to `log-analytics/workbooks/`. Take out subscription and workspace IDs before you commit it. The
checks refuse IDs that they don't know.

## Results stay out

Query results can hold names, addresses and other personal data. Never commit them, not even as an example. Make up data
for tests.
