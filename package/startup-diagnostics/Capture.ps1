# Double-click the .cmd to run this script with Windows PowerShell x86 for the 32-bit game.
[CmdletBinding()]
param([switch]$SnapshotOnly, [switch]$NoOpen, [string]$OutputDirectory, [switch]$ReplayLatest, [string]$ReplayPml)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Report.ps1')
. (Join-Path $PSScriptRoot 'ReplayFacts.ps1')

function Test-MicrosoftMonitor([string]$Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or !$signature.SignerCertificate -or
        $signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Microsoft Corporation') {
        return $false
    }
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    return ($version.ProductName -eq 'Sysinternals Procmon' -and $version.FileDescription -eq 'Process Monitor')
}

function Get-MonitorExecutable([string]$TempDirectory) {
    $arch = $env:PROCESSOR_ARCHITEW6432
    if (!$arch) {
        $arch = $env:PROCESSOR_ARCHITECTURE
    }
    $name = switch ($arch) {
        'AMD64' {
            'Procmon64.exe'
        } 'ARM64' {
            'Procmon64a.exe'
        } 'x86' {
            'Procmon.exe'
        } default {
            throw "尚未识别此处理器架构　$arch"
        }
    }
    $local = Join-Path $PSScriptRoot $name
    if ([IO.File]::Exists($local)) {
        if (!(Test-MicrosoftMonitor $local)) {
            throw '脚本旁的 Process Monitor 未通过微软签名或工具身份校验。'
        }
        return $local
    }
    $cache = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('IsaacLAN-Diagnostics\Tools\' + $name)
    if ([IO.File]::Exists($cache)) {
        try {
            if (Test-MicrosoftMonitor $cache) {
                return $cache
            }
        } catch {
        }
    }
    Write-Host '正在从微软下载启动录制工具 Process Monitor…'
    $local = Join-Path $TempDirectory $name
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    try {
        $archive = Join-Path $TempDirectory 'ProcessMonitor.zip'
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri 'https://download.sysinternals.com/files/ProcessMonitor.zip' -OutFile $archive
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($archive)
        try {
            $entry = $zip.GetEntry($name)
            if (!$entry) {
                throw "微软下载包内未找到 $name。"
            }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $local, $true)
        } finally {
            $zip.Dispose()
        }
    } catch {
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 50 -Uri ('https://live.sysinternals.com/' + $name) -OutFile $local
    }
    if (!(Test-MicrosoftMonitor $local)) {
        throw '下载的 Process Monitor 未通过微软签名或工具身份校验。'
    }
    $tempCache = $cache + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($cache))
        [IO.File]::Copy($local, $tempCache)
        if ([IO.File]::Exists($cache)) {
            [IO.File]::Replace($tempCache, $cache, $null)
        } else {
            [IO.File]::Move($tempCache, $cache)
        }
    } catch {
    } finally {
        if ([IO.File]::Exists($tempCache)) {
            Remove-Item -LiteralPath $tempCache -Force -ErrorAction SilentlyContinue
        }
    }
    return $local
}

function Start-TraceExport([string]$Monitor, [string]$Pml, [string]$Preset, [string]$XmlFile) {
    $arguments = '/Quiet /Minimized /OpenLog "{0}" /LoadConfig "{1}" /SaveApplyFilter /SaveAs1 "{2}"' -f $Pml, $Preset, $XmlFile
    return Start-Process -FilePath $Monitor -ArgumentList $arguments -PassThru -WindowStyle Hidden
}

function Read-TraceExport($Export, [string]$XmlFile) {
    if (!$Export.WaitForExit(300000)) {
        throw '微软工具在五分钟内没有完成转换。原始 PML 已保留。'
    }
    if ($Export.ExitCode -ne 0 -or ![IO.File]::Exists($XmlFile)) {
        throw '微软工具未能导出启动记录。原始 PML 已保留。'
    }
    return , (Read-TraceXml $XmlFile)
}

function Get-ReplaySource([string]$ExplicitPath, [string]$RawRoot) {
    if ($ExplicitPath) {
        $item = Get-Item -LiteralPath $ExplicitPath -ErrorAction Stop
        if ($item.PSIsContainer -or $item.Extension -ne '.pml') {
            throw '请将原始 startup.pml 文件拖到「Analyze-Startup-Trace.cmd」上。'
        }
        return $item
    }
    $files = @(foreach ($dir in Get-ChildItem -LiteralPath $RawRoot -Directory -Filter 'IsaacLAN-诊断-*' -ErrorAction SilentlyContinue) {
            $candidate = Get-Item -LiteralPath (Join-Path $dir.FullName 'startup.pml') -ErrorAction SilentlyContinue
            if ($candidate -and !$candidate.PSIsContainer -and $candidate.Length -gt 0) {
                $candidate
            }
        })
    if (!$files.Count) {
        throw '这台电脑上没找到之前录制的 startup.pml。如果另存了该文件，请把它拖到「Analyze-Startup-Trace.cmd」上。'
    }
    return $files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
}

function Get-OriginalLogExcerpt($Source, [string]$RawRoot, [string]$Desktop) {
    if ($Source.Name -ne 'startup.pml' -or !$Source.Directory.Parent -or
        $Source.Directory.Parent.FullName -ne $RawRoot -or $Source.Directory.Name -notmatch '^IsaacLAN-诊断-\d{8}-\d{6}-[a-f0-9]{5}$') {
        return
    }
    $folders = @($Source.Directory.FullName)
    if ($Desktop) {
        $folders += [IO.Path]::Combine($Desktop, $Source.Directory.Name)
    }
    foreach ($folder in $folders) {
        $path = [IO.Path]::Combine($folder, '诊断报告.txt')
        if (![IO.File]::Exists($path)) {
            continue
        }
        try {
            $original = [IO.File]::ReadAllLines($path)
        } catch {
            continue
        }
        $notes = @($original | Where-Object {
                ($_ -match '^\[' -and $_ -match 'startup_extension=|startup_failure=|game_compatibility=|frontend_bridge=|frontend_error=|native_online_entry=') -or
                $_ -match '　事件 [0-9]+　|^  事件内进程/动作　|^未能读取日志　'
            })
        if ($notes.Count) {
            ''
            '【从同次录制的原报告保留的日志】'
            $notes
        }
        return
    }
}

function Invoke-Replay {
    $rawRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IsaacLAN-Diagnostics'
    $source = Get-ReplaySource $ReplayPml $rawRoot
    if (@(Get-Process -Name Procmon, Procmon64, Procmon64a -ErrorAction SilentlyContinue).Count) {
        throw '另一个 Process Monitor 窗口正在运行，请在那边完成保存、关闭窗口后再双击重新分析。'
    }
    $preset = Join-Path $PSScriptRoot 'IsaacLAN.pmc'
    if (![IO.File]::Exists($preset)) {
        throw '请先将整个诊断包解压到一个文件夹。'
    }
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    $id = [guid]::NewGuid().ToString('N')
    $candidateRoot = if ($OutputDirectory) {
        $OutputDirectory
    } elseif ($desktop -and [IO.Directory]::Exists($desktop)) {
        $desktop
    } else {
        $rawRoot
    }
    $name = 'IsaacLAN-复析-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $id.Substring(0, 5)
    $work = Join-Path ([IO.Path]::GetTempPath()) ('IsaacLAN-Replay-' + $id)
    $xmlFile = Join-Path $work 'events.xml'
    [void][IO.Directory]::CreateDirectory($work)
    $export = $null
    try {
        Write-Host ("正在读取已保存的记录　" + $source.FullName)
        $monitor = Get-MonitorExecutable $work
        $export = Start-TraceExport $monitor $source.FullName $preset $xmlFile
        $document = Read-TraceExport $export $xmlFile
        $notes = @('分析已保存的启动记录　' + $source.Directory.Name + '\' + $source.Name)
        $facts = Read-CaptureFacts $source $document
        if ($facts.Note) {
            $notes += $facts.Note
        }
        $lines = @(New-StartupReport $document $facts.Snapshots $facts.Security $notes $null '' -TraceOnly)
        $lines += @(Get-OriginalLogExcerpt $source $rawRoot $desktop)
        $lines = @($lines | ForEach-Object { [regex]::Replace([string]$_, '(?i)([a-z]:\\Users\\)[^\\]+(?=\\)', '$1<用户>') })
        $report = Join-Path (Join-Path $candidateRoot $name) '诊断报告.txt'
        try {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($report))
            [IO.File]::WriteAllLines($report, [string[]]$lines, [Text.UTF8Encoding]::new($true))
        } catch {
            if ($OutputDirectory -or $candidateRoot -eq $rawRoot) {
                throw
            }
            $report = Join-Path (Join-Path $rawRoot $name) '诊断报告.txt'
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($report))
            [IO.File]::WriteAllLines($report, [string[]]$lines, [Text.UTF8Encoding]::new($true))
        }
        foreach ($line in $lines) {
            if ($line -match '^(结果|处理)　') {
                Write-Host $line -ForegroundColor Cyan
            }
        }
        Write-Host "报告已保存　$report" -ForegroundColor Green
        if (!$NoOpen) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\notepad.exe') -ArgumentList ('"{0}"' -f $report)
        }
        Write-Output $report
    } finally {
        $done = !$export -or $export.HasExited
        if ($export) {
            $export.Dispose()
        }
        if ($done) {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Save-Snapshots($Map) {
    foreach ($s in @(Read-GameSnapshot)) {
        $stamp = if ($s.Started) {
            $s.Started.ToFileTimeUtc()
        } else {
            'unknown'
        }
        $key = "$($s.Id)/$stamp"
        $previous = $Map[$key]
        if ($previous -and $previous.Complete -and !$s.Complete) {
            continue
        }
        if ($s.Started -and $s.Exe) {
            $s.Launch = Get-LaunchContext $s $previous.Launch
        }
        $Map[$key] = $s
    }
}

function Test-MonitorExited($Process) {
    try {
        return $Process.HasExited
    } catch {
        # A standard user's process handle can lack query rights after UAC elevation.
        return $null -eq (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)
    }
}

function Wait-ForMenuSnapshot($Map) {
    Write-Host '请从 Steam 启动游戏并停在有问题的菜单。检测到游戏后会自动出报告。'
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($wait.Elapsed.TotalSeconds -lt 100 -and !$Map.Count) {
        Save-Snapshots $Map
        if (!$Map.Count) {
            Start-Sleep -Milliseconds 800
        }
    }
    if ($Map.Count) {
        Start-Sleep -Seconds 4
        Save-Snapshots $Map
    }
}

function Invoke-Capture {
    $startedAt = Get-Date
    $notes = [Collections.Generic.List[string]]::new()
    $snapshots = @{}
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    if (!$desktop -or ![IO.Directory]::Exists($desktop)) {
        $desktop = $PSScriptRoot
    }
    $id = [guid]::NewGuid().ToString('N')
    $runName = 'IsaacLAN-诊断-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $id.Substring(0, 5)
    $resultRoot = if ($OutputDirectory) {
        $OutputDirectory
    } else {
        $desktop
    }
    $rawRoot = if ($OutputDirectory) {
        $OutputDirectory
    } else {
        Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IsaacLAN-Diagnostics'
    }
    $folder = Join-Path $resultRoot $runName
    $rawFolder = Join-Path $rawRoot $runName
    $work = Join-Path ([IO.Path]::GetTempPath()) ('IsaacLANTrace-' + $id)
    $marker = Join-Path $work 'IsaacLanTrace.ready'
    $pml = Join-Path $rawFolder 'startup.pml'
    $xmlFile = Join-Path $work 'events.xml'
    $report = Join-Path $folder '诊断报告.txt'
    $preset = Join-Path $PSScriptRoot 'IsaacLAN.pmc'
    $captureStart = $null; $xml = $null; $monitor = $null; $capture = $null; $export = $null
    $sessionEnded = $true
    $basic = $SnapshotOnly.IsPresent
    try {
        [void][IO.Directory]::CreateDirectory($folder)
    } catch {
        if ($OutputDirectory) {
            throw
        }
        $folder = $rawFolder
        [void][IO.Directory]::CreateDirectory($folder)
        $report = Join-Path $folder '诊断报告.txt'
        $notes.Add('桌面目录无法写入，报告已改存到本地应用数据目录。')
    }
    [void][IO.Directory]::CreateDirectory($work)
    try {
        Write-Host "Isaac LAN 启动诊断 v$script:StartupDiagnosticVersion　｜　完成后会自动打开中文报告。"
        Save-Snapshots $snapshots
        if ($snapshots.Count) {
            $basic = $true
            Write-Host '发现正在运行的游戏，正在检查本次启动策略、已加载文件和日志…'
        }
        if (!$basic) {
            try {
                if (@(Get-Process -Name Procmon, Procmon64, Procmon64a -ErrorAction SilentlyContinue).Count) {
                    throw '已有 Process Monitor 正在运行。本次保留原有会话，改做基础检查。'
                }
                if (!(Test-Path -LiteralPath $preset -PathType Leaf)) {
                    throw '缺少 IsaacLAN.pmc，请先全部解压诊断包。'
                }
                $monitor = Get-MonitorExecutable $work
                Write-Host '请允许微软 Process Monitor 的 Windows 权限请求。首次使用若出现微软许可窗口，请阅读并选择是否同意。'
                $arguments = '/Quiet /Minimized /LoadConfig "{0}" /BackingFile "{1}" /Runtime 90' -f $preset, $pml
                [void][IO.Directory]::CreateDirectory($rawFolder)
                $capture = Start-Process -FilePath $monitor -Verb RunAs -ArgumentList $arguments -PassThru
                $sessionEnded = $false
                $readyDeadline = [datetime]::UtcNow.AddSeconds(75)
                while (![IO.File]::Exists($pml)) {
                    if (Test-MonitorExited $capture) {
                        $sessionEnded = $true; throw 'Process Monitor 在开始记录前已退出。'
                    }
                    if ([datetime]::UtcNow -gt $readyDeadline) {
                        throw '等待微软采集器就绪超时。'
                    }
                    Start-Sleep -Milliseconds 350
                }
                # Synchronize with Procmon's capture engine before asking for the Steam launch.
                $idle = Start-Process -FilePath $monitor -ArgumentList '/WaitForIdle' -PassThru -WindowStyle Hidden
                try {
                    if (!$idle.WaitForExit(5000) -or $idle.ExitCode -ne 0) {
                        $notes.Add('就绪信号未返回，报告将用本次文件活动核对采集起点。')
                    }
                } finally {
                    $idle.Dispose()
                }
                if (Test-MonitorExited $capture) {
                    throw 'Process Monitor 没有保持记录状态。'
                }
                [IO.File]::WriteAllText($marker, $id)
                $captureStart = [datetime]::UtcNow
                Write-Host ''
                Write-Host '>>> 现在从 Steam 启动以撒，选存档并打开「联机模式」。请停在有问题的画面。' -ForegroundColor Cyan
                Write-Host '录制约 90 秒后自动结束，报告会自行打开。'
                $watch = [Diagnostics.Stopwatch]::StartNew()
                $nextMessage = 15
                while (!(Test-MonitorExited $capture) -and $watch.Elapsed.TotalSeconds -lt 110) {
                    Save-Snapshots $snapshots
                    if ($watch.Elapsed.TotalSeconds -ge $nextMessage) {
                        $remain = [math]::Max(0, 90 - [int]$watch.Elapsed.TotalSeconds)
                        Write-Host "正在记录，约剩 $remain 秒…"
                        $nextMessage += 15
                    }
                    Start-Sleep -Milliseconds 1400
                }
                $sessionEnded = Test-MonitorExited $capture
                if (!$sessionEnded) {
                    throw '采集器尚未结束。本次保留现场文件，未结束其他程序。'
                }
                Save-Snapshots $snapshots
                if (!(Test-Path -LiteralPath $pml -PathType Leaf)) {
                    throw '采集器未生成 PML 文件。'
                }
                Write-Host '正在分析 DLL 加载、文件访问和调用栈…'
                $export = Start-TraceExport $monitor $pml $preset $xmlFile
                $xml = Read-TraceExport $export $xmlFile
                $notes.Add('已读取本次 Process Monitor 原始跟踪。PML 仅保存在本机。')
            } catch {
                if ($captureStart -and $sessionEnded -and [IO.File]::Exists($pml)) {
                    $notes.Add('启动已录制，生成跟踪报告时遇到错误。可双击「Analyze-Startup-Trace.cmd」重读这份记录。　' + $_.Exception.Message)
                } else {
                    $notes.Add('启动跟踪未完整完成　' + $_.Exception.Message)
                }
                Write-Host $notes[$notes.Count - 1] -ForegroundColor Yellow
                $basic = $true
            }
        } else {
            $notes.Add('检查了正在运行的游戏、安装文件和可读的 Windows 事件。')
        }

        if ($basic) {
            Save-Snapshots $snapshots
            if (!$SnapshotOnly -and !$snapshots.Count -and !($captureStart -and $sessionEnded -and [IO.File]::Exists($pml))) {
                Wait-ForMenuSnapshot $snapshots
            }
        }
        $endTime = Get-Date
        $since = $startedAt.AddSeconds(-2)
        if ($basic -and !$captureStart) {
            # When attached to a running game, include its startup, with a bounded history.
            $earliest = $snapshots.Values | Where-Object Started | Sort-Object Started | Select-Object -First 1
            if ($earliest -and $earliest.Started.ToLocalTime() -lt $since) {
                $since = $earliest.Started.ToLocalTime().AddSeconds(-2)
                if ($since -lt $endTime.AddDays(-1)) {
                    $since = $endTime.AddDays(-1)
                }
            }
        }
        $notes.Add(('Windows 事件查询时段　{0:yyyy-MM-dd HH:mm:ss} 至 {1:yyyy-MM-dd HH:mm:ss}' -f $since, $endTime))
        try {
            $security = @(Get-SecurityEvidence $since $endTime)
        } catch {
            $security = @()
            $notes.Add('Windows 事件查询未完成　' + $_.Exception.Message)
        }
        try {
            $lines = @(New-StartupReport $xml @($snapshots.Values) $security $notes.ToArray() $captureStart $marker)
        } catch {
            $lines = @('结果　【证据不足】本次分析遇到错误。', ('依据　' + $_.Exception.Message), '处理　请把这份报告发给维护者。') + $notes.ToArray()
            if ([IO.File]::Exists($pml)) {
                $lines += '原始启动记录的位置见下文。'
            }
            foreach ($s in $snapshots.Values) {
                $lines += "游戏 PID $($s.Id)　$($s.Exe)"; $lines += $s.Modules
            }
        }
        if ([IO.File]::Exists($pml)) {
            if ($sessionEnded -and $captureStart) {
                try {
                    Save-CaptureFacts $pml $id @($snapshots.Values) $security
                } catch {
                    $lines += '本次补充快照未能保存，当前报告仍包含已读取的结果。'
                }
            }
            $displayRaw = if (!$OutputDirectory) {
                '%LOCALAPPDATA%\IsaacLAN-Diagnostics\' + $runName + '\startup.pml'
            } else {
                $pml
            }
            $lines += '原始录制仅保存在本机　' + $displayRaw
        }
        $lines = @($lines | ForEach-Object { [regex]::Replace([string]$_, '(?i)([a-z]:\\Users\\)[^\\]+(?=\\)', '$1<用户>') })
        try {
            [IO.File]::WriteAllLines($report, [string[]]$lines, [Text.UTF8Encoding]::new($true))
        } catch {
            if ($OutputDirectory -or $folder -eq $rawFolder) {
                throw
            }
            [void][IO.Directory]::CreateDirectory($rawFolder)
            $report = Join-Path $rawFolder '诊断报告.txt'
            [IO.File]::WriteAllLines($report, [string[]]$lines, [Text.UTF8Encoding]::new($true))
        }
        foreach ($line in $lines) {
            if ($line -match '^(结果|处理)　') {
                Write-Host $line -ForegroundColor Cyan
            }
        }
        Write-Host "报告已保存　$report" -ForegroundColor Green
        if (!$NoOpen) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\notepad.exe') -ArgumentList ('"{0}"' -f $report)
        }
        Write-Output $report
    } finally {
        # /Runtime closes only the recorder we started. Never call Procmon's global /Terminate.
        if ($capture) {
            $sessionEnded = Test-MonitorExited $capture; $capture.Dispose()
        }
        $exportDone = $true
        if ($export) {
            $exportDone = $export.HasExited; $export.Dispose()
        }
        if ($sessionEnded -and $exportDone) {
            Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$mutex = [Threading.Mutex]::new($false, 'Local\IsaacLAN-StartupDiagnostic-v1')
$held = $false
try {
    try {
        $held = $mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $held = $true
    }
    if (!$held) {
        throw '本诊断已经在运行，请使用原来的窗口。'
    }
    if ($ReplayLatest -or $ReplayPml) {
        Invoke-Replay
    } else {
        Invoke-Capture
    }
} catch {
    Write-Host ("诊断无法完成　" + $_.Exception.Message) -ForegroundColor Red
    exit 1
} finally {
    if ($held) {
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
