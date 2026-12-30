<#
.SYNOPSIS
    Shows which physical Azure zone each logical availability zone maps to, per subscription.
.DESCRIPTION
    Logical zone 1 in one subscription can be a different physical zone in another. Use this to place
    an Everpure Cloud Dedicated array and its hosts in the same physical zone across subscriptions.
    Run Connect-AzAccount first. Every subscription must be in the signed-in tenant.
.PARAMETER SubscriptionId
    One or more subscription IDs. Default is the current subscription.
.EXAMPLE
    .\Get-AzZoneMapping.ps1 -Region centralus, eastus2 | Format-Table
.EXAMPLE
    .\Get-AzZoneMapping.ps1 -Region centralus -SubscriptionId <id1>, <id2> | Export-Csv zones.csv -NoTypeInformation
#>
#Requires -Modules Az.Accounts
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$Region,
    [string[]]$SubscriptionId = (Get-AzContext).Subscription.Id
)
$ErrorActionPreference = 'Stop'

foreach ($id in $SubscriptionId) {
    $response = Invoke-AzRestMethod -Method GET -Path "/subscriptions/$id/locations?api-version=2022-12-01"
    if ($response.StatusCode -ne 200) { Write-Error "Subscription ${id}: HTTP $($response.StatusCode) $($response.Content)" -ErrorAction Continue; continue }
    $locations = ($response.Content | ConvertFrom-Json).value
    foreach ($name in $Region) {
        $mappings = ($locations | Where-Object name -eq $name).availabilityZoneMappings
        if (-not $mappings) { Write-Warning "No availability zones found for '$name' in subscription $id."; continue }
        foreach ($m in $mappings) {
            [pscustomobject]@{ SubscriptionId = $id; Region = $name; LogicalZone = $m.logicalZone; PhysicalZone = $m.physicalZone }
        }
    }
}
