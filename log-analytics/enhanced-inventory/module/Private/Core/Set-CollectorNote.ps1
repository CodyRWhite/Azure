function Set-CollectorNote {
    <#
    .SYNOPSIS
        Says why the running collector returns less than it could, without calling it an error.

    .DESCRIPTION
        Writes the message to the log and keeps it for Invoke-Collector, which puts it in the Note
        field of the collector's status record in CollectionMetadata.

    .PARAMETER Message
        The reason, as one sentence.

    .PARAMETER Component
        Component label for the log.

    .NOTES
        Author : Enhanced Inventory contributors
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]
        $Message,

        [Parameter(Mandatory = $true)]
        [string]
        $Component
    )

    Write-Log -Message $Message -Component $Component
    $script:EnhancedInventoryCollectorNote = $Message
}
