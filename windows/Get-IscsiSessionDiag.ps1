#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Collects read-only diagnostics to investigate iSCSI session growth on Windows.

.DESCRIPTION
    Gathers iSCSI session, persistent login, MPIO, network, automation and event log
    data to help find why the number of iSCSI sessions per target increases over time.

    This script does NOT change any configuration. It only reads settings and logs.
    The only network activity is a few ping packets and a TCP port check from the
    host's iSCSI IPs to the target portals already in use (skip with -SkipNetworkTests).

    Collected data includes hostname, IP addresses, iSCSI IQNs, installed software
    names, scheduled task names and System event log entries related to iSCSI, MPIO,
    disk and service state. Review the output folder before sending if needed.

    Output is written to a folder and zipped. Send the zip file back to support.

.PARAMETER OutputPath
    Folder to write results to. Defaults to the current user's Desktop.

.PARAMETER EventDays
    How many days of event logs to collect. Default 30.

.PARAMETER SkipNetworkTests
    Skip the ping / TCP tests to the target portals.

.EXAMPLE
    .\Get-IscsiSessionDiag.ps1

.EXAMPLE
    .\Get-IscsiSessionDiag.ps1 -EventDays 90
#>
[CmdletBinding()]
param(
    [string]$OutputPath = [Environment]::GetFolderPath('Desktop'),
    [ValidateRange(1, 365)][int]$EventDays = 30,
    [switch]$SkipNetworkTests
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$scriptVersion = '1.0'

#region Setup
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$computer = $env:COMPUTERNAME
if (-not $OutputPath -or -not (Test-Path $OutputPath)) { $OutputPath = $env:TEMP }
$outDir = Join-Path $OutputPath "iSCSI-Diag-$computer-$stamp"
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$errorLog = Join-Path $outDir 'errors.log'
$findings = New-Object System.Collections.Generic.List[string]
$eventStart = (Get-Date).AddDays(-$EventDays)
$ipv4Pattern = '^\d{1,3}(\.\d{1,3}){3}$'

try { Start-Transcript -Path (Join-Path $outDir 'transcript.txt') -Force | Out-Null } catch { }

function Write-Step([string]$Message) {
    Write-Host "[$(Get-Date -Format HH:mm:ss)] $Message" -ForegroundColor Cyan
}

function Add-Finding([ValidateSet('WARN', 'INFO', 'OK')][string]$Level, [string]$Message) {
    $findings.Add("[$Level] $Message")
    $color = switch ($Level) { 'WARN' { 'Yellow' } 'INFO' { 'Gray' } 'OK' { 'Green' } }
    Write-Host "    [$Level] $Message" -ForegroundColor $color
}

function Write-ErrorLog([string]$Section, $ErrorRecord) {
    "[$(Get-Date -Format s)] [$Section] $($ErrorRecord.Exception.Message)" | Out-File $errorLog -Append -Encoding utf8
}

# Runs a command, saves the result as .csv and .txt (or .txt only), and returns the data.
function Save-Data {
    param([string]$Name, [scriptblock]$Command, [switch]$TextOnly)
    try {
        $data = & $Command
        if ($TextOnly) {
            $data | Out-File (Join-Path $outDir "$Name.txt") -Encoding utf8 -Width 4096
        }
        elseif ($data) {
            $clean = $data | Select-Object * -ExcludeProperty CimClass, CimInstanceProperties, CimSystemProperties, PSComputerName, PSShowComputerName, PSPath, PSParentPath, PSChildName, PSDrive, PSProvider
            $clean | Export-Csv (Join-Path $outDir "$Name.csv") -NoTypeInformation -Encoding UTF8
            $clean | Format-List * | Out-File (Join-Path $outDir "$Name.txt") -Encoding utf8 -Width 4096
        }
        return $data
    }
    catch {
        Write-ErrorLog $Name $_
        return $null
    }
}

function Get-RegistryValues([string]$Path) {
    if (-not (Test-Path $Path)) { return }
    $props = Get-ItemProperty -Path $Path -ErrorAction SilentlyContinue
    foreach ($p in $props.PSObject.Properties) {
        if ($p.Name -notlike 'PS*') {
            [pscustomobject]@{ Key = $Path; Name = $p.Name; Value = ($p.Value -join ',') }
        }
    }
}
#endregion

try {
    Write-Host "iSCSI session diagnostics v$scriptVersion" -ForegroundColor White
    Write-Host "Output folder: $outDir`n" -ForegroundColor White

    #region System
    Write-Step 'Collecting system information'
    $sysInfo = Save-Data 'system-info' {
        $os = Get-CimInstance Win32_OperatingSystem
        $cs = Get-CimInstance Win32_ComputerSystem
        [pscustomobject]@{
            ComputerName  = $computer
            Domain        = $cs.Domain
            Manufacturer  = $cs.Manufacturer
            Model         = $cs.Model
            OS            = $os.Caption
            Version       = $os.Version
            Build         = $os.BuildNumber
            LastBoot      = $os.LastBootUpTime
            UptimeDays    = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalDays, 2)
            CollectedAt   = Get-Date
            PSVersion     = $PSVersionTable.PSVersion.ToString()
            EventDays     = $EventDays
            ScriptVersion = $scriptVersion
        }
    }
    Save-Data 'hotfixes' { Get-HotFix | Select-Object HotFixID, Description, InstalledOn } | Out-Null
    #endregion

    #region iSCSI service and initiator
    Write-Step 'Collecting iSCSI initiator configuration'
    Save-Data 'iscsi-service' { Get-CimInstance Win32_Service -Filter "Name='MSiSCSI'" | Select-Object Name, DisplayName, State, StartMode, ProcessId } | Out-Null

    $initPorts = @(Save-Data 'initiator-ports' { Get-InitiatorPort })
    $iqn = ($initPorts | Where-Object { $_.ConnectionType -eq 'iSCSI' } | Select-Object -First 1).NodeAddress

    if ($iqn -match '^iqn\.1991-05\.com\.microsoft:(.+)$') {
        $iqnHost = $Matches[1].Split('.')[0]
        if ($iqnHost -ne $computer) {
            Add-Finding WARN "Initiator IQN '$iqn' does not match hostname '$computer'. This host may be a clone or was renamed. If another host uses the same IQN, the target sees both as one initiator."
        }
        else {
            Add-Finding OK "Initiator IQN matches hostname ($iqn)."
        }
    }
    elseif ($iqn) {
        Add-Finding INFO "Custom initiator IQN in use ($iqn). Confirm no other host uses the same IQN."
    }

    $initiatorParams = @(Save-Data 'initiator-registry-params' {
        $classKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4D36E97B-E325-11CE-BFC1-08002BE10318}'
        Get-ChildItem $classKey -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($p.DriverDesc -eq 'Microsoft iSCSI Initiator') {
                Get-RegistryValues (Join-Path $_.PSPath 'Parameters')
            }
        }
    })

    Save-Data 'storage-timeouts-registry' {
        Get-RegistryValues 'HKLM:\SYSTEM\CurrentControlSet\Services\Disk'
        Get-RegistryValues 'HKLM:\SYSTEM\CurrentControlSet\Services\mpio\Parameters'
        Get-RegistryValues 'HKLM:\SYSTEM\CurrentControlSet\Services\msdsm\Parameters'
    } | Out-Null
    #endregion

    #region iSCSI portals, targets, sessions
    Write-Step 'Collecting iSCSI portals, targets and sessions'
    $portals = @(Save-Data 'iscsi-target-portals' { Get-IscsiTargetPortal })
    Save-Data 'iscsi-targets' { Get-IscsiTarget } | Out-Null
    Save-Data 'iscsi-connections' { Get-IscsiConnection } | Out-Null

    $sessions = @(Save-Data 'iscsi-sessions' { Get-IscsiSession })

    $sessionDetail = @(foreach ($s in $sessions) {
        $conns = @(Get-IscsiConnection -IscsiSession $s -ErrorAction SilentlyContinue)
        [pscustomobject]@{
            TargetNodeAddress       = $s.TargetNodeAddress
            InitiatorAddress        = (@($conns | ForEach-Object { $_.InitiatorAddress }) | Sort-Object -Unique) -join ';'
            TargetIP                = (@($conns | ForEach-Object { $_.TargetAddress }) | Sort-Object -Unique) -join ';'
            TargetPort              = (@($conns | ForEach-Object { $_.TargetPortNumber }) | Sort-Object -Unique) -join ';'
            IsConnected             = $s.IsConnected
            IsPersistent            = $s.IsPersistent
            NumberOfConnections     = $s.NumberOfConnections
            SessionIdentifier       = $s.SessionIdentifier
            InitiatorSideIdentifier = $s.InitiatorSideIdentifier
            TargetSideIdentifier    = $s.TargetSideIdentifier
            InitiatorPortalAddress  = $s.InitiatorPortalAddress
        }
    })
    $sessionDetail | Export-Csv (Join-Path $outDir 'iscsi-session-detail.csv') -NoTypeInformation -Encoding UTF8

    # Per target summary
    $perTarget = @($sessionDetail | Group-Object TargetNodeAddress | ForEach-Object {
        $paths = @($_.Group | ForEach-Object { "$($_.InitiatorAddress)->$($_.TargetIP)" } | Sort-Object -Unique)
        [pscustomobject]@{
            Target      = $_.Name
            Sessions    = $_.Count
            UniquePaths = $paths.Count
            Connected   = @($_.Group | Where-Object { $_.IsConnected }).Count
            Persistent  = @($_.Group | Where-Object { $_.IsPersistent }).Count
        }
    })
    $perTarget | Export-Csv (Join-Path $outDir 'iscsi-sessions-per-target.csv') -NoTypeInformation -Encoding UTF8

    if ($sessions.Count -eq 0) {
        Add-Finding WARN 'No iSCSI sessions found on this host.'
    }

    foreach ($t in $perTarget) {
        if ($t.Sessions -gt $t.UniquePaths) {
            Add-Finding WARN "Target $($t.Target): $($t.Sessions) sessions over $($t.UniquePaths) unique paths. More than one session uses the same initiator IP and target IP."
        }
        if ($t.Connected -lt $t.Sessions) {
            Add-Finding WARN "Target $($t.Target): $($t.Sessions - $t.Connected) session(s) are not connected (stale or reconnecting)."
        }
    }

    # Sessions that share the same target + initiator IP + target IP
    $dupes = @($sessionDetail | Group-Object TargetNodeAddress, InitiatorAddress, TargetIP | Where-Object { $_.Count -gt 1 })
    if ($dupes.Count -gt 0) {
        $dupes | ForEach-Object {
            $count = $_.Count
            $_.Group | Select-Object @{ n = 'DuplicateCount'; e = { $count } }, *
        } | Export-Csv (Join-Path $outDir 'iscsi-duplicate-sessions.csv') -NoTypeInformation -Encoding UTF8
    }
    elseif ($sessions.Count -gt 0) {
        Add-Finding OK 'No duplicate sessions on the same initiator IP / target IP pair.'
    }

    foreach ($p in $portals) {
        if (-not $p.InitiatorPortalAddress) {
            Add-Finding INFO "Discovery portal $($p.TargetPortalAddress):$($p.TargetPortalPortNumber) uses the Default initiator IP (not bound to a specific NIC)."
        }
    }
    #endregion

    #region iscsicli and persistent logins
    Write-Step 'Collecting iscsicli output and persistent logins'
    foreach ($cmd in 'SessionList', 'ListTargetPortals', 'ListTargets', 'ListiSNSServers', 'ListInitiators') {
        Save-Data "iscsicli-$cmd" { & iscsicli.exe $cmd 2>&1 } -TextOnly | Out-Null
    }

    $persistRaw = (& iscsicli.exe ListPersistentTargets 2>&1) | Out-String
    $persistRaw | Out-File (Join-Path $outDir 'iscsicli-ListPersistentTargets.txt') -Encoding utf8

    # Parse "Key : Value" blocks. Each block starts at "Target Name".
    $persist = New-Object System.Collections.Generic.List[object]
    $current = $null
    foreach ($line in ($persistRaw -split "`r?`n")) {
        if ($line -match '^\s*([^:]+?)\s*:\s*(.*)$') {
            $key = $Matches[1].Trim()
            $val = $Matches[2].Trim()
            if ($key -eq 'Target Name') {
                if ($current) { $persist.Add([pscustomobject]$current) }
                $current = [ordered]@{}
            }
            if ($null -ne $current) { $current[$key] = $val }
        }
    }
    if ($current) { $persist.Add([pscustomobject]$current) }
    $persist | Export-Csv (Join-Path $outDir 'iscsi-persistent-targets.csv') -NoTypeInformation -Encoding UTF8

    $persistDupes = @($persist | Group-Object { "$($_.'Target Name')|$($_.'Address and Socket')|$($_.'Initiator Name')|$($_.'Port Number')" } | Where-Object { $_.Count -gt 1 })
    if ($persistDupes.Count -gt 0) {
        foreach ($d in $persistDupes) {
            $first = $d.Group[0]
            Add-Finding WARN "Persistent login is registered $($d.Count) times: $($first.'Target Name') via $($first.'Address and Socket'). Every copy is restored at boot or iSCSI service restart."
        }
    }
    elseif ($persist.Count -gt 0) {
        Add-Finding OK "No duplicate persistent logins ($($persist.Count) total)."
    }

    $anyPort = @($persist | Where-Object { $_.'Port Number' -match 'Any' })
    if ($anyPort.Count -gt 0) {
        Add-Finding INFO "$($anyPort.Count) persistent login(s) are not bound to a specific initiator port/IP. Windows picks the path at login time."
    }

    foreach ($t in $perTarget) {
        $pc = @($persist | Where-Object { $_.'Target Name' -eq $t.Target }).Count
        if ($pc -gt 0 -and $pc -ne $t.Sessions) {
            Add-Finding INFO "Target $($t.Target): $($t.Sessions) active sessions vs $pc persistent logins."
        }
    }
    #endregion

    #region MPIO and disks
    Write-Step 'Collecting MPIO and disk information'
    Save-Data 'mpio-feature' { Get-WindowsFeature -Name Multipath-IO -ErrorAction Stop | Select-Object Name, InstallState } | Out-Null
    Save-Data 'mpio-settings' { Get-MPIOSetting } -TextOnly | Out-Null
    Save-Data 'mpio-supported-hw' { Get-MSDSMSupportedHW } | Out-Null
    Save-Data 'mpio-default-lb-policy' { Get-MSDSMGlobalDefaultLoadBalancePolicy } -TextOnly | Out-Null
    Save-Data 'mpio-automatic-claim' { Get-MSDSMAutomaticClaimSettings } -TextOnly | Out-Null

    if (Get-Command mpclaim.exe -ErrorAction SilentlyContinue) {
        $mpclaimList = Save-Data 'mpclaim-disks' { & mpclaim.exe -s -d 2>&1 } -TextOnly
        $mpioDisks = [regex]::Matches(($mpclaimList | Out-String), 'MPIO Disk(\d+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        $pathOut = foreach ($n in $mpioDisks) { "===== MPIO Disk$n ====="; & mpclaim.exe -s -d $n 2>&1; '' }
        $pathOut | Out-File (Join-Path $outDir 'mpclaim-disk-paths.txt') -Encoding utf8 -Width 4096
        try { & mpclaim.exe -v (Join-Path $outDir 'mpclaim-config-report.txt') 2>&1 | Out-Null } catch { Write-ErrorLog 'mpclaim-v' $_ }
    }
    else {
        Add-Finding INFO 'mpclaim.exe not found. MPIO may not be installed.'
    }

    Save-Data 'iscsi-disks' {
        Get-Disk | Where-Object { $_.BusType -eq 'iSCSI' } |
            Select-Object Number, FriendlyName, SerialNumber, UniqueId, Size, OperationalStatus, HealthStatus, IsOffline, IsReadOnly, PartitionStyle
    } | Out-Null
    #endregion

    #region Network
    Write-Step 'Collecting network configuration'
    Save-Data 'net-adapters' { Get-NetAdapter | Select-Object Name, InterfaceDescription, ifIndex, Status, LinkSpeed, MacAddress, DriverVersion, DriverDate } | Out-Null
    $ipAddrs = @(Save-Data 'net-ip-addresses' { Get-NetIPAddress -AddressFamily IPv4 | Select-Object InterfaceAlias, InterfaceIndex, IPAddress, PrefixLength, PrefixOrigin, SkipAsSource, AddressState })
    $ipIfs = @(Save-Data 'net-ip-interfaces' { Get-NetIPInterface -AddressFamily IPv4 | Select-Object InterfaceAlias, InterfaceIndex, NlMtu, Dhcp, ConnectionState, InterfaceMetric })
    Save-Data 'net-routes' { Get-NetRoute -AddressFamily IPv4 | Select-Object DestinationPrefix, NextHop, InterfaceAlias, RouteMetric } | Out-Null
    Save-Data 'net-jumbo-setting' { Get-NetAdapterAdvancedProperty -RegistryKeyword '*JumboPacket' -ErrorAction SilentlyContinue | Select-Object Name, DisplayName, DisplayValue, RegistryValue } | Out-Null
    Save-Data 'net-adapter-stats' {
        Get-NetAdapterStatistics | Select-Object Name, ReceivedBytes, SentBytes, ReceivedDiscardedPackets, ReceivedPacketErrors, OutboundDiscardedPackets, OutboundPacketErrors
    } | Out-Null
    Save-Data 'net-lbfo-teams' { Get-NetLbfoTeam -ErrorAction Stop } | Out-Null

    $ipToAlias = @{}
    foreach ($a in $ipAddrs) { $ipToAlias[$a.IPAddress] = $a.InterfaceAlias }
    $aliasToMtu = @{}
    foreach ($i in $ipIfs) { $aliasToMtu[$i.InterfaceAlias] = $i.NlMtu }

    # Extra IPs on an iSCSI NIC (cluster core IP, SQL/AG listener IP) that Windows can pick as
    # source address. With a Default initiator IP, iSCSI logins can go out from one of these.
    $iscsiSrcIps = @($sessionDetail | ForEach-Object { $_.InitiatorAddress -split ';' } | Where-Object { $_ -match $ipv4Pattern } | Sort-Object -Unique)
    $iscsiAliases = @($iscsiSrcIps | ForEach-Object { $ipToAlias[$_] } | Where-Object { $_ } | Sort-Object -Unique)
    foreach ($alias in $iscsiAliases) {
        $nicIps = @($ipAddrs | Where-Object { $_.InterfaceAlias -eq $alias })
        if ($nicIps.Count -gt 1) {
            $list = ($nicIps | ForEach-Object { "$($_.IPAddress) (SkipAsSource=$($_.SkipAsSource))" }) -join ', '
            Add-Finding INFO "iSCSI interface '$alias' has $($nicIps.Count) IPv4 addresses: $list."
            foreach ($extra in ($nicIps | Where-Object { $iscsiSrcIps -notcontains $_.IPAddress -and -not $_.SkipAsSource })) {
                Add-Finding WARN "IP $($extra.IPAddress) on iSCSI interface '$alias' can be used as a source address (SkipAsSource=False). A Default-bound iSCSI login may be sent from it. If it is a cluster or listener IP that Azure does not route for this VM, that login will fail."
            }
        }
    }

    if (-not $SkipNetworkTests -and $sessionDetail.Count -gt 0) {
        Write-Step 'Testing paths to target portals (ping and TCP)'

        $pairs = @(foreach ($s in $sessionDetail) {
            foreach ($src in ($s.InitiatorAddress -split ';')) {
                foreach ($dst in ($s.TargetIP -split ';')) {
                    if ($src -match $ipv4Pattern -and $dst -match $ipv4Pattern) { "$src|$dst" }
                }
            }
        }) | Sort-Object -Unique

        $pingResults = foreach ($pair in $pairs) {
            $src, $dst = $pair -split '\|'
            $alias = $ipToAlias[$src]
            $mtu = if ($alias) { $aliasToMtu[$alias] } else { $null }
            $sizes = @(1472)
            if ($mtu -and $mtu -gt 1500) { $sizes += ($mtu - 28) }

            foreach ($size in $sizes) {
                $pingArgs = @('-n', '3', '-w', '1000', '-f', '-l', $size, '-S', $src, $dst)
                $out = (& ping.exe @pingArgs 2>&1) | Out-String
                $replies = ([regex]::Matches($out, 'TTL=')).Count
                $result = [pscustomobject]@{
                    SourceIP       = $src
                    TargetIP       = $dst
                    InterfaceAlias = $alias
                    InterfaceMtu   = $mtu
                    PayloadBytes   = $size
                    DontFragment   = $true
                    Sent           = 3
                    Replies        = $replies
                    Output         = ($out -replace '\s+', ' ').Trim()
                }
                if ($replies -lt 3) {
                    if ($size -eq 1472) {
                        Add-Finding WARN "Ping $src -> $dst at standard MTU: $replies/3 replies. Check this path."
                    }
                    else {
                        Add-Finding WARN "Ping $src -> $dst at $size bytes (interface MTU $mtu) with don't-fragment: $replies/3 replies. Jumbo frames may not be set end to end (NIC, switch, target)."
                    }
                }
                $result
            }
        }
        $pingResults | Export-Csv (Join-Path $outDir 'net-ping-tests.csv') -NoTypeInformation -Encoding UTF8

        $tcpTargets = @(foreach ($s in $sessionDetail) {
            foreach ($dst in ($s.TargetIP -split ';')) {
                foreach ($port in ($s.TargetPort -split ';')) {
                    if ($dst -match $ipv4Pattern -and $port) { "$dst|$port" }
                }
            }
        }) | Sort-Object -Unique

        $tcpResults = foreach ($t in $tcpTargets) {
            $dst, $port = $t -split '\|'
            $ok = $false
            try { $ok = Test-NetConnection -ComputerName $dst -Port ([int]$port) -InformationLevel Quiet -WarningAction SilentlyContinue } catch { }
            if (-not $ok) { Add-Finding WARN "TCP connection to $($dst):$port failed." }
            [pscustomobject]@{ TargetIP = $dst; Port = $port; TcpTestSucceeded = $ok }
        }
        $tcpResults | Export-Csv (Join-Path $outDir 'net-tcp-tests.csv') -NoTypeInformation -Encoding UTF8
    }
    #endregion

    #region Event logs
    Write-Step "Collecting event logs (last $EventDays days)"
    $allEvents = New-Object System.Collections.Generic.List[object]
    foreach ($provider in 'iScsiPrt', 'MSiSCSI', 'mpio', 'msdsm', 'disk', 'Microsoft-Windows-MPIO', 'Microsoft-Windows-WindowsUpdateClient') {
        try {
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $provider; StartTime = $eventStart } -ErrorAction Stop)
            foreach ($e in $ev) { $allEvents.Add($e) }
        }
        catch { }
    }

    try {
        $scm = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7031, 7034, 7036, 7040; StartTime = $eventStart } -ErrorAction Stop |
            Where-Object { $_.Message -match 'iSCSI' })
        foreach ($e in $scm) { $allEvents.Add($e) }
    }
    catch { $scm = @() }

    $boots = @()
    try {
        $boots = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 6005, 6006, 6008, 1074, 41; StartTime = $eventStart } -ErrorAction Stop)
        foreach ($e in $boots) { $allEvents.Add($e) }
    }
    catch { }

    $eventRows = @($allEvents | Sort-Object TimeCreated | ForEach-Object {
        [pscustomobject]@{
            TimeCreated = $_.TimeCreated
            Provider    = $_.ProviderName
            Id          = $_.Id
            Level       = $_.LevelDisplayName
            Message     = ($_.Message -replace '\s+', ' ')
        }
    })
    $eventRows | Export-Csv (Join-Path $outDir 'events-all.csv') -NoTypeInformation -Encoding UTF8

    $eventSummary = @($eventRows | Group-Object Provider, Id | ForEach-Object {
        $g = $_.Group | Sort-Object TimeCreated
        [pscustomobject]@{
            Provider      = $g[0].Provider
            Id            = $g[0].Id
            Count         = $_.Count
            First         = $g[0].TimeCreated
            Last          = $g[-1].TimeCreated
            SampleMessage = $g[-1].Message
        }
    } | Sort-Object Count -Descending)
    $eventSummary | Export-Csv (Join-Path $outDir 'events-summary.csv') -NoTypeInformation -Encoding UTF8

    $eventRows | Group-Object { $_.TimeCreated.ToString('yyyy-MM-dd') }, Provider, Id | ForEach-Object {
        [pscustomobject]@{
            Date     = $_.Group[0].TimeCreated.ToString('yyyy-MM-dd')
            Provider = $_.Group[0].Provider
            Id       = $_.Group[0].Id
            Count    = $_.Count
        }
    } | Sort-Object Date, Provider, Id | Export-Csv (Join-Path $outDir 'events-daily.csv') -NoTypeInformation -Encoding UTF8

    $iscsiEvents = @($eventRows | Where-Object { $_.Provider -eq 'iScsiPrt' })
    $lostEvents = @($iscsiEvents | Where-Object { $_.Message -match 'lost|reconnect' })
    if ($lostEvents.Count -gt 0) {
        Add-Finding WARN "$($lostEvents.Count) iSCSI connection lost / reconnect events in the last $EventDays days (last: $($lostEvents[-1].TimeCreated)). Compare with when sessions increased."
    }
    elseif ($iscsiEvents.Count -gt 0) {
        Add-Finding INFO "$($iscsiEvents.Count) iScsiPrt events in the last $EventDays days. See events-summary.csv."
    }
    else {
        Add-Finding OK "No iScsiPrt events in the last $EventDays days."
    }

    $bootCount = @($boots | Where-Object { $_.Id -eq 6005 }).Count
    $svcStarts = @($scm | Where-Object { $_.Id -eq 7036 -and $_.Message -match 'running' }).Count
    if ($svcStarts -gt $bootCount) {
        Add-Finding WARN "iSCSI Initiator service started $svcStarts times but the host booted $bootCount times in the last $EventDays days. Something restarts the service, which replays all persistent logins."
    }
    #endregion

    #region Automation that may create sessions
    Write-Step 'Scanning for scripts and tasks that create iSCSI sessions'
    $iscsiPattern = 'Connect-IscsiTarget|New-IscsiTargetPortal|Register-IscsiSession|iscsicli|LoginTarget|PersistentLoginTarget|AddTarget'

    $taskHits = @(foreach ($task in (Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        foreach ($a in $task.Actions) {
            $text = [Environment]::ExpandEnvironmentVariables("$($a.Execute) $($a.Arguments)")
            $scriptFile = $null
            foreach ($m in [regex]::Matches($text, '[A-Za-z]:\\[^"''\s]+\.(ps1|psm1|cmd|bat|vbs)')) {
                if ((Test-Path $m.Value) -and (Select-String -Path $m.Value -Pattern $iscsiPattern -Quiet -ErrorAction SilentlyContinue)) {
                    $scriptFile = $m.Value
                }
            }
            if ($text -match 'iscsi' -or $scriptFile) {
                $info = $task | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    TaskPath         = $task.TaskPath
                    TaskName         = $task.TaskName
                    State            = $task.State
                    Execute          = $a.Execute
                    Arguments        = $a.Arguments
                    ReferencedScript = $scriptFile
                    LastRunTime      = $info.LastRunTime
                    NextRunTime      = $info.NextRunTime
                }
            }
        }
    })
    $taskHits | Export-Csv (Join-Path $outDir 'automation-scheduled-tasks.csv') -NoTypeInformation -Encoding UTF8
    foreach ($t in $taskHits) {
        Add-Finding WARN "Scheduled task '$($t.TaskPath)$($t.TaskName)' references iSCSI (last run $($t.LastRunTime)). Check it does not reconnect targets that are already connected."
    }

    $scriptPaths = New-Object System.Collections.Generic.List[string]
    foreach ($dir in "$env:SystemRoot\System32\GroupPolicy\Machine\Scripts", "$env:SystemRoot\System32\GroupPolicy\User\Scripts", "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp") {
        if (Test-Path $dir) {
            Get-ChildItem $dir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $scriptPaths.Add($_.FullName) }
        }
    }
    $gpoScriptKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\Scripts\Startup'
    if (Test-Path $gpoScriptKey) {
        Get-ChildItem $gpoScriptKey -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            $sp = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).Script
            if ($sp) { $scriptPaths.Add($sp) }
        }
    }
    $scriptHits = @(foreach ($sp in ($scriptPaths | Sort-Object -Unique)) {
        $hit = $false
        try { $hit = Select-String -Path $sp -Pattern $iscsiPattern -Quiet -ErrorAction Stop } catch { }
        [pscustomobject]@{ Path = $sp; ReferencesIscsi = $hit }
    })
    $scriptHits | Export-Csv (Join-Path $outDir 'automation-startup-scripts.csv') -NoTypeInformation -Encoding UTF8
    foreach ($s in ($scriptHits | Where-Object { $_.ReferencesIscsi })) {
        Add-Finding WARN "Startup script '$($s.Path)' contains iSCSI connect commands."
    }

    $runHits = @(foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce') {
        Get-RegistryValues $key | Where-Object { $_.Value -match 'iscsi' }
    })
    foreach ($r in $runHits) { Add-Finding WARN "Run key '$($r.Key)\$($r.Name)' references iSCSI: $($r.Value)" }

    Save-Data 'automation-dsc-lcm' { Get-DscLocalConfigurationManager -ErrorAction Stop | Select-Object RefreshMode, ConfigurationMode, ConfigurationModeFrequencyMins, RefreshFrequencyMins } | Out-Null
    #endregion

    #region Installed software
    Write-Step 'Collecting installed software'
    $software = @(Save-Data 'installed-software' {
        Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName } |
            Select-Object DisplayName, DisplayVersion, Publisher, InstallDate |
            Sort-Object DisplayName -Unique
    })
    $swPattern = 'Host Integration|EqualLogic|Nimble|NetApp|SnapDrive|SnapCenter|SnapManager|Hitachi|HPE|Dell.*(MPIO|DSM|Storage)|DSM|iSCSI|Pure Storage|Veeam|Commvault|IntelliSnap|Rubrik|Cohesity|Puppet|Chef|Salt'
    foreach ($sw in ($software | Where-Object { $_.DisplayName -match $swPattern })) {
        Add-Finding INFO "Installed: $($sw.DisplayName) $($sw.DisplayVersion). Storage host kits and backup tools with snapshot integration can create iSCSI sessions on their own."
    }
    #endregion

    #region Cluster
    if (Get-Command Get-ClusterNode -ErrorAction SilentlyContinue) {
        Write-Step 'Collecting failover cluster information'
        Save-Data 'cluster-nodes' { Get-ClusterNode -ErrorAction Stop | Select-Object Name, State, Id } | Out-Null
        Save-Data 'cluster-disks' { Get-ClusterResource -ErrorAction Stop | Where-Object { $_.ResourceType -like '*Disk*' } | Select-Object Name, State, OwnerGroup, OwnerNode, ResourceType } | Out-Null
        Save-Data 'cluster-groups' { Get-ClusterGroup -ErrorAction Stop | Select-Object Name, State, OwnerNode, GroupType } | Out-Null
        Save-Data 'cluster-ip-resources' {
            Get-ClusterResource -ErrorAction Stop | Where-Object { $_.ResourceType -eq 'IP Address' } | ForEach-Object {
                $r = $_
                $prm = @{}
                $r | Get-ClusterParameter -ErrorAction SilentlyContinue | ForEach-Object { $prm[$_.Name] = $_.Value }
                [pscustomobject]@{
                    Name       = $r.Name
                    State      = $r.State
                    OwnerGroup = $r.OwnerGroup
                    OwnerNode  = $r.OwnerNode
                    Address    = $prm['Address']
                    SubnetMask = $prm['SubnetMask']
                    Network    = $prm['Network']
                    ProbePort  = $prm['ProbePort']
                }
            }
        } | Out-Null
        Save-Data 'cluster-networks' { Get-ClusterNetwork -ErrorAction Stop | Select-Object Name, Role, Address, AddressMask, State } | Out-Null

        # Failover events (role moves, resource failures) to line up with iSCSI session changes
        try {
            $clusEvents = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-FailoverClustering'; StartTime = $eventStart } -ErrorAction Stop)
            $clusEvents | Sort-Object TimeCreated | ForEach-Object {
                [pscustomobject]@{ TimeCreated = $_.TimeCreated; Id = $_.Id; Level = $_.LevelDisplayName; Message = ($_.Message -replace '\s+', ' ') }
            } | Export-Csv (Join-Path $outDir 'cluster-events.csv') -NoTypeInformation -Encoding UTF8
            Add-Finding INFO "$($clusEvents.Count) failover clustering events in the last $EventDays days. Compare their times with iSCSI events and session changes."
        }
        catch { }

        # Cluster-Aware Updating runs, if used for patching
        try {
            Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-ClusterAwareUpdating/Admin'; StartTime = $eventStart } -ErrorAction Stop | Sort-Object TimeCreated | ForEach-Object {
                [pscustomobject]@{ TimeCreated = $_.TimeCreated; Id = $_.Id; Level = $_.LevelDisplayName; Message = ($_.Message -replace '\s+', ' ') }
            } | Export-Csv (Join-Path $outDir 'cluster-cau-events.csv') -NoTypeInformation -Encoding UTF8
        }
        catch { }
    }
    #endregion

    #region Summary
    Write-Step 'Writing summary'
    $summaryFile = Join-Path $outDir 'SUMMARY.txt'
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("iSCSI session diagnostics v$scriptVersion")
    [void]$sb.AppendLine("Host:        $computer")
    [void]$sb.AppendLine("OS:          $($sysInfo.OS) ($($sysInfo.Version))")
    [void]$sb.AppendLine("Last boot:   $($sysInfo.LastBoot)")
    [void]$sb.AppendLine("Collected:   $(Get-Date)")
    [void]$sb.AppendLine("IQN:         $iqn")
    [void]$sb.AppendLine("Sessions:    $($sessions.Count) total across $($perTarget.Count) target(s)")
    [void]$sb.AppendLine("Persistent:  $($persist.Count) persistent login(s)")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('=== Sessions per target ===')
    [void]$sb.AppendLine(($perTarget | Format-Table -AutoSize | Out-String -Width 4096))
    [void]$sb.AppendLine('=== Session detail ===')
    [void]$sb.AppendLine(($sessionDetail | Sort-Object TargetNodeAddress, InitiatorAddress, TargetIP |
        Format-Table TargetNodeAddress, InitiatorAddress, TargetIP, IsConnected, IsPersistent, InitiatorSideIdentifier -AutoSize | Out-String -Width 4096))
    [void]$sb.AppendLine('=== Findings ===')
    foreach ($f in $findings) { [void]$sb.AppendLine($f) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('=== Top events ===')
    [void]$sb.AppendLine(($eventSummary | Select-Object -First 15 Provider, Id, Count, First, Last | Format-Table -AutoSize | Out-String -Width 4096))
    $sb.ToString() | Out-File $summaryFile -Encoding utf8
    #endregion

}
finally {
    try { Stop-Transcript | Out-Null } catch { }

    $zip = "$outDir.zip"
    try {
        Compress-Archive -Path (Join-Path $outDir '*') -DestinationPath $zip -Force -ErrorAction Stop
    }
    catch {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            if (Test-Path $zip) { Remove-Item $zip -Force }
            [IO.Compression.ZipFile]::CreateFromDirectory($outDir, $zip)
        }
        catch { $zip = $null }
    }

    Write-Host ''
    Write-Host 'Done.' -ForegroundColor Green
    Write-Host "Results folder: $outDir"
    if ($zip) { Write-Host "Please send this file back to support: $zip" -ForegroundColor Green }
}
