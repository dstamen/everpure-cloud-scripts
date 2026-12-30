#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Disconnects iSCSI sessions that are not bound to a specific initiator IP (0.0.0.0).
.DESCRIPTION
    Use this to clean up extra sessions that were opened without choosing an initiator IP.
    Lists the sessions first and asks before disconnecting. A target is skipped if it has no other
    connected session, so this never removes the last path to a target.
    Saved (favorite) logins come back after a restart. Use Remove-IscsiFavoriteTargets.ps1 for those.
.EXAMPLE
    .\Remove-UnboundIscsiSessions.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param()
$ErrorActionPreference = 'Stop'

$sessions = foreach ($s in Get-IscsiSession) {
    $source = @($s | Get-IscsiConnection | ForEach-Object { $_.InitiatorAddress } | Sort-Object -Unique)
    [pscustomobject]@{ Target = $s.TargetNodeAddress; SessionIdentifier = $s.SessionIdentifier; Source = $source -join ','; Connected = $s.IsConnected; Unbound = '0.0.0.0' -in $source }
}
if (-not ($sessions | Where-Object Unbound)) { Write-Host 'No unbound iSCSI sessions found.' -ForegroundColor Green; return }

foreach ($group in $sessions | Group-Object Target) {
    $unbound = @($group.Group | Where-Object Unbound)
    if (-not $unbound) { continue }
    if (-not ($group.Group | Where-Object { $_.Connected -and -not $_.Unbound })) {
        Write-Warning "Skipping $($group.Name): every connected session is unbound. Add sessions bound to an initiator IP first."
        continue
    }
    $unbound | Format-Table SessionIdentifier, Source, Connected | Out-Host
    foreach ($s in $unbound) {
        if ($PSCmdlet.ShouldProcess("$($s.SessionIdentifier) to $($s.Target)", 'Disconnect iSCSI session')) {
            Disconnect-IscsiTarget -SessionIdentifier $s.SessionIdentifier -Confirm:$false
        }
    }
}
