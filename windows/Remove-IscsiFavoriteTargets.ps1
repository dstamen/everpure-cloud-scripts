#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Removes saved (favorite) iSCSI logins so they are not restored at startup.
.DESCRIPTION
    Use this when a Windows host keeps reconnecting to old or duplicate iSCSI targets after a restart.
    Lists the saved logins and asks before removing each one. Sessions that are connected now stay
    connected. After removal the host does not reconnect to those targets on its own.
.PARAMETER TargetName
    Only remove logins for targets matching this name. Wildcards are allowed. Default is all.
.EXAMPLE
    .\Remove-IscsiFavoriteTargets.ps1 -TargetName 'iqn.2010-06.com.purestorage:*' -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param([string]$TargetName = '*')
$ErrorActionPreference = 'Stop'

# iscsicli prints one "Key : Value" block per saved login, starting at "Target Name"
$logins = New-Object System.Collections.Generic.List[object]
$current = $null
foreach ($line in (iscsicli.exe ListPersistentTargets)) {
    if ($line -match '^\s*([^:]+?)\s*:\s*(.*?)\s*$') {
        $key, $value = $Matches[1], $Matches[2]
        if ($key -eq 'Target Name') { $current = @{}; $logins.Add($current) }
        if ($current) { $current[$key] = $value }
    }
}
$logins = @($logins | Where-Object { $_['Target Name'] -like $TargetName })
if (-not $logins) { Write-Host 'No matching favorite targets found.' -ForegroundColor Green; return }
Write-Host "Found $($logins.Count) saved login(s)."

foreach ($login in $logins) {
    $address, $socket = $login['Address and Socket'] -split '\s+'
    $port = if ($login['Port Number'] -match '^\d+$') { $login['Port Number'] } else { '*' }
    if ($PSCmdlet.ShouldProcess("$($login['Target Name']) via ${address}:$socket", 'Remove saved iSCSI login')) {
        $output = iscsicli.exe RemovePersistentTarget $login['Initiator Name'] $login['Target Name'] $port $address $socket
        if ($LASTEXITCODE -ne 0) { Write-Warning "Not removed: $($output -join ' ')" }
    }
}
