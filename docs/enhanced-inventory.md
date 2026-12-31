# Enhanced Inventory

How many laptops have a worn battery, an old BIOS or no TPM? Enhanced Inventory collects that kind of detail once a day from your
Windows workstations and your Windows and Linux servers, and puts it in Log Analytics. This guide takes you from a button to
the first devices, and then to the rest.

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/inventory-flow-phone-dark.svg">
  <source media="(max-width: 600px)" srcset="images/guides/inventory-flow-phone-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/inventory-flow-dark.svg">
  <img alt="Workstations and servers send their inventory to a Function App, which refuses unknown devices. Data collection rules check the shape of the data and write it to 16 tables in Log Analytics. Workbooks, queries and the TOPdesk Asset Sync read them." src="images/guides/inventory-flow-light.svg">
</picture>

> [!WARNING]
> **The agent runs as SYSTEM or root on your devices, and it collects personal data.** Whoever can change the scripts that install it
> can run code on every device. Start with one test device, and do **not** skip the pilot.

> [!NOTE]
> **In use, with recent changes.** This tool runs in a live environment. This version has changes that were only tested offline, and the
> Deploy to Azure button is new. Start with one test device.

## What It Collects

| Subject | Workstations | Servers |
|---|---|---|
| Hardware, operating system, updates, disks, network, users | Yes | Yes |
| Installed software | Yes | Yes |
| Services | Yes | Yes |
| Printers, startup items, scheduled tasks, local groups, names of environment variables | Yes | Yes |
| Security: Secure Boot, TPM, disk encryption, antivirus, firewall, local administrators | Yes | Yes |
| BIOS settings, batteries and docks | Yes | No |
| The result of each run | Yes | Yes |

**Think about privacy first.** The data holds account names, last sign-ins, serial numbers, and IP and MAC addresses, and it links
them to a device. The security table also shows which devices are weakly protected. Decide who may read the workspace, how long you
keep the data, and who has to be told. The [module's README](../log-analytics/enhanced-inventory/module/README.md#what-is-collected) has
the full list.

The **values** of environment variables stay on the device, because they can hold passwords. Startup commands are sent with their
arguments, so check that yours don't hold secrets.

## What You Need First

| Where | What |
|---|---|
| Azure | A subscription where you are Owner, or Contributor together with User Access Administrator. The same on an existing workspace, if it's in another subscription |
| Entra | Somebody with at least the Privileged Role Administrator role, once, for the Graph permission |
| Workstations | Windows devices that are joined to Entra ID, and Intune with a license for Remediations |
| Servers | Azure VMs, or machines connected to Azure Arc. Others are refused |
| Your computer | A browser. The commands below run in the Cloud Shell of the Azure portal, set to PowerShell |

## What the Button Creates

| Resource | What it's for |
|---|---|
| Resource group | Holds everything below, except an existing workspace |
| Log Analytics workspace | Holds the data. It's only created if you don't name one that you have |
| 16 tables | 9 for workstations, 6 for servers, and 1 for BIOS versions |
| Data collection endpoint and 3 rules | Check the shape of the data and write it to the tables |
| Function App, plan and Application Insights | Receive the uploads. The app has an identity of its own |
| Two storage accounts | One for the Function App, and a private one for the files that you upload in the steps below |
| Azure roles | The app may write to the three rules. Access to servers and to the workspace is only given if you choose it in the form |
| 3 workbooks | Device inventory, software inventory, and reporting coverage |

It installs nothing on a device, and the Function App is empty until you publish the code. Azure bills for the data in Log Analytics
and, in small amounts, for the storage and the function runs.

**The upload address is open to the internet.** The app checks the IDs in each upload, but it can't prove who sent them. Somebody
who knows the right IDs could send false rows, or a lot of them. So set a budget alert, consider a daily cap on the workspace, and
don't base access decisions on these tables. [What the Trust Gates
Prove](../log-analytics/enhanced-inventory/function-app/README.md#what-the-trust-gates-prove) has the details.

<picture>
  <source media="(max-width: 600px) and (prefers-color-scheme: dark)" srcset="images/guides/inventory-checks-phone-dark.svg">
  <source media="(max-width: 600px)" srcset="images/guides/inventory-checks-phone-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="images/guides/inventory-checks-dark.svg">
  <img alt="For a workstation, the app checks the tenant, the format of the device ID, and whether Entra ID knows the device and has it enabled. For a server, it checks the resource ID, the subscription, whether Azure finds it, whether Arc is connected or the VM deployed, and the machine ID. One no, and the upload is refused with HTTP 403." src="images/guides/inventory-checks-light.svg">
</picture>

## 1. Press the Button

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCodyRWhite%2FAzure%2Fmain%2Flog-analytics%2Fenhanced-inventory%2Ftemplate%2Fazuredeploy.json)

The Azure portal opens a form. Choose your subscription and a region. These fields need some care:

- **Existing Workspace Resource Id:** paste the Resource ID of a workspace that you have, from its Properties page. Leave it empty
  for a new one.
- **Function App Name** and the two **storage names:** they must be unique in all of Azure. The suggested ones normally are.
- **Allow Servers In This Subscription:** leave it at `false` if you start with workstations. You can turn it on in step 7.
- **Enable Bios Catalog:** looks up the newest BIOS versions of Dell, HP, Lenovo and Surface models once a week. The app can then read
  **all** data in the workspace, so leave it off if other data in there is none of its business.

Then select **Review + create**, look at what it says, and create it. The **Outputs** page of the deployment shows the two upload
addresses and the name of the package storage account.

## 2. Allow It to Look Up Devices

The app accepts a workstation only if Entra ID knows it. That takes a Microsoft Graph permission, which a template can't give. Open the
Cloud Shell as somebody with at least the Privileged Role Administrator role:

```powershell
$app    = "YOUR-FUNCTION-APP"
$group  = "rg-enhanced-inventory"
az account set --subscription "YOUR-SUBSCRIPTION"
$tenant = az account show --query tenantId -o tsv

git clone --depth 1 https://github.com/CodyRWhite/Azure.git
Set-Location Azure/log-analytics/enhanced-inventory

Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Applications -Scope CurrentUser
./function-app/Deploy/Add-MSIGraphPermissions.ps1 -TenantID $tenant -FunctionAppName $app -UseDeviceCode
```

The script shows a code to sign in with. It gives the app `Device.Read.All` and nothing else. It can take hours until the
permission works. Until then, uploads from workstations fail with HTTP 500.

## 3. Publish the Function Code

In the same Cloud Shell window:

```powershell
$parts = "EndpointLogCollector", "ServerLogCollector", "OemBiosCatalogCollector", "Modules", "host.json", "profile.ps1"
Compress-Archive -Path ($parts | ForEach-Object { "function-app/$_" }) -DestinationPath function-app.zip -Force
az functionapp deployment source config-zip -g $group -n $app --src function-app.zip
az functionapp function list -g $group -n $app --query "[].name" -o tsv
```

The last command lists three functions. Give it a minute if the list is empty. Run this step again whenever the code changes.

## 4. Build and Host the Agent

Devices download the agent as one zip file, and they only use it if its SHA-256 value is the one in their script. A file that
somebody swaps on the server is therefore refused.

1. **Put in your company name** at the places that the [module's
   README](../log-analytics/enhanced-inventory/module/README.md#change-these-names) lists. The log folder gets this name.
2. **Make the package.** Note the SHA-256 value that it shows:

   ```powershell
   ./deployment/New-ModulePackage.ps1 -OutputFolder .
   ```

3. **Upload it**, and get an address that can only read this one file:

   ```powershell
   $store   = "YOUR-PACKAGE-STORAGE"
   $package = (Get-Item EnhancedInventory-*.zip | Sort-Object LastWriteTime | Select-Object -Last 1).Name
   $key     = az storage account keys list --account-name $store --query "[0].value" -o tsv
   $expiry  = (Get-Date).ToUniversalTime().AddYears(1).ToString("yyyy-MM-ddTHH:mm:ssZ")

   az storage blob upload --account-name $store --account-key $key -c packages -n $package --file $package
   az storage blob generate-sas --account-name $store --account-key $key -c packages -n $package --permissions r --https-only --expiry $expiry --full-uri -o tsv
   ```

Write down when the address expires. Devices that have the package keep working after that date, but new ones can't download it.
Local users can read the address on the device, so keep secrets out of the package.

## 5. Start with One Workstation

1. **Fill in** the block marked `CONFIGURATION` at the top of both scripts in
   [`deployment/workstations/proactive-remediation`](../log-analytics/enhanced-inventory/deployment/workstations/proactive-remediation/README.md):
   your company name in both, and in `Remediation.ps1` also the workstation address from step 1, the package address and its
   SHA-256 value.
2. **Create a script package** in the Intune admin center, under Devices > Scripts and remediations, with `Detection.ps1` and
   `Remediation.ps1`. Turn **off** "Run this script using the logged-on credentials", and turn **on** "Run script in 64-bit
   PowerShell".
3. **Assign it** to a group with one test device, once a day.

A device that joined Entra ID less than a day ago sends nothing yet. That keeps half-finished setups out of the tables.

**Dell BIOS settings and HP docks need a yes from you.** By default the agent installs and downloads nothing from the vendors, so
Dell devices send no BIOS settings unless the `DellBIOSProvider` module is there already, and HP docks show no firmware version. To
get both, set `$AllowVendorDownloads = $true` in the `CONFIGURATION` block of `Remediation.ps1`. The agent then installs the
vendor's module from the PowerShell Gallery as SYSTEM, and with an HP dock it downloads HP's firmware package on each run, to read the
versions. It doesn't update firmware, and it leaves the gallery's trust setting alone.

## 6. Check the Rows

Open the workspace, select **Logs**, and see what arrived:

```kusto
union withsource=TableName Workstations_*_v2_CL, Servers_*_v2_CL
| where TimeGenerated > ago(1d)
| summarize Rows = count(), Computers = dcount(ComputerName), Latest = max(TimeGenerated) by TableName
| order by TableName asc
```

The first rows of a new table can take a while. Then check that every collector worked:

```kusto
Workstations_CollectionMetadata_v2_CL
| where TimeGenerated > ago(1d)
| mv-expand Collector = CollectorResults
| project TimeGenerated, ComputerName, Collector = tostring(Collector.Name), Status = tostring(Collector.Status), Error = tostring(Collector.Error), Note = tostring(Collector.Note)
```

`NoData` is fine for something that the device doesn't have, such as a dock. `Note` says when a collector left something out because
vendor downloads are off.

If all looks right, **widen the assignment in stages**: a pilot group with each of your device models first, and everybody after that.

## 7. Add Your Servers

Servers are separate, because an Azure Policy installs the agent on all of them. Take it one step at a time:

1. **Let the app check them.** Press the button again with the **same values as before**, and set Allow Servers In This Subscription to
   `true`. For servers in other subscriptions, add their IDs in the form and give the app read access to each:

   ```powershell
   $identity = az functionapp identity show -g $group -n $app --query principalId -o tsv
   az role assignment create --assignee-object-id $identity --assignee-principal-type ServicePrincipal --role "Reader" --scope "/subscriptions/OTHER-SUBSCRIPTION-ID"
   ```

2. **Fill in** the `CONFIGURATION` block of the [server
   installers](../log-analytics/enhanced-inventory/deployment/servers/README.md), with the **server** address from step 1 of this guide.
3. **Try one server by hand** for each platform, for example with Run Command, and check its rows in the `Servers_` tables.
4. **Upload the installers** to the `installers` container, as described under [Host the Server
   Installers](../log-analytics/enhanced-inventory/function-app/Deploy/README.md#host-the-server-installers). Run those commands from
   the folder `function-app/Deploy`, and use the package storage account from step 1 of this guide.
5. **Preview the policy** from the same folder, and read the result:

   ```powershell
   ./Deploy-ServerInventoryPolicy.ps1 -ScriptUri $urls[0] -ScriptUriLinux $urls[1] -Scope Subscription -SubscriptionId "YOUR-SUBSCRIPTION-ID" -AssignmentLocation "YOUR-REGION" -WhatIf
   ```

6. **Run it again without `-WhatIf`.** From then on, new servers get the agent. Add `-CreateRemediation` when you want it on the servers
   that you have already.

Whoever can write to the `installers` container can run code as SYSTEM or root on your servers. Keep that list short.

## 8. Open the Workbooks

They're in the resource group, and in the workspace under Workbooks. The main tables show a hash instead of device names until you
choose Show Identifiers. BIOS compliance needs the BIOS catalog from the form.

The coverage workbook compares with Intune, Entra ID and Defender data that this solution does **not** collect, so parts of it stay
empty without those tables. The [workbooks' README](../log-analytics/enhanced-inventory/workbooks/README.md) says which ones.

## Use It with the TOPdesk Asset Sync

The [TOPdesk Asset Sync](topdesk-asset-sync.md) needs an inventory agent, and this can be the one. Use these values in its form:

| Setting | Value |
|---|---|
| Existing workspace | The workspace that you chose here |
| Workstation table | `Workstations_DeviceInventory_v2_CL` |
| Server table | `Servers_DeviceInventory_v2_CL` |

**All column names match**, so there's nothing to rename. That goes for the workstation columns `ManagedDeviceID`, `PCSystemTypeEx`,
`PCSystemType`, `CPUName`, `SystemArchitecture` and `Memory`, and for all server columns that the sync lists, `NetworkAdapters` with
`NetIPv4Adress` and `Volumes` included.

The values have a few differences worth knowing:

- **Laptops** get `Laptop`, not Windows' own `Mobile`, and tablets get `Slate` in `PCSystemTypeEx`. The sync knows both.
- **Cores** on Windows are those of the first processor only. A server with two processors shows half.
- **Architecture** is `x64` on Windows and `x86_64` on Linux.
- **Volumes** on Linux have the mount point as `Drive`.

The match was checked in the code of both, not with live data.

## When Something Goes Wrong

| What you see | What to do |
|---|---|
| The deployment stops at a role assignment | A new role or identity isn't known everywhere yet. Press the button again with the same values |
| `401` or `403` when you publish the code | Update the Azure CLI. The app only accepts your Azure sign-in for publishing, no passwords |
| HTTP 500 for every workstation | The Graph permission isn't active yet, or step 2 wasn't done |
| HTTP 403 for a workstation | Entra ID doesn't know the device, or it's disabled there |
| HTTP 403 for a server | Its subscription isn't allowed, the app can't read the server, or the Arc agent isn't connected. Right after the install on an Azure VM it's normal |
| `does not have the configured SHA-256 value` | The script and the package don't belong together. Copy the value of the file that you uploaded |
| `The module package could not be downloaded` | The address is wrong or has expired |
| No upload at all | Read the log on the device, in the folders listed under [Verify](../log-analytics/enhanced-inventory/deployment/README.md#verify) |

The function's own log is in Application Insights, and names the cause of an HTTP 500.

## Change It Later

**Settings:** press the button again with the same names, and fill in **the whole form** again. It overwrites the app's settings, so a
subscription that you leave out isn't allowed any more. The code stays, and so does the data.

**A new agent version:** raise the version in `EnhancedInventory.psd1`, repeat step 4, and put the new address and SHA-256 value into
the scripts. Intune devices follow at their next run. The policy does **not** update servers that have the agent: see
[Update](../log-analytics/enhanced-inventory/deployment/servers/README.md#update).

**Collect more or less:** the [Solution Map](../log-analytics/enhanced-inventory/docs/Solution-Map.md) lists what has to change together.

**Without the button:** [Deployment With Scripts](../log-analytics/enhanced-inventory/docs/Deployment.md) does the same step by step.

## Remove It

1. **Stop new installs:** remove the assignment in Intune, and the policy assignment `ei-server-inventory`.
2. **Remove the agent** from the devices, as described under
   [Uninstall](../log-analytics/enhanced-inventory/deployment/README.md#uninstall).
3. **Take away the roles** that the app has outside its resource group: on your server subscriptions, and on a workspace that you had
   already. Delete the custom role that starts with *Enhanced Inventory Server Reader* too.
4. **Delete the resource group**, if it holds nothing else. A workspace that the button created goes with it, **with its data**. In an
   existing workspace, the tables stay until you delete them.
