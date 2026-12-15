# Windows PowerShell 5.1. This file only reads process snapshots, Procmon XML and local logs.
. (Join-Path $PSScriptRoot 'Findings.ps1')
$script:StartupDiagnosticVersion = '3.1'

function Read-GameSnapshot {
    $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
    foreach ($game in [Diagnostics.Process]::GetProcessesByName('isaac-ng')) {
        try {
            if ($game.SessionId -ne $session) {
                continue
            }
            $item = [pscustomobject]@{
                Id = $game.Id; Exe = ''; Started = $null; Modules = @(); Complete = $false; ErrorText = ''; Launch = $null; Install = $null; LogLines = @()
            }
            try {
                $item.Started = $game.StartTime.ToUniversalTime()
                $item.Exe = $game.MainModule.FileName
                $modules = @(Get-Process -Id $game.Id -Module -ErrorAction Stop)
                $hasGame = @($modules | Where-Object { $_.FileName -eq $item.Exe -and $_.ModuleName -eq 'isaac-ng.exe' }).Count -gt 0
                $hasRuntime = @($modules | Where-Object { $_.ModuleName -eq 'kernel32.dll' }).Count -gt 0
                $item.Complete = $hasGame -and $hasRuntime
                $item.Modules = @($modules | Where-Object { $_.ModuleName -in 'winmm.dll', 'isaac_lan_probe.dll', 'bootstp.dll', 'language_unlocker.dll' } | ForEach-Object FileName)
                if (!$item.Complete) {
                    $item.ErrorText = '进程模块列表不完整'
                }
            } catch {
                $item.ErrorText = $_.Exception.Message
            }
            $item
        } catch {
        } finally {
            $game.Dispose()
        }
    }
}

function Read-TraceXml([string]$Path) {
    if (!('IsaacLanTraceReader' -as [type])) {
        $code = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'TraceReader.cs'))
        Add-Type -TypeDefinition $code -ReferencedAssemblies 'System.dll', 'System.Core.dll', 'System.Xml.dll'
    }
    return , ([IsaacLanTraceReader]::Read($Path))
}

function Get-XmlText($Node, [string]$Tag) {
    $child = $Node.SelectSingleNode($Tag)
    if ($null -ne $child) {
        return $child.InnerText
    }
    return ''
}

function Get-LogEvidence($Game) {
    if (!$Game.Started) {
        return
    }
    $docs = [Environment]::GetFolderPath('MyDocuments')
    $roots = @{}
    if ($docs) {
        foreach ($edition in 'Binding of Isaac Repentance', 'Binding of Isaac Repentance+') {
            $roots[(Join-Path $docs ('My Games\' + $edition))] = $true
        }
    }
    # The game writes savedatapath.txt for installations with a redirected profile.
    try {
        $hint = Get-Item -LiteralPath (Join-Path ([IO.Path]::GetDirectoryName($Game.Exe)) 'savedatapath.txt') -ErrorAction Stop
        if ($hint.Length -le 8KB) {
            foreach ($line in [IO.File]::ReadAllLines($hint.FullName)) {
                if ($line -match '^Save Data Path:\s*([a-z]:[\\/].*)\s*$') {
                    $profile = [IO.Path]::GetFullPath($Matches[1].Trim())
                    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($profile))
                    if ($drive.DriveType -in 'Fixed', 'Removable') {
                        $roots[$profile.TrimEnd('\', '/')] = $true
                    }
                }
            }
        }
    } catch {
    }
    foreach ($profile in $roots.Keys) {
        $logs = Join-Path $profile 'isaac-lan\logs'
        foreach ($folder in Get-ChildItem -LiteralPath $logs -Directory -Filter ('*-p' + $Game.Id + '*') -ErrorAction SilentlyContinue) {
            if ($folder.Name -notmatch ('^\d{8}-\d{6}-\d{3}-p' + $Game.Id + '(-\d+)?$')) {
                continue
            }
            $stamp = [datetime]::MinValue
            if (![datetime]::TryParseExact($folder.Name.Substring(0, 19), 'yyyyMMdd-HHmmss-fff', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$stamp)) {
                continue
            }
            $age = ($stamp.ToUniversalTime() - $Game.Started).TotalSeconds
            if ($age -lt -2 -or $age -gt 300) {
                continue
            }
            $path = Join-Path $folder.FullName 'startup.log'
            if ([IO.File]::Exists($path)) {
                $lines = @(Select-String -LiteralPath $path -Encoding UTF8 -Pattern 'startup_extension=|startup_failure=|game_compatibility=|frontend_bridge=|frontend_error=|native_online_entry=' -ErrorAction SilentlyContinue |
                        Where-Object { $_.Line -match ('\[pid=' + $Game.Id + '\]') } | Select-Object -Last 20 -ExpandProperty Line)
                if ($lines.Count) {
                    "本次启动日志　$path"; $lines
                }
            }
        }
    }
}

function Get-SecurityEvidence([datetime]$Since, [datetime]$Until) {
    $queries = @(
        @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = @(3033, 3077) },
        @{ LogName = 'Microsoft-Windows-Windows Defender/Operational'; Id = @(1116, 1117) },
        @{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = @(8004) }
    )
    foreach ($query in $queries) {
        $query.StartTime = $Since
        $query.EndTime = $Until
        try {
            $records = @(Get-WinEvent -FilterHashtable $query -ErrorAction Stop)
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
                [pscustomobject]@{ Kind = 'Unavailable'; Provider = $query.LogName; Time = $null; Path = ''; Actor = ''; Action = ''; Id = 0 }
            }
            continue
        }
        foreach ($record in $records) {
            $data = @{}
            $eventXml = [xml]$record.ToXml()
            foreach ($field in $eventXml.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
                $data[$field.GetAttribute('Name')] = $field.InnerText
            }
            foreach ($field in $eventXml.SelectNodes("//*[local-name()='UserData']//*[not(*)]")) {
                $data[$field.LocalName] = $field.InnerText
            }
            $paths = @($data['FileNameBuffer'], $data['FileName'], $data['FilePath'], $data['Path']) | Where-Object { $_ }
            foreach ($path in $paths) {
                if ($path -notmatch '(?i)\\(winmm|isaac_lan_probe)\.dll(?=$|[\s;,|"])') {
                    continue
                }
                $actor = @($data['ProcessNameBuffer'], $data['ProcessName'], $data['Process Name'], $data['TargetProcessId']) | Where-Object { $_ } | Select-Object -First 1
                $action = @($data['Action Name'], $data['Error Code']) | Where-Object { $_ }
                $kind = switch ($record.Id) {
                    3077 {
                        '应用控制强制拦截'
                    } 3033 {
                        '代码完整性拒绝加载'
                    } 8004 {
                        'AppLocker 拦截'
                    }
                    1116 {
                        'Defender 检测记录'
                    } 1117 {
                        'Defender 处置记录'
                    }
                }
                $requestPid = $null
                $rawPid = @($data['TargetProcessId'], $data['ProcessId']) | Where-Object { $_ } | Select-Object -First 1
                if ($rawPid -match '^\d+$') {
                    $requestPid = [long]$rawPid
                } elseif ($rawPid -match '^0x[0-9a-f]{1,8}$') {
                    $requestPid = [Convert]::ToInt64($rawPid.Substring(2), 16)
                }
                [pscustomobject]@{ Kind = $kind; Provider = $query.LogName; Time = $record.TimeCreated; Path = $path; Actor = $actor; RequestPid = $requestPid; Action = $action -join ' / '; Id = $record.Id }
            }
        }
    }
}

function Format-TraceEvent($Event) {
    return ('{0}  {1} (PID {2})  {3}  {4}  {5}  {6}' -f (Get-XmlText $Event 'Time_of_Day'), (Get-XmlText $Event 'Process_Name'), (Get-XmlText $Event 'PID'), (Get-XmlText $Event 'Operation'), (Get-XmlText $Event 'Result'), (Get-XmlText $Event 'Path'), (Get-XmlText $Event 'Detail'))
}

function Get-SystemWinmm([string]$Path, [string]$WindowsRoot) {
    if (!$WindowsRoot) {
        return $Path -match '^[a-z]:\\Windows\\(?:System32|SysWOW64|SysArm32)\\winmm\.dll$'
    }
    foreach ($systemFolder in 'System32', 'SysWOW64', 'SysArm32') {
        if ($Path -eq [IO.Path]::Combine($WindowsRoot, $systemFolder, 'winmm.dll')) {
            return $true
        }
    }
    return $false
}

function Get-TraceTargets($Xml, $Snapshots) {
    $targets = [Collections.Generic.List[object]]::new()
    if ($Xml) {
        foreach ($p in $Xml.SelectNodes('/procmon/processlist/process')) {
            if ((Get-XmlText $p 'ProcessName') -ne 'isaac-ng.exe') {
                continue
            }
            $stamp = Get-XmlText $p 'CreateTime'
            $started = if ($stamp -match '^\d+$' -and [long]$stamp -gt 0) {
                [datetime]::FromFileTimeUtc([long]$stamp)
            }
            $targets.Add([pscustomobject]@{ Id = (Get-XmlText $p 'ProcessId'); Index = (Get-XmlText $p 'ProcessIndex'); Exe = (Get-XmlText $p 'ImagePath'); Started = $started; Snapshot = $null })
        }
    }
    foreach ($s in $Snapshots) {
        $match = @($targets | Where-Object {
                $_.Id -eq $s.Id -and $_.Started -and $s.Started -and [math]::Abs(($_.Started - $s.Started).TotalSeconds) -lt 0.1 -and (!$_.Exe -or !$s.Exe -or $_.Exe -eq $s.Exe)
            })
        if ($match.Count -eq 1) {
            $match[0].Snapshot = $s
            if (!$match[0].Exe) {
                $match[0].Exe = $s.Exe
            }
        } else {
            $targets.Add([pscustomobject]@{ Id = $s.Id; Index = ''; Exe = $s.Exe; Started = $s.Started; Snapshot = $s })
        }
    }
    return $targets.ToArray()
}

function Get-GameReport($Game, $Events, [bool]$FromStart, [string]$WindowsRoot, $Security, [switch]$TraceOnly) {
    ''
    "【游戏 PID $($Game.Id)】　$($Game.Exe)"
    if (!$Game.Exe) {
        '结果　证据不足。未能读取这次游戏的实际路径。'; '处理　请使用同一 Windows 账户，在游戏停在菜单时重新运行。'; return
    }
    $dir = [IO.Path]::GetDirectoryName($Game.Exe)
    $loader = [IO.Path]::Combine($dir, 'winmm.dll')
    $rootPrefix = $dir.TrimEnd('\') + '\'
    $snapshot = $Game.Snapshot
    $mine = @($Events | Where-Object { $Game.Index -and (Get-XmlText $_ 'ProcessIndex') -eq $Game.Index })
    $loads = @($mine | Where-Object { (Get-XmlText $_ 'Operation') -eq 'Load Image' -and (Get-XmlText $_ 'Result') -eq 'SUCCESS' })
    $fromStart = $FromStart -and ($loads.Count -gt 0)
    $paths = @($loads | ForEach-Object { Get-XmlText $_ 'Path' })
    if ($snapshot) {
        $paths += @($snapshot.Modules)
    }
    $extra = @($paths | Where-Object { $_ -and [IO.Path]::GetFileName($_) -in 'bootstp.dll', 'language_unlocker.dll' } | Select-Object -Unique)
    $paths = @($paths | Where-Object { $_ -and [IO.Path]::GetFileName($_) -in 'winmm.dll', 'isaac_lan_probe.dll' } | Select-Object -Unique)
    $probe = @($paths | Where-Object { $_.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($_) -eq 'isaac_lan_probe.dll' })
    $localLoaded = $loader -in $paths
    $system = @($paths | Where-Object { Get-SystemWinmm $_ $WindowsRoot })
    $disk = $snapshot.Install
    $logLines = @($snapshot.LogLines | Where-Object { $_ })
    if (!$TraceOnly) {
        if (!$disk) {
            $disk = Get-InstallFacts $dir
        }
        if (!$logLines.Count) {
            $logLines = @(Get-LogEvidence $Game)
        }
        if ($snapshot) {
            $snapshot.Install = $disk; $snapshot.LogLines = $logLines
        }
    }
    $access = Get-LoaderAccess $mine $loader $WindowsRoot
    if ($localLoaded -and !$probe.Count) {
        $access.ProbeFailure = Get-InstalledProbeFailure $mine $dir
    }
    $block = Get-MatchingBlock $Game $Security $loader
    $finding = Get-StartupFinding $Game $paths $disk $access $block $logLines $fromStart $WindowsRoot $TraceOnly.IsPresent
    "结果　【$($finding.Level)】$($finding.Reason)"
    "依据　$($finding.Evidence)"
    "处理　$($finding.Action)"
    ''
    '【本次启动的证据】'
    if ($snapshot.Launch) {
        $shown = switch ($snapshot.Launch.PreferSystem32) {
            'ON' {
                '开启'
            } 'OFF' {
                '关闭'
            } 'CHANGED' {
                '采集期间发生变化'
            } default {
                '未能读取'
            }
        }
        "游戏进程的系统目录优先策略　$shown"
        if ($snapshot.Launch.Parent) {
            "启动游戏的父进程　$($snapshot.Launch.Parent)（PID $($snapshot.Launch.ParentId)）"
        }
        foreach ($path in @($snapshot.Launch.Compatibility | Where-Object Unreadable | Select-Object -ExpandProperty Exe -Unique)) {
            "未能完整读取兼容性设置　$path"
        }
        if ($snapshot.Launch.ErrorText) {
            "策略读取提示　$($snapshot.Launch.ErrorText)"
        }
    } elseif ($TraceOnly) {
        '这份录制未保存当时的游戏进程策略。'
    }
    if ($paths.Count) {
        foreach ($path in $paths) {
            "已加载　$path"
        }
    }
    if ($extra.Count) {
        '同一游戏进程还加载了　' + (($extra | ForEach-Object { [IO.Path]::GetFileName($_) }) -join '、')
    }
    if ($snapshot -and $snapshot.ErrorText) {
        "快照提示　$($snapshot.ErrorText)"
    }
    if ($disk) {
        $disk.Evidence; if ($disk.Version) {
            "安装记录版本　$($disk.Version)"
        }
    }
    if ($access.First) {
        '系统副本首次加载前最早的本地访问（若未观察到系统加载，则为本次首条）　' + (Format-TraceEvent $access.First)
    }
    if ($access.Last -and $access.Last -ne $access.First) {
        '该时段内最后的本地访问结果　' + (Format-TraceEvent $access.Last)
    }
    foreach ($name in 'winmm.dll', 'isaac_lan_probe.dll') {
        $first = $loads | Where-Object { [IO.Path]::GetFileName((Get-XmlText $_ 'Path')) -eq $name -and ($name -ne 'winmm.dll' -or (Get-SystemWinmm (Get-XmlText $_ 'Path') $WindowsRoot)) } | Select-Object -First 1
        if (!$first) {
            continue
        }
        "首条相关装载记录　$(Format-TraceEvent $first)"
        $frames = @($first.SelectNodes('stack/frame') | ForEach-Object { Get-XmlText $_ 'path' } | Where-Object { $_ -match '\.(dll|exe)$' } | Select-Object -Unique)
        if ($frames.Count) {
            $outside = @($frames | Where-Object {
                    $windowsModule = if ($WindowsRoot) {
                        $_.StartsWith(($WindowsRoot.TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)
                    } else {
                        $_ -match '^[a-z]:\\Windows\\'
                    }
                    !$windowsModule -and $_ -notin $Game.Exe, $loader -and $_ -notin $probe
                })
            if ($outside.Count -and $name -eq 'winmm.dll' -and !$localLoaded -and !$probe.Count) {
                '系统 winmm.dll 的加载栈中出现以下其他模块（可针对所属软件复测）　' + ($outside -join '、')
            }
            '该事件的调用栈模块（按记录顺序，重复模块合并）。出现的名称是线索，单凭在栈中出现无法判定责任。'
            foreach ($frame in $frames) {
                "  $frame"
            }
        } else {
            '此事件没有可解析的 DLL 或 EXE 栈帧，无法从中指认发起模块。'
        }
    }
    # Keep opening failures and external file operations alongside subsequent successful loads.
    $openByActor = @{}
    $observations = [Collections.Generic.List[string]]::new()
    foreach ($ev in $Events) {
        $path = Get-XmlText $ev 'Path'
        if (!($path -eq $loader -or ($path.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($path) -eq 'isaac_lan_probe.dll'))) {
            continue
        }
        $op = Get-XmlText $ev 'Operation'; $result = Get-XmlText $ev 'Result'
        $actorIndex = Get-XmlText $ev 'ProcessIndex'
        $own = $Game.Index -and $actorIndex -eq $Game.Index
        $detail = Get-XmlText $ev 'Detail'
        $key = "$path|$actorIndex"
        if (!$own -and $result -eq 'SUCCESS') {
            if ($op -eq 'CreateFile') {
                $openByActor[$key] = $ev
            }
            if ($op -eq 'CloseFile') {
                $openByActor.Remove($key)
            }
            if ($op -in 'WriteFile', 'SetEndOfFileInformationFile', 'SetAllocationInformationFile' -or $op -like 'SetRenameInformation*' -or ($op -like 'SetDispositionInformation*' -and $detail -notmatch 'Delete:\s*False|DoNotDelete')) {
                $observations.Add('其他进程操作　' + (Format-TraceEvent $ev))
            }
        }
        if ($own -and $result -in 'ACCESS DENIED', 'SHARING VIOLATION', 'INVALID IMAGE HASH', 'INVALID IMAGE FORMAT', 'BAD IMAGE', 'NAME NOT FOUND', 'PATH NOT FOUND') {
            $observations.Add('游戏访问结果　' + (Format-TraceEvent $ev))
            if ($result -eq 'SHARING VIOLATION') {
                foreach ($k in $openByActor.Keys) {
                    if ($k.StartsWith("$path|", [StringComparison]::OrdinalIgnoreCase)) {
                        $observations.Add('  此前同路径有成功打开、此后尚未见该进程关闭（占用线索）　' + (Format-TraceEvent $openByActor[$k]))
                    }
                }
            }
        }
    }
    if ($observations.Count) {
        '文件活动（以实际时间顺序为准，个别失败后仍可能成功）'
        $observations | Select-Object -First 40
        if ($observations.Count -gt 40) {
            "还有 $($observations.Count - 40) 条，请查原始 PML。"
        }
    } elseif ($fromStart -and !$probe.Count) {
        '跟踪中没有观察到上述文件被其他进程写入、改名或请求删除，也没有对应的文件访问失败记录。'
    }
    if ($logLines.Count) {
        $logLines
    } elseif (!$TraceOnly) {
        '已检查默认资料目录及游戏记录的本地资料路径，未找到与本次启动匹配的日志条目。'
    }
}

function New-StartupReport($Xml, $Snapshots, $Security, [string[]]$Notes, $CaptureStart, [string]$Marker, [switch]$TraceOnly) {
    "Isaac LAN · Windows 启动诊断 v$script:StartupDiagnosticVersion"
    "生成时间　$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"
    $traceNotes = @()
    $events = @()
    if ($Xml) {
        $events = @($Xml.SelectNodes('/procmon/eventlist/event'))
    }
    $ready = $false
    $afterMarker = @{}
    $suffix = if ($Marker) {
        '\' + [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($Marker)) + '\' + [IO.Path]::GetFileName($Marker)
    }
    $windowsRoot = if (!$TraceOnly) {
        $env:SystemRoot
    }
    if ($Xml) {
        $recordedRoot = $Xml.SelectSingleNode('/procmon/processlist').GetAttribute('windowsRoot')
        if ($recordedRoot) {
            $windowsRoot = $recordedRoot
        }
        foreach ($event in $events) {
            $path = Get-XmlText $event 'Path'
            $op = Get-XmlText $event 'Operation'
            if ((Get-XmlText $event 'Result') -ne 'SUCCESS') {
                continue
            }
            if ($op -eq 'WriteFile' -and (Get-XmlText $event 'Process_Name') -eq 'powershell.exe') {
                if (($suffix -and $path.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) -or
                    ($TraceOnly -and $path -match '\\IsaacLANTrace-[a-f0-9]{32}\\IsaacLanTrace\.ready$')) {
                    $ready = $true
                }
            }
            if ($ready -and $op -eq 'Load Image' -and (Get-XmlText $event 'Process_Name') -eq 'isaac-ng.exe' -and [IO.Path]::GetFileName($path) -eq 'isaac-ng.exe') {
                $afterMarker[(Get-XmlText $event 'ProcessIndex')] = $path
            }
        }
        $total = $Xml.SelectSingleNode('/procmon/eventlist').GetAttribute('total')
        if (!$total) {
            $total = $events.Count
        }
        $traceNotes += "筛选后的事件数　$total"
        if (!$ready) {
            $traceNotes += '本次未确认采集起点，仅使用明确记录到的事件或游戏快照判断。'
        }
    }
    $targets = @(Get-TraceTargets $Xml $Snapshots)
    if (!$targets.Count) {
        '结果　未观察到本次游戏启动。'; '处理　从 Steam 打开以撒，停在有问题的菜单，双击「Diagnose-Startup.cmd」。'
    }
    foreach ($target in @($targets | Sort-Object Started -Descending)) {
        $fromStart = $false
        if ($ready -and $target.Index) {
            if ($TraceOnly) {
                $fromStart = $afterMarker.ContainsKey($target.Index) -and $afterMarker[$target.Index] -eq $target.Exe
            } else {
                $fromStart = $CaptureStart -and $target.Started -and $target.Started -ge $CaptureStart -and $afterMarker.ContainsKey($target.Index) -and $afterMarker[$target.Index] -eq $target.Exe
            }
        }
        Get-GameReport $target $events $fromStart $windowsRoot $Security -TraceOnly:$TraceOnly
    }
    ''
    '【采集说明】'
    $Notes
    $traceNotes
    if ($TraceOnly -and !@($Security | Where-Object { $_ }).Count) {
        return
    }
    ''
    '【录制时段的 Windows 拦截或处置记录】'
    $matches = @($Security | Where-Object { $_ -and $_.Kind -ne 'Unavailable' })
    if (!$matches.Count) {
        '可读日志中未找到涉及这两个 DLL 名称的记录。没有日志不能排除其他拦截方式。'
    }
    foreach ($item in $matches) {
        "$($item.Time)　$($item.Kind)　事件 $($item.Id)　$($item.Path)"
        if ($item.Actor -or $item.Action) {
            "  事件内进程/动作　$($item.Actor)　$($item.Action)"
        }
    }
    foreach ($item in $Security) {
        if ($item -and $item.Kind -eq 'Unavailable') {
            "未能读取日志　$($item.Provider)"
        }
    }
    '拦截记录须核对上方游戏路径和发生时间。代码完整性事件里的进程是请求方。只有 Defender 检测记录时，尚不能确定文件被隔离。'
}
