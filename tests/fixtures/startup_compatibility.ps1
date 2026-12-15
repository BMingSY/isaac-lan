param([string]$Support, [string]$Output)
$ErrorActionPreference = 'Stop'
. (Join-Path $Support 'Report.ps1')
. (Join-Path $Support 'ReplayFacts.ps1')

# Only the OS observations are synthetic. Exercise the packaged report and saved facts together.
$started = [datetime]::UtcNow.AddMinutes(-3)
$exe = 'E:\Game\isaac-ng.exe'
$steam = 'D:\Steam\steam.exe'
$child = [pscustomobject]@{ ParentProcessId = 123; CreationDate = $started; SessionId = 1 }
$parent = [pscustomobject]@{ ProcessId = 123; Name = 'steam.exe'; ExecutablePath = $steam; CreationDate = $started.AddMinutes(-5); SessionId = 1 }
function Get-CimInstance($ClassName, $Filter, $Property, $ErrorAction) {
    if ($Filter -eq 'ProcessId=42') {
        return $child
    }
    if ($Filter -eq 'ProcessId=123') {
        return $parent
    }
}
function Import-LaunchPolicy {
    throw 'No live process in this test'
}
function Get-LogEvidence {
}
function Read-CompatibilityLayer($Path, $Hive, $View) {
    if ($script:replaying) {
        $script:unexpectedRead = $true
    }
    if ($script:blocked) {
        throw 'Registry unavailable'
    }
    if ($Path -eq $steam -and $Hive -eq 'CurrentUser') {
        return $script:steamFlags
    }
    if ($Path -eq $exe -and $Hive -eq 'LocalMachine' -and $View -eq 'Registry32') {
        return $script:gameFlags
    }
}
$snapshot = [pscustomobject]@{
    Id = 42; Exe = $exe; Started = $started; Complete = $true
    Modules = @("$env:SystemRoot\System32\winmm.dll")
    Launch = $null; LogLines = @(); Install = @{ State = 'Match'; Evidence = 'SHA-256 OK' }
}
function Get-LiveReport {
    $snapshot.Launch = Get-LaunchContext $snapshot $null
    $snapshot.Launch = Get-LaunchContext $snapshot $snapshot.Launch
    $snapshot.Launch.PreferSystem32 = 'OFF'
    (New-StartupReport $null @($snapshot) @() @() $null '') -join [Environment]::NewLine
}
$reports = @{}
$steamFlags = '~ DISABLEDXMAXIMIZEDWINDOWEDMODE WIN8RTM RUNASADMIN'
$reports.steam = Get-LiveReport
$traceId = [guid]::NewGuid().ToString('N')
$pml = Join-Path ([IO.Path]::GetDirectoryName($Output)) 'startup.pml'
[IO.File]::WriteAllText($pml, 'fixture')
$xml = [xml]@"
<procmon>
<processlist><process><ProcessName>isaac-ng.exe</ProcessName><ProcessIndex>1</ProcessIndex>
<ImagePath>$exe</ImagePath><ProcessId>42</ProcessId><CreateTime>$($started.ToFileTimeUtc())</CreateTime></process></processlist>
<eventlist>
<event><Process_Name>powershell.exe</Process_Name><Operation>WriteFile</Operation><Result>SUCCESS</Result><Path>C:\IsaacLANTrace-$traceId\IsaacLanTrace.ready</Path></event>
<event><ProcessIndex>1</ProcessIndex><Process_Name>isaac-ng.exe</Process_Name><Operation>Load Image</Operation><Result>SUCCESS</Result><Path>$exe</Path></event>
<event><ProcessIndex>1</ProcessIndex><Process_Name>isaac-ng.exe</Process_Name><Operation>Load Image</Operation><Result>SUCCESS</Result><Path>$env:SystemRoot\System32\winmm.dll</Path></event>
</eventlist></procmon>
"@
Save-CaptureFacts $pml $traceId @($snapshot) @()
$replaying = $true
$steamFlags = ''
$facts = Read-CaptureFacts (Get-Item -LiteralPath $pml) $xml
$reports.replay = (New-StartupReport $xml $facts.Snapshots @() @() $null '' -TraceOnly) -join [Environment]::NewLine
$facts.Snapshots[0].Launch.PSObject.Properties.Remove('Compatibility')
$reports.oldReplay = (New-StartupReport $xml $facts.Snapshots @() @() $null '' -TraceOnly) -join [Environment]::NewLine
if ($unexpectedRead) {
    throw 'Replay read live compatibility settings'
}
$replaying = $false
$gameFlags = '~ DISABLEDXMAXIMIZEDWINDOWEDMODE'
$reports.game = Get-LiveReport
$steamFlags = '~ win8rtm'
$reports.bothPrograms = Get-LiveReport
$gameFlags = ''
$steamFlags = 'RUNASADMIN XWIN8RTM'
$reports.unrelated = Get-LiveReport
$steamFlags = '~ win8rtm'
$reports.versionOnly = Get-LiveReport
$snapshot.Launch.PreferSystem32 = 'ON'
$reports.policy = (New-StartupReport $null @($snapshot) @() @() $null '') -join [Environment]::NewLine
$snapshot.Modules += 'E:\Game\winmm.dll'
$reports.local = Get-LiveReport
$snapshot.Modules = @("$env:SystemRoot\System32\winmm.dll")
$snapshot.Complete = $false
$reports.partial = Get-LiveReport
$snapshot.Complete = $true
$snapshot.LogLines = @('[pid=42] frontend_bridge=READY')
$reports.ready = Get-LiveReport
$snapshot.LogLines = @()
$snapshot.Install.State = 'Missing'
$reports.missing = Get-LiveReport
$snapshot.Install.State = 'Mismatch'
$reports.mismatch = Get-LiveReport
$snapshot.Install.State = 'Match'
$denial = [xml]'<event><ProcessIndex>1</ProcessIndex><Operation>CreateFile</Operation><Path>E:\Game\winmm.dll</Path><Result>ACCESS DENIED</Result></event>'
$events = $xml.procmon.eventlist
[void]$events.InsertBefore($xml.ImportNode($denial.DocumentElement, $true), $events.LastChild)
$reports.denied = (New-StartupReport $xml @($snapshot) @() @() $null '') -join [Environment]::NewLine
$child.CreationDate = $started.AddDays(-1)
$reports.reusedChild = Get-LiveReport
$child.CreationDate = $started
$parent.CreationDate = $started.AddSeconds(1)
$reports.reusedParent = Get-LiveReport
$parent.CreationDate = $started.AddMinutes(-1)
$parent.SessionId = 2
$reports.otherSession = Get-LiveReport
$parent.SessionId = 1
$parent.Name = 'other.exe'
$reports.otherParent = Get-LiveReport
$parent.Name = 'steam.exe'
$blocked = $true
$reports.unreadable = Get-LiveReport
[IO.File]::WriteAllText($Output, ($reports | ConvertTo-Json))
