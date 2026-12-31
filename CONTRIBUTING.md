# Contributing

Found a bug, or have an idea? Both are welcome in the [issues](https://github.com/CodyRWhite/Azure/issues). Security problems
are the exception: please report those [in private](SECURITY.md).

## Making a Change

1. **Make a branch** for one topic, such as `feature/short-name`.
2. **Run the check:** `python3 tools/check_repository.py`. Changed a tool? Run its tests too:
   `pwsh tools/run_powershell_tests.ps1` runs all of them, with PowerShell 7 and Pester 5.
3. **Open a pull request** into `main`. Say what changes and how you tried it.

It's ready to merge when the checks pass and all comments are settled. [Working Safely](docs/working-safely.md) says what the
checks look for and what must **never** be committed.
