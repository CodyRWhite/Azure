function Connect-HelpdeskReporting {
    <#
    .SYNOPSIS
        Establishes the TOPdesk and Microsoft Graph credentials for the session.

    .DESCRIPTION
        Two identities are involved and they are not interchangeable:

          TOPdesk   an operator login plus an application password, held in Key Vault. TOPdesk
                    has no support for federated or managed identity sign-in, so a secret is
                    unavoidable; keeping it in Key Vault means it is never in the runbook.

          Graph     the managed identity itself, used to read Key Vault and to write to
                    SharePoint. Nothing is stored for this one.

        The runbook signs in with Connect-AzAccount -Identity. That is the system-assigned identity
        of the Automation account, or the user-assigned one whose client id is in
        ManagedIdentityClientId.

        Interactively, an existing Az context is reused, so the module can be driven from a
        workstation for a backfill without any of the Automation plumbing.

    .PARAMETER Settings
        Settings object from Get-HelpdeskReportingSetting. Read from config when omitted.

    .PARAMETER ManagedIdentity
        Sign in as the managed identity. The runbook does.

    .PARAMETER TopDeskCredential
        Supplies the TOPdesk operator and application password directly, bypassing Key Vault.
        For local testing only.
    #>
    [CmdletBinding()]
    param(
        [psobject]$Settings,
        [pscredential]$TopDeskCredential,
        [switch]$ManagedIdentity
    )

    if (-not $Settings) { $Settings = Get-HelpdeskReportingSetting }
    Assert-HelpdeskSetting -Settings $Settings
    $script:Config = $Settings

    # --- Azure context --------------------------------------------------------------------
    $clientId = "$(Get-HelpdeskProperty -Object $Settings -Name "ManagedIdentityClientId")".Trim()
    $context = if ($ManagedIdentity) { $null } else { Get-AzContext -ErrorAction SilentlyContinue }
    if (-not $context) {
        if (-not $ManagedIdentity) { throw "Not signed in to Azure. Run Connect-AzAccount first." }
        $identity = if ($clientId) { @{ AccountId = $clientId } } else { @{} }
        Write-Verbose "Signing in with the $(if ($clientId) { "user-assigned" } else { "system-assigned" }) managed identity"
        $null = Connect-AzAccount -Identity @identity -ErrorAction Stop
        $context = Get-AzContext
    }
    # An identity without a role on a subscription signs in without one.
    $subscription = [string](Get-HelpdeskProperty -Object (Get-HelpdeskProperty -Object $context -Name "Subscription") -Name "Name")
    # A sign-in name can be a person's, here and in the TOPdesk login returned below.
    $showNames = Test-HelpdeskShowPersonName -Settings $Settings
    $account = if ($showNames) { $context.Account.Id } else { "(hidden)" }
    Write-Verbose "Azure context: $account in $subscription"

    # --- TOPdesk credentials ---------------------------------------------------------------
    if ($TopDeskCredential) {
        $operator = $TopDeskCredential.UserName
        $password = $TopDeskCredential.GetNetworkCredential().Password
    }
    else {
        $operator = Get-HelpdeskSecretValue -VaultName $Settings.KeyVaultName -SecretName $Settings.TopDeskUserSecret
        $password = Get-HelpdeskSecretValue -VaultName $Settings.KeyVaultName -SecretName $Settings.TopDeskPasswordSecret
    }
    if (-not $operator -or -not $password) {
        throw "TOPdesk credentials could not be read from Key Vault $($Settings.KeyVaultName)."
    }

    $pair = "{0}:{1}" -f $operator, $password
    $script:TopDeskAuth = "Basic " + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pair))
    $script:TopDeskBase = "https://" + $Settings.TopDeskHost.TrimEnd("/").Replace("https://", "").Replace("http://", "")

    # Prove the credential now rather than half way through a pull. A 401 here is a bad or
    # expired application password; a 403 is an operator without the reporting permission.
    $probe = Invoke-TopDeskRequest -Path "/tas/api/incidents?page_size=1"
    if ($null -eq $probe) {
        throw "TOPdesk returned no incidents at all for the probe request. Check the operator's filters."
    }

    [pscustomobject]@{
        TopDeskHost = $Settings.TopDeskHost
        Operator    = if ($showNames) { $operator } else { "(hidden)" }
        Account     = $account
        Subscription = $subscription
    }
}
