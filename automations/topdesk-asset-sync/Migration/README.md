# Migration

Manual scripts for assets that were created on the wrong TOPdesk template. They are not scheduled. The
runbook fixes most Intune cases itself; use these for the rest or for a large batch.

## Why They Exist

TOPdesk cannot move an asset between templates. The API answers a changed `type_id` with:

```
"The asset to be updated has a different template than the one specified in 'type_id' body param"
```

The Asset ID (`name`) is also unique across every template and across archived assets, so an asset on
the wrong template blocks the correct one, even when archived. The way out is to rename the old asset
and create a new one.

| Script | Purpose |
|---|---|
| `TopDeskCommon.ps1` | Shared helpers: configuration, credentials, requests, and the API's write rules |
| `Rename-TopDeskDuplicateAssets.ps1` | Phase 1: renames blocking assets to `<serial>-OLD`, which frees the Asset ID |
| `Copy-TopDeskAssetFields.ps1` | Phase 2: copies the purchase, warranty, tag and site values to the new asset |

## Procedure

Both scripts are a dry run unless you add `-Execute`. They need PowerShell 7, `Az.Accounts`, a
filled-in `Deployment/sync-config.json` (or `-ConfigPath`) and read access to the Key Vault secrets.

```powershell
Connect-AzAccount

# 1. See what is blocked. Changes nothing in TOPdesk.
.\Rename-TopDeskDuplicateAssets.ps1 -SerialList laptop-serials.txt

# 2. Rename one, check it in TOPdesk, then do the rest.
.\Rename-TopDeskDuplicateAssets.ps1 -SerialList laptop-serials.txt -Limit 1 -Execute
.\Rename-TopDeskDuplicateAssets.ps1 -SerialList laptop-serials.txt -Execute

# 3. Run Sync-HelpdeskAssets so the assets are created on the right template.

# 4. Copy the hand-entered values.
.\Copy-TopDeskAssetFields.ps1 -Manifest .\topdesk-migration-manifest.json
.\Copy-TopDeskAssetFields.ps1 -Manifest .\topdesk-migration-manifest.json -Execute
```

`-SerialList` is a text file with one Asset ID per line: the ones that should be on the target template
(`-TargetTemplate`, default `Laptop`).

**Keep each batch's manifest.** Every phase 1 run, dry runs included, overwrites
`topdesk-migration-manifest.json` in `-OutputPath`. After the `-Limit 1` run, use a different
`-OutputPath` for the rest, and run phase 2 once for each manifest.

## Safety

- Every blocking asset is saved in full to `snapshots/<serial>.json` before it is changed.
- The manifest records the old values and the result of each step. It is the input for phase 2 and the
  record for undoing a rename.
- Nothing is deleted. The `-OLD` asset keeps its history and values. An asset that was archived is
  archived again; one that was active stays active until the next sync or a later phase 1 run archives it.
- Phase 2 only fills empty fields unless you add `-Overwrite`.
- Snapshots and manifests hold real asset data. Do not commit or share them.
