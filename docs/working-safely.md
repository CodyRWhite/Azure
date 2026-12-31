# Working Safely

This repository is public, so anything that lands here can be read by everybody. These rules and checks keep private things
out, and make each change easy to review.

## What Never Gets Committed

- **Secrets:** passwords, keys, tokens, certificates and connection strings
- **IDs:** tenant, subscription, workspace and object IDs
- **Data:** query results, logs and other exports

If a secret was pushed, **replace it first**. Deleting it from the repository is **not** enough.

## The Checks

These run on each pull request:

| Check | What it looks for |
|---|---|
| Repository check | Files that hold secrets or state, unknown IDs, broken JSON, broken links, queries without a comment, automations without notes |
| PowerShell tests | A test of any tool that fails, a test file that can't be read, or no tests at all |
| Dependency review | New dependencies with known security problems |
| Template | A description that isn't filled in, or an open line in its checklist without a reason |

GitHub also refuses a push that holds a known kind of secret. You can run the first two checks yourself:

```sh
python3 tools/check_repository.py
pwsh tools/run_powershell_tests.ps1
```

The second one needs PowerShell 7 and Pester 5. The tests run against stand-ins, with made-up data.

## IDs That Are Allowed

Some IDs are public and the same for everybody, such as those of the built-in Azure roles. Add them to
`tools/allowed-ids.txt` with a comment that says what they are.

## How Changes Get In

Every change comes by pull request, and it's merged when the checks pass. Dependabot proposes updates to the GitHub Actions
used here once a week.

**GitHub enforces this.** Nobody can push straight to `main`, rewrite it or delete it, and version tags can't be moved or
deleted. The rules are kept in `.github/rulesets/`.
