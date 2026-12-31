function Get-HelpdeskPerson {
    <#
    .SYNOPSIS
        Pulls the TOPdesk person register, which supplies the per-head denominators.

    .DESCRIPTION
        The register can hold two populations that must not be added together: staff, who have
        both a site and a network login, and external contacts, who have neither. Dividing ticket
        volume by the whole register would understate load per head, so only people with a login
        AND a site count as staff.

        This endpoint answers 204 past the end of the feed exactly as the incidents endpoint
        does, so the same paging rules apply.
    #>
    [CmdletBinding()]
    param()

    $collected = [System.Collections.Generic.List[object]]::new()
    $offset = 0
    while ($true) {
        $path = "/tas/api/persons?page_size={0}&start={1}" -f $script:PageSize, $offset
        $result = Invoke-TopDeskRequest -Path $path -PassThruStatus
        if ($null -eq $result) { break }
        $batch = @($result.Body)
        if ($batch.Count -eq 0) { break }
        foreach ($person in $batch) { $collected.Add($person) }
        if ($result.Status -eq 200) { break }
        $offset += $script:PageSize
        if ($offset -gt 100000) { throw "Paged past 100,000 persons. The feed is not terminating." }
    }

    $rows = foreach ($person in $collected) {
        [pscustomobject]@{
            Name     = Get-HelpdeskName $person
            Branch   = Get-HelpdeskName (Get-HelpdeskProperty -Object $person -Name "branch")
            Login    = [string](Get-HelpdeskProperty -Object $person -Name "networkLoginName" -Default "")
            Email    = [string](Get-HelpdeskProperty -Object $person -Name "email" -Default "")
            Archived = [bool](Get-HelpdeskProperty -Object $person -Name "archived" -Default $false)
        }
    }
    $rows = @($rows)
    Write-Verbose ("persons: {0} total, {1} staff with a site and a login" -f $rows.Count,
        @($rows | Where-Object { $_.Branch -and $_.Login }).Count)
    return $rows
}
