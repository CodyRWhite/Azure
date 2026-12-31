# How Sync-HelpdeskAssets Works

Setup, configuration and parameters are in the [README](../README.md).

## Steps

1. Checks the configuration, then connects to Graph and Azure with the managed identity.
2. Reads the TOPdesk credentials from Key Vault and tests them.
3. Reads workstation inventory from Log Analytics and stops if there is none.
4. Reads Intune managed devices (Graph beta) and re-reads single devices whose hardware data is missing.
5. Picks an Asset ID and a template for each device.
6. Collects servers, unless `SkipServers` is set.
7. Creates or updates each asset, unarchives it if needed, and links the user.
8. Archives active assets the run did not see, within the caps.

## Which Template a Device Gets

The first source with an answer wins:

1. iOS and Android go to the mobile template.
2. `PCSystemTypeEx`, then `PCSystemType`, from the inventory table.
3. Graph `chassisType`, which is often `unknown` for Windows.
4. `$laptopModelPatterns`, matched against the model. No match means workstation.

Every device that reaches step 4 is named in a warning. Windows devices that matched no pattern get
their own warning, because a laptop among them lands on the wrong template. When you add a pattern, add
a row to the tests. Macs usually reach step 4.

## Template Conflicts

If the Asset ID is held by an asset on another template, the runbook corrects it when all of these hold:

- both are Intune device templates, never Server;
- the device type came from chassis data or the platform, not from a model pattern;
- a free `<serial>-OLD` name exists (`-OLD`, then `-OLD2` to `-OLD9`);
- fewer than `MaxTemplateCorrections` have been made in this run.

It keeps the purchase, warranty, tag and site values in memory, renames the old asset, archives it,
creates the new one and copies the values into empty fields. A failure part-way does not stop the run;
the warning names the step reached. If creation fails after the rename, the next run creates the asset,
but the values must then be copied by hand from the `-OLD` asset.

Other conflicts are reported. Their asset still counts as seen, so the archive pass leaves it alone.

## Servers

Server identity comes from the platform hosting the machine, not from an agent inside it. An agent can
expire or be blocked while the machine runs, and the machine would then look retired. Inventory data
only adds detail.

| Order | Source | Key |
|---|---|---|
| 1 | vCenter inventory | `smbiosUuid` |
| 2 | Azure Local nodes | `serialNumber` |
| 3 | Azure VMs | `vmId`, which equals the guest SMBIOS UUID |
| 4 | ESXi hosts | `SerialNumber` tag, set with `Deployment/Set-EsxiHostTags.ps1` |
| 5 | Azure Arc | `detectedProperties.serialNumber` |

Virtual machines are keyed on SMBIOS UUID, physical machines on hardware serial. Each field then takes
the best value from any source:

| Field | Order |
|---|---|
| `manufacturer`, `model` | Inventory, Arc, claiming source; for `model`, then Azure VM size |
| `processor`, `memory-gb` | Inventory, Arc, claiming source, VMware instance, Azure VM size |
| `processor-cores` | Inventory, Arc, claiming source. Physical cores, which licensing counts |
| `mac-address` | Inventory, Arc, Azure NIC, VMware instance |
| `ip-address` | Inventory, Arc, vCenter, Azure NIC |
| `parent-host` | vCenter host, or the Azure Local cluster |
| Storage | Inventory volumes with C: first, else the Azure OS disk size |
| `site` | Configured Azure VM site, `City` tag, `Datacenter` tag, hostname prefix |

Left out of the server template: `vCLS-*` machines, Windows 10 and 11 guests (they belong to the Intune
part), names matching `excludedServerNamePatterns`, and the `exclude` list.

`parent-host` for Azure Local is the cluster, because Azure does not publish which node runs a guest.
Clusters are matched on the first characters of the hostname.

## Archive Caps

| Template | Cap | Reason |
|---|---|---|
| Laptop, Workstation | 15% | Steady replacement |
| MobileDevice | 30% | Phones change most |
| Server | 5% | Servers rarely leave in batches |

Above the cap nothing is archived for that template and the run says so. This guards against an
upstream failure that makes live devices look absent. The server part also stops the whole run if every
platform source returns nothing, since Resource Graph returns no rows, not an error, when `Reader` is
missing.

## API Behaviors Worth Knowing

- TOPdesk asset responses use a vendor content type, so PowerShell returns bytes, not text.
- An update needs the asset's own current `@etag`, written as `yyyy-MM-ddTHH:mm:ss.fff`. The response
  also holds a template `@etag`; that one fails with 409.
- Archived assets reject edits. Archiving needs a `reasonId`.
- A template cannot be changed after creation.
- Sending `""` clears a field, so empty values are left out of updates.
- `site` and `warranty-type` are suggest fields: they hold an ID, not text. The list behind `site`
  answers with `text` and `id`, not `name` and `unid`.
- `jailbroken` is a yes/no field, while Intune can report `Unknown`, which fails the whole asset. It is
  only sent when known.
- Look people up with `/tas/api/persons?email=`. The form `$filter=email eq '...'` is ignored and
  returns unrelated people.
- Asset lookup is an exact text match. vCenter gives a plain UUID such as `aabbccdd-0011-...` while Arc
  gives `VMware-aa bb cc dd-...`, so the script compares a normalised form and keeps the existing name.
- The Graph device list returns placeholders (`unknown`, `0`, empty) for hardware data; reading one
  device returns the real values.
- An Arc machine's `vmId` is assigned at registration and does not identify hardware.
