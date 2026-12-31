#
# Module manifest for module 'HelpdeskReporting'
#

@{

RootModule = 'HelpdeskReporting.psm1'

ModuleVersion = '0.1.0'

Author = 'Cody White'

Copyright = 'MIT License. See LICENSE in the repository.'

Description = 'Generates a Service Desk performance archive from TOPdesk and publishes it to a SharePoint document library. One code path produces the monthly, quarterly and annual panels, so the periods cannot drift apart; a facts store keeps published figures frozen and lets the year and top indexes be rebuilt without rereading the reports. Designed to run unattended in Azure Automation on a managed identity, reading TOPdesk credentials from Key Vault and writing to SharePoint over Microsoft Graph.'

PowerShellVersion = '7.4'

FunctionsToExport = 'Get-HelpdeskReportingSetting', 'Connect-HelpdeskReporting',
               'Get-HelpdeskTicket', 'Get-HelpdeskPerson', 'New-HelpdeskPanel',
               'New-HelpdeskIndex', 'Get-HelpdeskReportStyle', 'Publish-HelpdeskReport',
               'Invoke-HelpdeskReportRun', 'Get-HelpdeskDuePeriod',
               'Send-HelpdeskReportNotice',
               'Get-HelpdeskBackfillPeriod'

CmdletsToExport = @()

VariablesToExport = @()

AliasesToExport = @()

PrivateData = @{
    PSData = @{
        Tags = @('TOPdesk', 'SharePoint', 'Reporting', 'ServiceDesk', 'AzureAutomation')
        ProjectUri = 'https://github.com/CodyRWhite/Azure'
        LicenseUri = 'https://github.com/CodyRWhite/Azure/blob/main/LICENSE'
    }
}

}
