# Bind saved observations to the recorder's unique marker and the exact process instance.
function Save-CaptureFacts([string]$Pml, [string]$TraceId, $Snapshots, $Security) {
    $rows = @(foreach ($s in $Snapshots) {
            if (!$s.Started -or !$s.Exe) {
                continue
            }
            [pscustomobject]@{ Id = $s.Id; Started = [string]$s.Started.ToFileTimeUtc(); Exe = $s.Exe; Modules = @($s.Modules);
                Complete = $s.Complete; ErrorText = $s.ErrorText; Launch = $s.Launch; Install = $s.Install; LogLines = @($s.LogLines)
            }
        })
    $entries = @(foreach ($e in $Security) {
            if (!$e.Time) {
                continue
            }
            [pscustomobject]@{ Kind = $e.Kind; Provider = $e.Provider; Time = [string]$e.Time.ToUniversalTime().ToFileTimeUtc();
                Path = $e.Path; Actor = $e.Actor; CanonicalPath = (ConvertTo-EventPath $e.Path); CanonicalActor = (ConvertTo-EventPath $e.Actor);
                RequestPid = $e.RequestPid; Action = $e.Action; Id = $e.Id
            }
        })
    $data = [ordered]@{ Format = 3; Trace = $TraceId; Length = (Get-Item -LiteralPath $Pml).Length;
        Snapshots = $rows; Security = $entries
    }
    $dest = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Pml), 'startup-facts.json')
    $temp = $dest + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp, ($data | ConvertTo-Json -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, $dest)
    } finally {
        if ([IO.File]::Exists($temp)) {
            [IO.File]::Delete($temp)
        }
    }
}

function Read-CaptureFacts($Source, $Document) {
    $empty = [pscustomobject]@{ Snapshots = @(); Security = @(); Note = '' }
    $file = [IO.Path]::Combine($Source.DirectoryName, 'startup-facts.json')
    if (![IO.File]::Exists($file)) {
        return $empty
    }
    try {
        if ((Get-Item -LiteralPath $file).Length -gt 2MB) {
            throw 'size'
        }
        $data = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        if ($data.Format -ne 3 -or $data.Trace -notmatch '^[a-f0-9]{32}$' -or $data.Length -ne $Source.Length) {
            throw 'identity'
        }
        $suffix = '\IsaacLANTrace-' + $data.Trace + '\IsaacLanTrace.ready'
        $valid = $false
        foreach ($ev in $Document.SelectNodes('/procmon/eventlist/event[Operation="WriteFile" and Result="SUCCESS"]')) {
            if ((Get-XmlText $ev 'Process_Name') -eq 'powershell.exe' -and (Get-XmlText $ev 'Path').EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) {
                $valid = $true; break
            }
        }
        if (!$valid) {
            throw 'marker'
        }
        $targets = @(Get-TraceTargets $Document @())
        $snapshots = @(foreach ($row in $data.Snapshots) {
                $time = [datetime]::FromFileTimeUtc([long]$row.Started)
                $hits = @($targets | Where-Object { $_.Id -eq $row.Id -and $_.Exe -eq $row.Exe -and $_.Started -and [math]::Abs(($_.Started - $time).TotalMilliseconds) -lt 100 })
                if ($hits.Count -eq 1) {
                    $row.Started = $time; $row
                }
            })
        $events = @(foreach ($e in $data.Security) {
                $e.Time = [datetime]::FromFileTimeUtc([long]$e.Time); $e
            })
        return [pscustomobject]@{ Snapshots = $snapshots; Security = $events; Note = '已按录制标记、游戏路径、启动时间和 PID 核对随录制保存的 v3 快照。' }
    } catch {
        $empty.Note = '旁边的补充快照无法与这份 PML 匹配，本次仅使用录制中可以证实的事实。'; return $empty
    }
}
