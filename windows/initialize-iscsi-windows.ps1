#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Checks or applies the iSCSI and MPIO best practices for Everpure Cloud Dedicated on Windows
    Server, and connects the server to its iSCSI targets.
.DESCRIPTION
    Pick one mode:
      Check          Shows each setting next to the recommended value. Changes nothing. The default.
      BestPractices  Installs MPIO, starts the iSCSI service and fixes the settings that differ.
      Targets        Adds the iSCSI target portals, opens the sessions that are missing and makes sure
                     their logins are saved, so they come back after a restart.
    On a new server:
      1. Run BestPractices and restart. If it installed MPIO, run it again and restart again.
      2. On the array, create a host with the server IQN that BestPractices prints, and connect a volume.
      3. Run Targets. The array refuses the login until step 2 is done.
    All modes are safe to run again. The script never logs in to the array.
    Settings: https://support.everpuredata.com/r/everpure-cloud-dedicated-azure/setting-up-multipathing-with-microsoft-mpio
.PARAMETER Mode
    Check, BestPractices or Targets. Default Check.
.PARAMETER TargetIp
    iSCSI IP addresses of the array, one per controller. Required for Targets. With Check, also
    tests that each address answers and counts its sessions and saved logins.
.PARAMETER SessionsPerTarget
    iSCSI sessions to open to each target IP. Default 2. The best number depends on the workload.
.PARAMETER InitiatorAddress
    Local IP to use for iSCSI. By default, the IP Windows uses to reach the target.
.PARAMETER DiskTimeout
    Recommended disk timeout in seconds. Default 240.
.PARAMETER LinkDownTime
    Recommended iSCSI link down time in seconds. Default 180.
.EXAMPLE
    .\initialize-iscsi-windows.ps1
    Checks the settings and changes nothing.
.EXAMPLE
    .\initialize-iscsi-windows.ps1 -Mode BestPractices
.EXAMPLE
    .\initialize-iscsi-windows.ps1 -Mode Targets -TargetIp 10.0.1.10, 10.0.1.11
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Check', 'BestPractices', 'Targets')][string]$Mode = 'Check',
    [ipaddress[]]$TargetIp,
    [ValidateRange(1, 16)][int]$SessionsPerTarget = 2,
    [ipaddress]$InitiatorAddress,
    [ValidateRange(60, 600)][int]$DiskTimeout = 240,
    [ValidateRange(15, 600)][int]$LinkDownTime = 180
)
$ErrorActionPreference = 'Stop'
$targets = @($TargetIp | Where-Object { $_ } | ForEach-Object { $_.IPAddressToString } | Select-Object -Unique)
if ($Mode -eq 'Targets' -and -not $targets) { throw 'Targets mode needs -TargetIp.' }

function Test-MpioInstalled { (Get-WindowsFeature Multipath-IO).InstallState -eq 'Installed' }

function New-Setting([string]$Name, $Current, $Recommended, [scriptblock]$Fix) {
    [pscustomobject]@{ Setting = $Name; Current = $Current; Recommended = $Recommended; OK = "$Current" -eq "$Recommended"; Fix = $Fix }
}

function Get-Setting {
    $service = Get-Service MSiSCSI
    New-Setting 'iSCSI service' "$($service.Status), $($service.StartType)" 'Running, Automatic' {
        Set-Service MSiSCSI -StartupType Automatic
        Start-Service MSiSCSI
    }

    $diskKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Disk'
    New-Setting 'Disk timeout' (Get-ItemProperty $diskKey).TimeOutValue $DiskTimeout {
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Disk' -Name TimeOutValue -Value $DiskTimeout -Type DWord
    }

    $linkKey = Get-LinkDownKey
    $linkValue = if ($linkKey) { (Get-ItemProperty $linkKey).LinkDownTime }
    New-Setting 'iSCSI LinkDownTime' $linkValue $LinkDownTime {
        $key = Get-LinkDownKey
        if (-not $key) { throw 'Microsoft iSCSI Initiator not found in the registry.' }
        Set-ItemProperty $key -Name LinkDownTime -Value $LinkDownTime -Type DWord
    }

    if (-not (Test-MpioInstalled)) { return New-Setting 'Multipath-IO feature' 'Not installed' 'Installed' }

    New-Setting 'MPIO claims iSCSI disks' ([bool](Get-MSDSMAutomaticClaimSettings).iSCSI) $true {
        Enable-MSDSMAutomaticClaim -BusType iSCSI -Confirm:$false
    }
    $listed = @(Get-MSDSMSupportedHW | Where-Object { "$($_.VendorId)".Trim() -eq 'PURE' -and "$($_.ProductId)".Trim() -eq 'FlashArray' }).Count -gt 0
    New-Setting 'PURE FlashArray in MPIO' $listed $true { New-MSDSMSupportedHW -VendorId PURE -ProductId FlashArray }
    New-Setting 'Default load balance policy' (Get-MSDSMGlobalDefaultLoadBalancePolicy) 'LQD' { Set-MSDSMGlobalDefaultLoadBalancePolicy -Policy LQD }

    # Get-MPIOSetting returns text, not properties, on Windows Server 2016, so read the registry values it reads
    $onOff = @{ '0' = 'Disabled'; '1' = 'Enabled' }
    New-Setting 'Custom path recovery' $onOff["$(Get-MpioValue UseCustomPathRecoveryInterval)"] 'Enabled' { Set-MPIOSetting -CustomPathRecovery Enabled -WarningAction SilentlyContinue }
    New-Setting 'Path recovery interval' (Get-MpioValue PathRecoveryInterval) 20 { Set-MPIOSetting -NewPathRecoveryInterval 20 -WarningAction SilentlyContinue }
    New-Setting 'PDO remove period' (Get-MpioValue PDORemovePeriod) 120 { Set-MPIOSetting -NewPDORemovePeriod 120 -WarningAction SilentlyContinue }
    New-Setting 'Path verification' $onOff["$(Get-MpioValue PathVerifyEnabled)"] 'Enabled' { Set-MPIOSetting -NewPathVerificationState Enabled -WarningAction SilentlyContinue }
}

# MPIO settings are under msdsm once they are changed, and under mpio before that
function Get-MpioValue([string]$Name) {
    foreach ($service in 'msdsm', 'mpio') {
        $value = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$service\Parameters" -ErrorAction SilentlyContinue).$Name
        if ($null -ne $value) { return $value }
    }
}

# The server IQN can only be read while the iSCSI service runs
function Get-ServerIqn {
    if ((Get-Service MSiSCSI).Status -ne 'Running') { return }
    (Get-InitiatorPort | Where-Object ConnectionType -eq 'iSCSI' | Select-Object -First 1).NodeAddress
}

function Show-ArrayStep {
    $serverIqn = Get-ServerIqn
    if ($serverIqn) { Write-Host "Before Targets: on the array, create a host with the IQN $serverIqn and connect a volume." -ForegroundColor Cyan }
}

# Registry key that holds LinkDownTime for the Microsoft iSCSI Initiator
function Get-LinkDownKey {
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e97b-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue |
        Where-Object { $_.GetValue('DriverDesc') -eq 'Microsoft iSCSI Initiator' } |
        Select-Object -First 1 | ForEach-Object { Join-Path $_.PSPath 'Parameters' }
}

function Test-Target([string]$Ip) {
    Test-NetConnection -ComputerName $Ip -Port 3260 -InformationLevel Quiet -WarningAction SilentlyContinue
}

function Get-SessionCount([string]$Ip) {
    @(Get-IscsiSession | Where-Object IsConnected | Get-IscsiConnection | Where-Object TargetAddress -eq $Ip).Count
}

# Logins that Windows saved. These, not the open sessions, decide what comes back after a restart.
function Get-SavedCount([string]$Ip) {
    try { $saved = @(Get-CimInstance -Namespace root\wmi -ClassName MSiSCSIInitiator_PersistentLoginClass -ErrorAction Stop) }
    catch { throw "Cannot read the saved iSCSI logins: $($_.Exception.Message)" }
    @($saved | Where-Object { $_.TargetPortal.Address -eq $Ip }).Count
}

if ($Mode -eq 'Check') {
    $results = @(Get-Setting)
    foreach ($ip in $targets) {
        $results += New-Setting "Target $ip answers on port 3260" (Test-Target $ip) $true
        $count = Get-SessionCount $ip
        $results += New-Setting "Sessions to $ip" $count $SessionsPerTarget
        $results[-1].OK = $count -ge $SessionsPerTarget
        $count = Get-SavedCount $ip
        $results += New-Setting "Saved logins to $ip" $count $SessionsPerTarget
        $results[-1].OK = $count -ge $SessionsPerTarget
    }
    $results | Select-Object Setting, Current, Recommended, OK
    $bad = @($results | Where-Object { -not $_.OK }).Count
    if ($bad) { Write-Warning "$bad of $($results.Count) checks do not match the recommendation." }
    else { Write-Host "All $($results.Count) checks match the recommendation." -ForegroundColor Green }
    return
}

if ($Mode -eq 'BestPractices') {
    if (-not (Test-MpioInstalled) -and $PSCmdlet.ShouldProcess('Multipath-IO', 'Install Windows feature')) {
        Write-Host 'Installing Multipath-IO...' -ForegroundColor Cyan
        # The MPIO settings cannot all be read or changed until the server restarts
        Install-WindowsFeature Multipath-IO -WarningAction SilentlyContinue | Out-Null
        Write-Warning 'Restart the server to finish installing Multipath-IO, then run this mode again.'
        return
    }
    $restart = $false
    foreach ($setting in Get-Setting) {
        if ($setting.OK) { Write-Host "OK      $($setting.Setting) = $($setting.Current)" -ForegroundColor Green; continue }
        Write-Host "CHANGE  $($setting.Setting): '$($setting.Current)' to '$($setting.Recommended)'" -ForegroundColor Yellow
        if ($setting.Fix -and $PSCmdlet.ShouldProcess($setting.Setting, "Set to $($setting.Recommended)")) {
            & $setting.Fix | Out-Null
            if ($setting.Setting -ne 'iSCSI service') { $restart = $true }
        }
    }
    Show-ArrayStep
    if ($restart) { Write-Warning 'Restart the server to apply the changes, then run Check.' }
    return
}

# Targets
$notReady = @(Get-Setting | Where-Object { -not $_.OK })
if ($notReady.Setting -match '^(iSCSI service|Multipath-IO feature|MPIO claims iSCSI disks)$') {
    throw 'MPIO or the iSCSI service is not ready. Run -Mode BestPractices and restart first.'
}
if ($notReady) { Write-Warning "These settings do not match the recommendation: $($notReady.Setting -join ', ')." }
$down = @($targets | Where-Object { -not (Test-Target $_) })
if ($down) { throw "No answer on port 3260 from $($down -join ', '). No sessions were opened." }

foreach ($ip in $targets) {
    $missing = $SessionsPerTarget - (Get-SessionCount $ip)
    if ($missing -le 0) { Write-Host "OK      Sessions to $ip are already open." -ForegroundColor Green; continue }
    $source = if ($InitiatorAddress) { $InitiatorAddress.IPAddressToString }
    else { (Find-NetRoute -RemoteIPAddress $ip | Where-Object IPAddress | Select-Object -First 1).IPAddress }
    if (-not $PSCmdlet.ShouldProcess($ip, "Open $missing iSCSI sessions from $source")) { continue }

    if (-not (Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq $ip)) {
        New-IscsiTargetPortal -TargetPortalAddress $ip -InitiatorPortalAddress $source -ErrorAction Stop | Out-Null
    }
    # Windows lists a target only under the first portal that found it, so look at every address given, then at all targets
    $found = Get-IscsiTargetPortal | Where-Object TargetPortalAddress -in $targets | Get-IscsiTarget -ErrorAction SilentlyContinue
    if (-not $found) { $found = Get-IscsiTarget }
    $iqn = @($found | Where-Object NodeAddress -like 'iqn.2010-06.com.purestorage:flasharray*' |
        Select-Object -ExpandProperty NodeAddress -Unique)
    if ($iqn.Count -ne 1) { throw "Expected one Everpure target behind $ip, found $($iqn.Count)." }

    Write-Host "Opening $missing sessions from $source to $ip..." -ForegroundColor Cyan
    for ($i = 1; $i -le $missing; $i++) {
        try {
            Connect-IscsiTarget -NodeAddress $iqn[0] -TargetPortalAddress $ip -InitiatorPortalAddress $source -IsMultipathEnabled $true -IsPersistent $true -ReportToPnP $true -ErrorAction Stop | Out-Null
        }
        catch {
            throw "Login to $ip failed: $($_.Exception.Message) On the array, check that a host with the IQN $(Get-ServerIqn) exists and has a volume connected, then run Targets again."
        }
    }
}

# Windows sometimes opens a session without saving its login and reports no error, so check the saved logins
for ($try = 1; $try -le 5; $try++) {
    foreach ($ip in $targets) {
        $unsaved = $SessionsPerTarget - (Get-SavedCount $ip)
        # With -WhatIf, the sessions that would be opened above would also be saved
        if ($WhatIfPreference) { $unsaved -= [Math]::Max(0, $SessionsPerTarget - (Get-SessionCount $ip)) }
        if ($unsaved -le 0 -or -not $PSCmdlet.ShouldProcess($ip, "Save $unsaved iSCSI logins")) { continue }
        Write-Host "Saving $unsaved logins to $ip..." -ForegroundColor Cyan
        $session = Get-IscsiSession | Where-Object { $_.IsConnected -and ($_ | Get-IscsiConnection).TargetAddress -eq $ip } | Select-Object -First 1
        for ($i = 1; $i -le $unsaved; $i++) {
            Register-IscsiSession -SessionIdentifier $session.SessionIdentifier -IsMultipathEnabled $true -ErrorAction Stop | Out-Null
        }
    }
    $notSaved = @($targets | Where-Object { (Get-SavedCount $_) -lt $SessionsPerTarget })
    if ($WhatIfPreference -or -not $notSaved) { break }
}
if ($WhatIfPreference) { return }
Update-HostStorageCache
if ($notSaved) { throw "The sessions are open, but Windows did not save all logins to $($notSaved -join ', '). They will not all come back after a restart. Run Targets again." }
Write-Host "Windows saved $SessionsPerTarget logins to each target IP." -ForegroundColor Green
