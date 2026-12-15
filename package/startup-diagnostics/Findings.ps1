# Live observations are captured by the 32-bit PowerShell host, alongside its module snapshot.
function Import-LaunchPolicy {
    if (!('IsaacLanLaunchPolicy' -as [type])) {
        Add-Type -LiteralPath (Join-Path $PSScriptRoot 'LaunchPolicy.cs') -ErrorAction Stop
    }
}

function Read-CompatibilityLayer([string]$Path, [string]$Hive, [string]$View) {
    $base = $key = $null
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, $View)
        $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers')
        if ($key) {
            $key.GetValue($Path, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
    } finally {
        if ($key) {
            $key.Dispose()
        }
        if ($base) {
            $base.Dispose()
        }
    }
}

function Get-SavedCompatibility([string]$Path) {
    if (!$Path) {
        return
    }
    $views = if ([Environment]::Is64BitOperatingSystem) {
        'Registry64', 'Registry32'
    } else {
        'Registry32'
    }
    # The two registry views can expose the same value. Report each checkbox once per scope.
    foreach ($hive in 'CurrentUser', 'LocalMachine') {
        $unreadable = $false
        $flags = @(foreach ($view in $views) {
                try {
                    (Read-CompatibilityLayer $Path $hive $view) -split '\s+'
                } catch {
                    $unreadable = $true
                }
            })
        $mode = $flags -match '^(WIN95|WIN98|WIN2000|WINXPSP[23]|VISTARTM|VISTASP[12]|WIN7RTM|WIN8RTM|WIN81RTM)$' | Select-Object -First 1
        $fullscreen = $flags -contains 'DISABLEDXMAXIMIZEDWINDOWEDMODE'
        if ($mode -or $fullscreen -or $unreadable) {
            [pscustomobject]@{ Exe = $Path; Hive = $hive; Mode = $mode; DisableFullscreen = $fullscreen; Unreadable = $unreadable }
        }
    }
}

function Get-LaunchContext($Snapshot, $Previous) {
    $context = [pscustomobject]@{ PreferSystem32 = 'UNKNOWN'; Parent = ''; ParentId = $null; ErrorText = ''; Compatibility = @() }
    if (!$Snapshot.Started) {
        return $context
    }
    try {
        Import-LaunchPolicy
        $enabled = [IsaacLanLaunchPolicy]::ReadPreferSystem32($Snapshot.Id, $Snapshot.Started.ToFileTimeUtc())
        $context.PreferSystem32 = if ($enabled) {
            'ON'
        } else {
            'OFF'
        }
    } catch {
        $context.ErrorText = $_.Exception.GetBaseException().Message
    }
    if ($Previous) {
        if ($Previous.PreferSystem32 -eq 'CHANGED' -or
            ($context.PreferSystem32 -in 'ON', 'OFF' -and $Previous.PreferSystem32 -in 'ON', 'OFF' -and $Previous.PreferSystem32 -ne $context.PreferSystem32)) {
            $context.PreferSystem32 = 'CHANGED'
        } elseif ($context.PreferSystem32 -eq 'UNKNOWN' -and $Previous.PreferSystem32 -in 'ON', 'OFF') {
            $context.PreferSystem32 = $Previous.PreferSystem32
        }
        $context.Parent = $Previous.Parent
        $context.ParentId = $Previous.ParentId
        $context.Compatibility = $Previous.Compatibility
        return $context
    }
    $context.Compatibility = @(Get-SavedCompatibility $Snapshot.Exe)
    try {
        $child = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $Snapshot.Id) -Property ParentProcessId, CreationDate, SessionId -ErrorAction Stop
        if ($child -and [math]::Abs(($child.CreationDate.ToUniversalTime() - $Snapshot.Started).TotalMilliseconds) -lt 1) {
            # The x86 host cannot reliably read a 64-bit Steam path via Process.MainModule.
            $parent = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $child.ParentProcessId) -Property Name, ExecutablePath, CreationDate, SessionId -ErrorAction Stop
            if ($parent -and $parent.SessionId -eq $child.SessionId -and $parent.CreationDate.ToUniversalTime() -le $Snapshot.Started) {
                $context.Parent = $parent.Name
                $context.ParentId = $child.ParentProcessId
                if ($parent.Name -eq 'steam.exe' -and [IO.Path]::GetFileName($parent.ExecutablePath) -eq 'steam.exe') {
                    $context.Compatibility += @(Get-SavedCompatibility $parent.ExecutablePath)
                }
            }
        }
    } catch {
    }
    return $context
}

function Get-InstallFacts([string]$Directory) {
    $info = [pscustomobject]@{ State = 'Unknown'; Version = ''; Evidence = '未能核对游戏目录的安装文件。' }
    $file = Join-Path $Directory 'winmm.dll'
    $record = Join-Path $Directory 'isaac-lan\installation.json'
    try {
        try {
            $null = [IO.File]::GetAttributes($file)
        } catch [IO.FileNotFoundException] {
            $info.State = 'Missing'
        } catch [IO.DirectoryNotFoundException] {
            $info.State = 'Missing'
        }
        if ($info.State -eq 'Missing') {
            $info.Evidence = '检查时，实际游戏目录没有 winmm.dll。'; return $info
        }
        $info.State = 'Unverified'
        $info.Evidence = '游戏目录有 winmm.dll，缺少可用的安装记录来核对其归属。'
        if (![IO.File]::Exists($record) -or (Get-Item -LiteralPath $record).Length -gt 1MB) {
            return $info
        }
        $manifest = [IO.File]::ReadAllText($record) | ConvertFrom-Json -ErrorAction Stop
        if ($manifest.extension_version -match '^\d+\.\d+\.\d+$') {
            $info.Version = $manifest.extension_version
        }
        $expected = $manifest.files.'winmm.dll'
        if ($expected -isnot [string] -or $expected -notmatch '^[0-9a-f]{64}$') {
            return $info
        }
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash -eq $expected) {
            $info.State = 'Match'; $info.Evidence = '游戏目录的 winmm.dll 通过了本机安装记录的 SHA-256 校验。'
        } else {
            $info.State = 'Mismatch'; $info.Evidence = '游戏目录的 winmm.dll 与本机安装记录的 SHA-256 不同。'
        }
    } catch {
        $info.State = 'Unknown'; $info.Evidence = '读取安装记录或校验文件时失败。'
    }
    return $info
}

function ConvertTo-EventPath([string]$Path) {
    if (!$Path) {
        return ''
    }
    $value = $Path.Trim().Trim('"') -replace '^file:_', '' -replace '^\\\?\?\\', '' -replace '^\\\\\?\\', ''
    if ($value.StartsWith('%OSDRIVE%', [StringComparison]::OrdinalIgnoreCase)) {
        $value = $env:SystemDrive + $value.Substring(9)
    }
    if ($value.StartsWith('\Device\', [StringComparison]::OrdinalIgnoreCase)) {
        try {
            Import-LaunchPolicy
            foreach ($drive in [Environment]::GetLogicalDrives()) {
                $letter = $drive.Substring(0, 2)
                $device = [IsaacLanLaunchPolicy]::GetVolumeDevice($letter)
                if ($device -and $value.StartsWith($device + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    return $letter + $value.Substring($device.Length)
                }
            }
        } catch {
        }
    }
    return $value
}

function Get-MatchingBlock($Game, $Security, [string]$File) {
    if (!$Game.Started) {
        return
    }
    foreach ($entry in $Security) {
        if ($entry.Id -notin 3033, 3077, 8004 -or !$entry.Time) {
            continue
        }
        $eventPath = if ($entry.CanonicalPath) {
            $entry.CanonicalPath
        } else {
            ConvertTo-EventPath $entry.Path
        }
        if ($eventPath -ne $File) {
            continue
        }
        $seconds = ($entry.Time.ToUniversalTime() - $Game.Started).TotalSeconds
        if ($seconds -lt -1 -or $seconds -gt 120) {
            continue
        }
        $actor = if ($entry.CanonicalActor) {
            $entry.CanonicalActor
        } else {
            ConvertTo-EventPath $entry.Actor
        }
        if ($actor -match '^[a-z]:\\' -and $actor -ne $Game.Exe) {
            continue
        }
        if ($entry.RequestPid) {
            if ($entry.RequestPid -ne $Game.Id) {
                continue
            }
        } elseif ($actor -ne $Game.Exe) {
            continue
        }
        return $entry
    }
}

# Only use access attempts from this process instance, in order, up to the first system Load Image.
function Get-LoaderAccess($Events, [string]$Loader, [string]$WindowsRoot) {
    $summary = [pscustomobject]@{ Outcome = ''; First = $null; Last = $null; System = $null; ProbeFailure = $null }
    foreach ($event in $Events) {
        $op = Get-XmlText $event 'Operation'
        $result = Get-XmlText $event 'Result'
        $path = Get-XmlText $event 'Path'
        if ($op -eq 'Load Image' -and $result -eq 'SUCCESS' -and (Get-SystemWinmm $path $WindowsRoot)) {
            $summary.System = $event
            break
        }
        if ($path -ne $Loader -or $op -notin 'CreateFile', 'QueryOpen', 'CreateFileMapping', 'Load Image') {
            continue
        }
        if (!$summary.First) {
            $summary.First = $event
        }
        if ($result -in 'SUCCESS', 'ACCESS DENIED', 'SHARING VIOLATION', 'INVALID IMAGE HASH', 'INVALID IMAGE FORMAT', 'BAD IMAGE', 'NAME NOT FOUND', 'PATH NOT FOUND') {
            $summary.Last = $event
            $summary.Outcome = $result
        }
    }
    return $summary
}

function Get-InstalledProbeFailure($Events, [string]$Directory) {
    $known = @('isaac_lan_probe.dll', 'isaac-lan\backends\repentance\isaac_lan_probe.dll', 'isaac-lan\backends\repentance_plus\isaac_lan_probe.dll') |
        ForEach-Object { [IO.Path]::Combine($Directory, $_) }
    $failure = $null
    foreach ($ev in $Events) {
        if ((Get-XmlText $ev 'Path') -notin $known -or (Get-XmlText $ev 'Operation') -notin 'CreateFile', 'QueryOpen', 'CreateFileMapping', 'Load Image') {
            continue
        }
        $result = Get-XmlText $ev 'Result'
        if ($result -eq 'SUCCESS') {
            $failure = $null
        } elseif ($result -in 'ACCESS DENIED', 'SHARING VIOLATION', 'INVALID IMAGE HASH', 'INVALID IMAGE FORMAT', 'BAD IMAGE', 'NAME NOT FOUND', 'PATH NOT FOUND') {
            $failure = $ev
        }
    }
    return $failure
}

function New-Finding([string]$Level, [string]$Reason, [string]$Evidence, [string]$Action) {
    [pscustomobject]@{ Level = $Level; Reason = $Reason; Evidence = $Evidence; Action = $Action }
}

function Get-CompatibilityAction($Settings, [bool]$TraceOnly) {
    $steps = @(foreach ($item in $Settings) {
            $options = @()
            if ($item.Mode -eq 'WIN8RTM') {
                $options += '「以兼容模式运行这个程序」（Windows 8）'
            } elseif ($item.Mode) {
                $options += '「以兼容模式运行这个程序」'
            }
            if ($item.DisableFullscreen) {
                $options += '「禁用全屏优化」'
            }
            if (!$options.Count) {
                continue
            }
            $scope = if ($item.Hive -eq 'LocalMachine') {
                '打开「更改所有用户的设置」'
            } else {
                '当前用户'
            }
            "         $($item.Exe)（$scope）　$($options -join '、')"
        })
    if (!$steps.Count) {
        return
    }
    @(
        '1. 退出游戏，在 Steam 左上角选择「Steam → 退出」，等客户端完全关闭。'
        '      2. 右键下列程序，打开「属性 → 兼容性」，取消勾选对应选项并保存。'
        if ($TraceOnly) {
            '         以下是录制时保存的设置，已取消的选项可跳过。'
        }
        $steps
        '      3. 重新打开 Steam，从库中启动游戏，选好存档后进入「联机模式（Online）」。'
        '      看到「局域网联机」或直接看到「创建房间」「加入房间」就可以了。若仍无入口，停在菜单再次运行 Diagnose-Startup.cmd。'
    ) -join [Environment]::NewLine
}

function Get-StartupFinding($Game, $Paths, $LocalDisk, $Access, $Block, $LogLines, [bool]$FullTrace, [string]$WindowsRoot, [bool]$TraceOnly) {
    $folder = [IO.Path]::GetDirectoryName($Game.Exe)
    $local = [IO.Path]::Combine($folder, 'winmm.dll')
    $prefix = $folder.TrimEnd('\') + '\'
    $localLoaded = $local -in $Paths
    $probe = @($Paths | Where-Object { $_ -and [IO.Path]::GetFileName($_) -eq 'isaac_lan_probe.dll' -and $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    $system = @($Paths | Where-Object { $_ -and (Get-SystemWinmm $_ $WindowsRoot) })
    $correlatedLog = @($LogLines | Where-Object { $_ -match ('\[pid=' + $Game.Id + '\]') })
    $failure = $correlatedLog | Where-Object { $_ -match 'startup_failure=|game_compatibility=FAILED' } | Select-Object -Last 1
    if ($failure) {
        if ($failure -match 'startup_failure=(Isaac LAN 无法初始化（code \d+ / [A-Z_]+）.*)$') {
            $paragraphs = @($Matches[1].Replace('\r\n', '\n') -split '\\n\\n')
            if ($paragraphs.Count -ge 3) {
                $reason = ($paragraphs[1] -split '\\n', 2)[0].Trim()
                $action = $paragraphs[-1].Trim()
                if ($reason -and $action) {
                    return New-Finding '已定位' $reason $paragraphs[0] $action
                }
            }
        }
        $action = '按本次启动弹窗中的错误码和处理建议操作。'
        if ($failure -match 'GAME_COMPATIBILITY|game_compatibility=FAILED') {
            $action = '核对游戏构建与当前 Isaac LAN 安装包支持的构建，使用适配该版本的安装包。'
        }
        return New-Finding '已定位' 'Isaac LAN 已启动，在初始化时报告错误。' $failure $action
    }
    $frontend = $correlatedLog | Where-Object { $_ -match 'frontend_error=|frontend_bridge=READY|native_online_entry=(OPEN|OFFICIAL)\b' } | Select-Object -Last 1
    if ($frontend -match 'frontend_error=') {
        return New-Finding '已定位' '游戏已经运行 Isaac LAN，联机菜单初始化或运行出错。' $frontend '把这份报告发给维护者，报告中已附本次菜单错误。'
    }
    if ($frontend -match 'native_online_entry=OFFICIAL') {
        return New-Finding '已定位到菜单操作' '本次已从 Isaac LAN 菜单切换到游戏的官方联机界面。' $frontend '返回存档主菜单，再进入「联机模式」，选择「局域网联机」。'
    }
    if ($frontend -match 'native_online_entry=OPEN') {
        return New-Finding '菜单已有启动记录' '本次已经打开过 Isaac LAN 的联机菜单。' $frontend '若打开的页面缺少「局域网联机」，请把这份报告和该页面的截图发给维护者。'
    }
    if ($frontend) {
        return New-Finding '菜单已有启动记录' '游戏日志确认 Isaac LAN 的菜单代码已就绪。' $frontend '选择存档后进入「联机模式」。若仍只有官方界面，把这份报告和所见菜单的截图发给维护者。'
    }
    if ($probe.Count -or @($correlatedLog | Where-Object { $_ -match 'startup_extension=' }).Count) {
        return New-Finding '主体已加载' '游戏已经加载联机主体，尚未取得菜单就绪记录。' '本次游戏进程中发现了主体模块或主体自己的启动日志。' '选好存档并打开「联机模式」。仍无入口时，请保留这份报告和菜单截图。'
    }
    if ($Block -and !$localLoaded) {
        return New-Finding '有拦截记录' 'Windows 记录了对游戏目录联机加载器的拦截。' ("{0}，事件 {1}，{2}" -f $Block.Kind, $Block.Id, $Block.Path) '请让设备管理员按报告中的文件路径、事件编号核对应用控制规则。'
    }
    if (!$localLoaded -and $Access.Last -and $Access.Outcome -ne 'SUCCESS') {
        $evidence = Format-TraceEvent $Access.Last
        switch ($Access.Outcome) {
            'ACCESS DENIED' {
                return New-Finding '直接记录' '游戏访问本地 winmm.dll 时被拒绝。' $evidence '检查该文件对游戏账户的读取权限，并核对同一时间的 Windows 拦截事件。'
            }
            'SHARING VIOLATION' {
                return New-Finding '直接记录' '游戏打开本地 winmm.dll 时发生文件占用冲突。' $evidence '让正在更新或改写此文件的程序完成操作，退出游戏后再启动。'
            }
            { $_ -in 'INVALID IMAGE HASH', 'INVALID IMAGE FORMAT', 'BAD IMAGE' } {
                return New-Finding '直接记录' 'Windows 拒绝了本地加载器的签名校验或文件格式。' $evidence '核对当前版本 Windows x86 安装包与系统拦截记录，使用可信来源的完整包修复。'
            }
            { $_ -in 'NAME NOT FOUND', 'PATH NOT FOUND' } {
                return New-Finding '直接记录' '游戏启动时按实际游戏路径查找 winmm.dll，Windows 返回找不到文件或目录。' $evidence '退出游戏，运行完整包中的 Install.cmd，选报告里的 isaac-ng.exe；若文件之后才出现，安装完成后重新启动。'
            }
        }
    }
    if ($LocalDisk.State -eq 'Mismatch') {
        return New-Finding '文件不匹配' '实际游戏目录里的 winmm.dll 与 Isaac LAN 安装记录不符。' $LocalDisk.Evidence '先确认该文件属于哪个扩展，再按相应扩展的方式处理冲突，最后用 Isaac LAN 完整安装包修复。'
    }
    if ($localLoaded) {
        if ($Access.ProbeFailure) {
            $failed = $Access.ProbeFailure
            $result = Get-XmlText $failed 'Result'
            $label = switch ($result) {
                'ACCESS DENIED' {
                    '访问被拒绝'
                } 'SHARING VIOLATION' {
                    '文件被占用'
                }
                'INVALID IMAGE HASH' {
                    '签名校验失败'
                } 'INVALID IMAGE FORMAT' {
                    '映像格式无效'
                }
                'BAD IMAGE' {
                    '映像格式无效'
                } default {
                    '文件或路径未找到'
                }
            }
            return New-Finding '直接记录' ("本地加载器已运行，游戏访问安装目录中的联机主体时报告「" + $label + "」，随后未观察到主体加载。") (Format-TraceEvent $failed) '根据这项文件错误核对对应版本的安装文件、权限或占用情况，用完整包的 Install.cmd 修复。'
        }
        return New-Finding '已定位到加载阶段' '游戏目录的 winmm.dll 已加载，尚未观察到联机主体启动。' '本次已记录游戏目录中的模块。' '若有启动错误弹窗，请按错误码处理；否则用完整安装包核对对应版本的联机主体。'
    }
    if ($LocalDisk.State -eq 'Missing') {
        return New-Finding '缺少安装文件' '实际运行的游戏目录缺少 winmm.dll。' $LocalDisk.Evidence '退出游戏，运行完整包里的 Install.cmd，选择本报告列出的 isaac-ng.exe。'
    }
    $complete = $FullTrace -or ($Game.Snapshot -and $Game.Snapshot.Complete)
    if (!$complete -or !$system.Count) {
        return New-Finding '证据不足' '当前记录不足以判定本地加载器是否被跳过。' '尚未同时取得完整模块快照或启动覆盖，以及系统 winmm.dll 的加载记录。' '让游戏停在缺少入口的菜单后双击「Diagnose-Startup.cmd」。如果游戏提前退出，请在启动游戏前运行诊断。'
    }
    $policy = $Game.Snapshot.Launch.PreferSystem32
    # Saved settings suggest a reversible test. They do not establish which rules ran.
    $action = if ($LocalDisk.State -eq 'Match') {
        Get-CompatibilityAction $Game.Snapshot.Launch.Compatibility $TraceOnly
    }
    if ($policy -eq 'ON' -and $LocalDisk.State -eq 'Match' -and !$Access.First) {
        if (!$action) {
            $action = '从 Steam 菜单彻底退出客户端，从 Windows 开始菜单打开 Steam，再从库中启动游戏。若同样复现，将报告交给维护者核对策略来源。'
        }
        return New-Finding '最符合现有证据' '游戏进程启用了 Windows「系统目录优先」，实际加载了系统的 winmm.dll。' '已读到本次游戏进程的生效策略，游戏目录的加载器与安装记录一致。策略由谁设置尚无记录。' $action
    }
    if ($Access.Outcome -eq 'SUCCESS') {
        $observed = if ($Access.System) {
            '游戏成功访问过本地 winmm.dll，之后观察到系统副本加载。'
        } else {
            '游戏成功访问过本地 winmm.dll，快照中只观察到系统副本。'
        }
        if (!$action) {
            $action = '文件已能访问，访问成功仍不足以确定是哪一步选择了系统副本。请把这份报告交给维护者。'
        }
        return New-Finding '原因待确认' $observed (Format-TraceEvent $Access.Last) $action
    }
    $evidence = if ($FullTrace -and $Access.System -and !$Access.First) {
        '从游戏启动到系统副本首次加载，跟踪中没有本地 winmm.dll 的打开记录。'
    } else {
        '此次只观察到系统 winmm.dll。'
    }
    if ($policy -eq 'OFF') {
        $evidence += ' 实测「系统目录优先」为关闭。'
    } elseif ($policy -eq 'ON') {
        $evidence += ' 实测「系统目录优先」已启用，本地文件身份或首次访问过程仍欠缺证据。'
    } elseif ($policy -eq 'CHANGED') {
        $evidence += ' 采集中策略发生过变化，首次加载时的策略无法确定。'
    } elseif ($TraceOnly) {
        $evidence += ' 这份旧记录没有保存当时的进程策略。'
    } else {
        $evidence += ' 未能读取该进程的加载策略。'
    }
    if ($action) {
        return New-Finding '建议检查兼容性' '游戏目录的 winmm.dll 校验通过，但未看到 Isaac LAN 加载器启动。' ($evidence + ' 保存的兼容性设置可能影响启动，需复测确认。') $action
    }
    $action = if ($TraceOnly -and $null -eq $Game.Snapshot.Launch.Compatibility) {
        '这份录制没有保存兼容性设置。请在游戏停在菜单时双击「Diagnose-Startup.cmd」，检查当前游戏和 Steam 的设置。'
    } elseif ($FullTrace) {
        '请将这份报告发给维护者。单凭已加载模块和系统调用栈无法指认某个补丁。'
    } else {
        '如需查明首次文件访问，请先退出游戏，双击「Diagnose-Startup.cmd」，按窗口提示从 Steam 启动一次。'
    }
    return New-Finding '原因待确认' '系统副本已加载，未观察到游戏目录的加载器。' $evidence $action
}
