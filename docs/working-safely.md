# Working safely

This repository is public. These rules and checks keep private things out and changes reviewable.

## What never gets committed

- passwords, keys, tokens, certificates and connection strings
- tenant, subscription, workspace and object IDs
- query results, logs and other exported data

If a secret was pushed, replace it first. Deleting it from the repository is not enough.

## The checks

Each pull request runs these, and it can be merged only when they pass:

| Check | What it looks for |
|---|---|
| Repository check | Files that hold secrets or state, unknown IDs, broken JSON, broken links, queries without a comment, automations without notes |
| Dependency review | New dependencies with known security problems |

GitHub also refuses a push that holds a known kind of secret. Run the first check yourself with:

```sh
python3 tools/check_repository.py
```

## IDs that are allowed

Some IDs are public and the same for everybody, such as those of the built-in Azure roles. Add them to
`tools/allowed-ids.txt` with a comment that says what they are.

## How changes get in

`main` is protected: every change comes by pull request, and nobody can push to it, rewrite it or delete it. Version tags
can't be moved or deleted. Dependabot proposes updates once a week.
