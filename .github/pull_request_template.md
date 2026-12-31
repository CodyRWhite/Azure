## What and Why

<!-- What changes, and what is it for? If it touches Azure, Intune or TOPdesk: what does it create, change or delete there,
and which rights does it need? -->

## How It Was Checked

<!-- What did you run, and what did you see? Say where: offline, in a dry run, or in a test environment. -->

<!-- Tick each line. If one doesn't fit, leave it open and write the reason after it: (n/a: only the docs change) -->

- [ ] `python3 tools/check_repository.py` finds no problems
- [ ] `pwsh tools/run_powershell_tests.ps1` passes
- [ ] The text above says what changes in a tenant, and which rights it needs
- [ ] Tried with a dry run, `-WhatIf` or `what-if`, and the text above says where
- [ ] No real IDs, names, addresses or keys are in the change or in this text
- [ ] README and guides still fit
