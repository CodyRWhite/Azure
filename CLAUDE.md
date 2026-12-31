# Azure

One public repository for Azure projects: automations, Log Analytics, and more later. `README.md` has the layout, `docs/`
has the guides, and the wiki is made from them.

- Never commit secrets, or tenant, subscription and workspace IDs. Real values go in `*.local.*` files, which git ignores.
- Before anything changes in Azure: show the `what-if` or dry-run result and wait for the owner's yes.
- One folder per automation, with its own README and tests.
- Topic branches `feature/<topic>`, merged into `main` by pull request. Run `python3 tools/check_repository.py` first.
