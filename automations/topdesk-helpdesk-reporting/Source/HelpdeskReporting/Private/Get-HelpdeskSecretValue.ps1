function Get-HelpdeskSecretValue {
    <#
    .SYNOPSIS
        Reads one Key Vault secret as plain text, over REST.

    .DESCRIPTION
        REST rather than Get-AzKeyVaultSecret, deliberately. The only module this module needs
        is then Az.Accounts, for the token and nothing else: no Az.KeyVault, no
        Microsoft.Graph.Authentication, no version pinning against whatever rollup happens to
        be imported into the Automation account. It also behaves identically on a workstation
        that has never had Az.KeyVault installed.

        A 403 on a freshly granted identity is usually not a missing role. A newly assigned
        role can take hours to reach a managed identity's token, so the message says so rather
        than sending the reader to re-check a grant that is already correct.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$SecretName
    )

    $token = Get-HelpdeskAccessToken -Resource "https://vault.azure.net"
    $uri = "https://{0}.vault.azure.net/secrets/{1}?api-version=7.4" -f $VaultName, [uri]::EscapeDataString($SecretName)

    try {
        $response = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $token" } -Method Get -ErrorAction Stop
    }
    catch {
        $failure = Get-HelpdeskHttpFailure -ErrorRecord $_
        $status = $failure.Status
        $hint = switch ($status) {
            403 { "The identity has no Key Vault Secrets User role on this secret, or the role was assigned too recently to be in the token yet - that can take hours." }
            404 { "The vault or the secret does not exist under that name." }
            401 { "The token was rejected. Check that the right identity is signed in." }
            default { $failure.Detail }
        }
        throw "Could not read secret '$SecretName' from vault '$VaultName' (HTTP $status). $hint"
    }

    if (-not $response.value) { throw "Secret '$SecretName' returned no value." }
    return [string]$response.value
}

function Get-HelpdeskAccessToken {
    <#
    .SYNOPSIS
        Gets an access token for a resource from the current Azure context.

    .DESCRIPTION
        Get-AzAccessToken changed its return shape: up to Az.Accounts 2.x the token is a plain
        string on .Token, from 3.x onward it is a SecureString unless -AsPlainText is passed,
        and -AsPlainText does not exist on the older builds. Both are handled because the
        bundled rollup in Automation and whatever is on a workstation are rarely the same.

        Tokens are cached per resource until two minutes before expiry. A long backfill can
        otherwise ask for a Graph token hundreds of times.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Resource
    )

    if (-not $script:GraphToken) { $script:GraphToken = @{} }
    $cached = $script:GraphToken[$Resource]
    if ($cached -and $cached.Expires -gt (Get-Date).AddMinutes(2)) {
        return $cached.Token
    }

    $raw = Get-AzAccessToken -ResourceUrl $Resource -ErrorAction Stop
    $value = $raw.Token
    if ($value -is [System.Security.SecureString]) {
        $value = [System.Net.NetworkCredential]::new("", $value).Password
    }

    $expires = (Get-Date).AddMinutes(50)
    if ($raw.PSObject.Properties.Name -contains "ExpiresOn" -and $raw.ExpiresOn) {
        $expires = ([datetimeoffset]$raw.ExpiresOn).LocalDateTime
    }
    $script:GraphToken[$Resource] = @{ Token = [string]$value; Expires = $expires }
    return [string]$value
}
