#Requires -Version 5.1
<#
.SYNOPSIS
    蹲守 WorkBuddy（或任意指定程序）的后台联网行为，记录它连了谁、连了多久、传了多少。

.DESCRIPTION
    每 N 秒采样一次系统 TCP 连接表和进程 IO 计数器，把目标进程的每一条外连写进 CSV，
    运行结束（Ctrl+C 或到时）自动生成中文汇总：每个远端地址的首见/末见/持续时长、
    解析到的域名、是否属于已知白名单、以及累计 IO 增量。

    PID -> 进程名 的映射走 Get-Process，普通用户权限即可。若权限受限完全枚举不到进程，
    可以加 -UseDnsMatching：退化为「DNS 缓存里属于 workbuddy 自家域名的 IP」来认连接，
    并在 Source 列标记 DnsMatch（只是兜底，判断精度低于 PID 匹配）。

.PARAMETER ProcessName
    要监控的进程名（不含 .exe），默认 WorkBuddy，支持通配。可以用逗号一次给多个，例如：
    'WorkBuddy,workbuddy-*,qm-helper'。WorkBuddy 会额外拉起编辑器监督进程和 qm-helper 遥测进程，
    想一网打尽时把它们都写上。

.PARAMETER InstallDir
    可选。只认该目录下启动的进程，避免同名程序混进来。

.PARAMETER IntervalSeconds
    采样间隔（秒），默认 5。

.PARAMETER DurationMinutes
    跑多少分钟，0 = 一直跑到 Ctrl+C，默认 0。

.PARAMETER MaxSamples
    最多采样多少次，0 = 不限。调试用。

.PARAMETER OutDir
    日志目录，默认脚本同级的 logs。

.PARAMETER UseDnsMatching
    兜底开关。仅在完全枚举不到目标进程时生效：用 DNS 缓存里 workbuddy 相关域名解析出的 IP
    反推连接。普通情况不需要，别加。

.PARAMETER OneShot
    只采样一次，直接打印当前连接和 IO，然后退出。

.EXAMPLE
    .\Watch-WorkBuddyNet.ps1

.EXAMPLE
    .\Watch-WorkBuddyNet.ps1 -IntervalSeconds 3 -DurationMinutes 480

.EXAMPLE
    .\Watch-WorkBuddyNet.ps1 -ProcessName 'DeepSeek Harness' -OneShot
#>
[CmdletBinding()]
param(
    [string]$ProcessName    = 'WorkBuddy',
    [string]$InstallDir     = '',
    [int]$IntervalSeconds   = 5,
    [int]$DurationMinutes   = 0,
    [int]$MaxSamples        = 0,
    [string]$OutDir         = '',
    [switch]$UseDnsMatching,
    [switch]$OneShot
)

$ErrorActionPreference = 'Continue'

# 控制台统一 UTF-8，避免中文乱码
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
    $OutputEncoding = New-Object System.Text.UTF8Encoding $false
} catch { }

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $PSScriptRoot 'logs'
}

# 允许的域名后缀（命中就不告警）。WorkBuddy 正常只会碰这些。
$script:KnownPatterns = @(
    'workbuddy\.cn$',
    'workbuddy\.ai$',
    'workbuddy\.com$',
    '\.tencent-cloud\.net$',
    '\.tencentcloudapi\.com$',
    '\.qcloud\.com$',
    '\.myqcloud\.com$',
    '\.tencent\.com$',
    '\.qq\.com$',
    '\.gtimg\.com$',
    '\.gtimg\.cn$',
    '\.qpic\.cn$',
    '\.dnse\d\.com$',
    '\.dnspod\.cn$',
    '\.weixin\.qq\.com$',
    '\.eodeliver\.com$',
    '\.txdl\d*\.com$',
    '\.qeodns\.com$'
)

# ---------------------------------------------------------------- 工具函数

function ConvertTo-CsvField {
    param($Value)
    if ($null -eq $Value) { return '""' }
    '"' + ([string]$Value -replace '"', '""') + '"'
}

function Split-Endpoint {
    param([string]$Endpoint)
    $ep = $Endpoint.Trim()
    if ($ep.StartsWith('[')) {
        $close = $ep.IndexOf(']')
        $addr = $ep.Substring(1, $close - 1)
        $port = 0
        if ($ep.Length -gt $close + 2) { [void][int]::TryParse($ep.Substring($close + 2), [ref]$port) }
        return [PSCustomObject]@{ Address = $addr; Port = $port }
    }
    $idx = $ep.LastIndexOf(':')
    if ($idx -lt 0) { return [PSCustomObject]@{ Address = $ep; Port = 0 } }
    $p = 0
    [void][int]::TryParse($ep.Substring($idx + 1), [ref]$p)
    [PSCustomObject]@{ Address = $ep.Substring(0, $idx); Port = $p }
}

function Get-TcpTable {
    $rows = New-Object System.Collections.ArrayList
    $out = & netstat.exe -ano 2>$null
    foreach ($line in $out) {
        if ($line -match '^\s*(TCP|TCPv6)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\d+)\s*$') {
            $local  = Split-Endpoint $matches[2]
            $remote = Split-Endpoint $matches[3]
            [void]$rows.Add([PSCustomObject]@{
                Proto         = $matches[1]
                LocalAddress  = $local.Address
                LocalPort     = $local.Port
                RemoteAddress = $remote.Address
                RemotePort    = $remote.Port
                State         = $matches[4]
                Pid           = [int]$matches[5]
            })
        }
    }
    return $rows
}

function Get-DnsCacheMap {
    # 返回 hashtable: IP -> List[域名]
    $map = @{}
    $ok = $false
    try {
        $entries = Get-DnsClientCache -ErrorAction Stop | Where-Object { $_.Data -match '^\d{1,3}(\.\d{1,3}){3}$' }
        foreach ($e in $entries) {
            $ip = $e.Data; $name = $e.Entry
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            if (-not $map.ContainsKey($ip)) { $map[$ip] = New-Object System.Collections.Generic.List[string] }
            if (-not $map[$ip].Contains($name)) { $map[$ip].Add($name) }
        }
        $ok = $true
    } catch { }

    if (-not $ok) {
        # 退路：解析 ipconfig /displaydns（对中文标签做兼容处理）
        $cur = $null
        foreach ($l in (& ipconfig.exe /displaydns 2>$null)) {
            if ($l -match ':\s*([A-Za-z0-9_\-\.]+\.[A-Za-z]{2,})\s*$') { $cur = $matches[1]; continue }
            if ($cur -and $l -match ':\s*(\d{1,3}(\.\d{1,3}){3})\s*$') {
                $ip = $matches[1]
                if (-not $map.ContainsKey($ip)) { $map[$ip] = New-Object System.Collections.Generic.List[string] }
                if (-not $map[$ip].Contains($cur)) { $map[$ip].Add($cur) }
            }
        }
    }
    return $map
}

function Test-KnownName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    foreach ($p in $script:KnownPatterns) {
        if ($Name -match $p) { return $true }
    }
    return $false
}

function Get-TargetProcesses {
    $list = New-Object System.Collections.ArrayList
    $names = @($ProcessName -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($names.Count -eq 0) { $names = @('WorkBuddy') }
    $seenIds = @{}

    # 首选：Get-Process（普通用户可见全量进程）
    foreach ($n in $names) {
        try {
            foreach ($p in @(Get-Process -Name "$n*" -ErrorAction Stop)) {
                if ($seenIds.ContainsKey([int]$p.Id)) { continue }
                $seenIds[[int]$p.Id] = $true
                $path = ''
                try { $path = $p.Path } catch { }
                [void]$list.Add([PSCustomObject]@{ Id = [int]$p.Id; Name = $p.ProcessName; Path = $path })
            }
        } catch { }
    }

    # 退路：WMI
    if ($list.Count -eq 0) {
        try {
            $orParts = @($names | ForEach-Object { "Name like '%" + $_.Replace("'", "''") + "%'" })
            $filter = 'ProcessId > 0 AND (' + ($orParts -join ' OR ') + ')'
            foreach ($w in @(Get-CimInstance Win32_Process -Filter $filter -ErrorAction Stop)) {
                [void]$list.Add([PSCustomObject]@{
                    Id   = [int]$w.ProcessId
                    Name = ($w.Name -replace '\.exe$', '')
                    Path = $w.ExecutablePath
                })
            }
        } catch { }
    }

    if ($InstallDir) {
        $list = @($list | Where-Object { $_.Path -and $_.Path.StartsWith($InstallDir, [StringComparison]::OrdinalIgnoreCase) })
    }
    return $list
}

function Get-ProcessIoSnapshot {
    param([int[]]$Ids)
    # 返回 hashtable: PID -> 累计 IO 字节（Other 含网络/设备 IO）
    $map = @{}
    if (-not $Ids -or $Ids.Count -eq 0) { return $map }

    # 首选：Win32_Process 的累计传输字节，语义清晰且普通用户可读
    try {
        $filter = (($Ids | Select-Object -Unique | ForEach-Object { "ProcessId=$_" }) -join ' OR ')
        foreach ($r in @(Get-CimInstance Win32_Process -Filter $filter -ErrorAction Stop)) {
            $map[[int]$r.ProcessId] = [PSCustomObject]@{
                Read  = [double]$r.ReadTransferCount
                Write = [double]$r.WriteTransferCount
                Other = [double]$r.OtherTransferCount
            }
        }
        if ($map.Count -gt 0) { return $map }
    } catch { }

    # 退路：性能计数器原始值（也是累计量）
    try {
        foreach ($r in @(Get-CimInstance Win32_PerfRawData_PerfProc_Process -ErrorAction Stop)) {
            $procId = [int]$r.IDProcess
            if ($procId -le 0 -or $Ids -notcontains $procId) { continue }
            $map[$procId] = [PSCustomObject]@{
                Read  = [double]$r.IOReadBytesPersec
                Write = [double]$r.IOWriteBytesPersec
                Other = [double]$r.IOOtherBytesPersec
            }
        }
    } catch { }
    return $map
}

function Get-IpScope {
    param([string]$Address)
    if ($Address -match '^(127\.|::1$|0\.0\.0\.0$|::$|::ffff:127\.)') { return 'loopback' }
    if ($Address -match '^(10\.|192\.168\.|169\.254\.|fe80|fc|fd|::ffff:10\.|::ffff:192\.168\.)') { return 'private' }
    if ($Address -match '^172\.(1[6-9]|2\d|3[01])\.') { return 'private' }
    return 'public'
}

function Format-Duration {
    param([TimeSpan]$Span)
    if ($Span.TotalHours -ge 1) { return ('{0:00}:{1:00}:{2:00}' -f [int]$Span.TotalHours, $Span.Minutes, $Span.Seconds) }
    return ('{0:00}:{1:00}' -f $Span.Minutes, $Span.Seconds)
}

function Write-Line {
    param([string]$Text, [string]$Color = 'Gray')
    try { Write-Host $Text -ForegroundColor $Color } catch { Write-Output $Text }
}

# ---------------------------------------------------------------- 开场

if ($IntervalSeconds -lt 1) { $IntervalSeconds = 1 }
if ($OneShot) { $MaxSamples = 1 }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
$csvPath    = Join-Path $OutDir "connections-$stamp.csv"
$sumPath    = Join-Path $OutDir "summary-$stamp.txt"
$utf8NoBom  = New-Object System.Text.UTF8Encoding $false

$header = 'Time,PID,Process,RemoteIP,RemotePort,State,Scope,Hostname,Known,IO_Other_MB,IO_Read_MB,IO_Write_MB,Source'
[System.IO.File]::WriteAllLines($csvPath, [string[]]@($header), $utf8NoBom)

Write-Line ""
Write-Line "===== WorkBuddy 联网蹲守 =====" 'Cyan'
Write-Line ("  目标进程   : {0}（自动加通配 *）" -f $ProcessName)
if ($InstallDir) { Write-Line ("  限定目录   : {0}" -f $InstallDir) }
Write-Line ("  采样间隔   : {0} 秒" -f $IntervalSeconds)
if ($OneShot) {
    Write-Line "  模式       : 单次采样"
} elseif ($DurationMinutes -gt 0) {
    Write-Line ("  运行时长   : {0} 分钟" -f $DurationMinutes)
} else {
    Write-Line "  运行时长   : 直到按 Ctrl+C"
}
Write-Line ("  明细 CSV   : {0}" -f $csvPath)
Write-Line ("  汇总 TXT   : {0}" -f $sumPath)
Write-Line ""

# ---------------------------------------------------------------- 主循环

$script:stopFlag = $false
try {
    $cancelHandler = [ConsoleCancelEventHandler]{
        param($sender, $e)
        $e.Cancel = $true
        $script:stopFlag = $true
    }
    [Console]::add_CancelKeyPress($cancelHandler)
} catch { }

$startTime = Get-Date
$deadline  = if ($DurationMinutes -gt 0) { $startTime.AddMinutes($DurationMinutes) } else { [datetime]::MaxValue }

$prevIo       = @{}
$dnsMap       = Get-DnsCacheMap
$procList     = @()
$agg          = @{}
$seenKeys     = @{}
$sampleIndex  = 0
$processSeen  = $false
$dnsFallbackHits = 0
$totalSamplesOk = 0

try {
    while (-not $script:stopFlag) {
        $now = Get-Date
        if ($now -ge $deadline) { break }
        if ($MaxSamples -gt 0 -and $sampleIndex -ge $MaxSamples) { break }

        $sampleIndex++
        $totalSamplesOk = $sampleIndex

        # 进程列表每 1 分钟刷新一次（间隔 5 秒时约 12 次采样）
        $refreshEvery = [math]::Max(1, [int](60 / $IntervalSeconds))
        if (($sampleIndex - 1) % $refreshEvery -eq 0) {
            $procList = @(Get-TargetProcesses)
        }
        # DNS 缓存每 5 分钟刷新
        if (($sampleIndex - 1) % ($refreshEvery * 5) -eq 0) {
            $dnsMap = Get-DnsCacheMap
        }

        $pidMap = @{}
        foreach ($p in $procList) { $pidMap[$p.Id] = $p }
        if ($pidMap.Count -gt 0) { $processSeen = $true }

        # DNS 兜底：只在完全认不出 PID 时才启用，且只认 WorkBuddy 自家域名
        $dnsIpSet = @{}
        if ($UseDnsMatching -and $pidMap.Count -eq 0) {
            foreach ($ip in $dnsMap.Keys) {
                foreach ($name in $dnsMap[$ip]) {
                    if ($name -match 'workbuddy') { $dnsIpSet[$ip] = $name; break }
                }
            }
        }

        $ioSnapshot = Get-ProcessIoSnapshot -Ids @($procList | ForEach-Object { $_.Id })
        $timeStr    = $now.ToString('yyyy-MM-dd HH:mm:ss')
        $csvRows    = New-Object System.Collections.ArrayList

        # 第一遍：筛出属于目标的连接，并统计每个进程本轮有几条连接
        $matched = New-Object System.Collections.ArrayList
        foreach ($c in (Get-TcpTable)) {
            if ($c.State -ne 'ESTABLISHED' -and $c.State -ne 'SYN_SENT') { continue }
            $scope = Get-IpScope $c.RemoteAddress
            if ($scope -eq 'loopback') { continue }

            $source = ''
            $procName = ''
            if ($pidMap.ContainsKey($c.Pid)) {
                $source   = 'Process'
                $procName = $pidMap[$c.Pid].Name
            } elseif ($dnsIpSet.ContainsKey($c.RemoteAddress)) {
                $source   = 'DnsMatch'
                $procName = ''
                $dnsFallbackHits++
            } else {
                continue
            }
            [void]$matched.Add([PSCustomObject]@{ Conn = $c; Scope = $scope; Source = $source; ProcName = $procName })
        }

        # 进程级 IO 增量按「该进程本轮的连接数」均摊，
        # 否则同一条增量会被写进该进程的每一条连接，汇总时成倍膨胀。
        $connCountByPid = @{}
        foreach ($m in $matched) {
            $pidKey = [int]$m.Conn.Pid
            $connCountByPid[$pidKey] = 1 + [int]$connCountByPid[$pidKey]
        }

        foreach ($m in $matched) {
            $c        = $m.Conn
            $scope    = $m.Scope
            $source   = $m.Source
            $procName = $m.ProcName

            $hostName = ''
            if ($dnsMap.ContainsKey($c.RemoteAddress)) {
                $hostName = ($dnsMap[$c.RemoteAddress] -join '; ')
            }

            $known = '?'
            if ($hostName) {
                if (Test-KnownName $hostName) { $known = 'yes' } else { $known = 'NO' }
            }

            $dOther = ''; $dRead = ''; $dWrite = ''
            if ($ioSnapshot.ContainsKey($c.Pid)) {
                $cur = $ioSnapshot[$c.Pid]
                if ($prevIo.ContainsKey($c.Pid)) {
                    $div = [math]::Max(1, [int]$connCountByPid[[int]$c.Pid])
                    $prev = $prevIo[$c.Pid]
                    $dOther = [math]::Round((($cur.Other - $prev.Other) / $div) / 1MB, 3)
                    $dRead  = [math]::Round((($cur.Read  - $prev.Read)  / $div) / 1MB, 3)
                    $dWrite = [math]::Round((($cur.Write - $prev.Write) / $div) / 1MB, 3)
                }
            }

            $fields = @($timeStr, $c.Pid, $procName, $c.RemoteAddress, $c.RemotePort,
                        $c.State, $scope, $hostName, $known, $dOther, $dRead, $dWrite, $source)
            [void]$csvRows.Add((($fields | ForEach-Object { ConvertTo-CsvField $_ }) -join ','))

            # 聚合
            $key = "$($c.RemoteAddress):$($c.RemotePort)"
            if (-not $agg.ContainsKey($key)) {
                $agg[$key] = [PSCustomObject]@{
                    Remote   = $key
                    Host     = $hostName
                    Known    = $known
                    Scope    = $scope
                    First    = $now
                    Last     = $now
                    Hits     = 0
                    Pids     = @{}
                    SumOther = 0.0
                    SumRead  = 0.0
                    SumWrite = 0.0
                }
            }
            $a = $agg[$key]
            $a.Last = $now
            $a.Hits++
            if ($hostName -and -not $a.Host) { $a.Host = $hostName }
            if ($known -eq 'yes') { $a.Known = 'yes' }
            elseif ($known -eq 'NO' -and $a.Known -ne 'yes') { $a.Known = 'NO' }
            if ($procName) { $a.Pids[[int]$c.Pid] = $procName }
            if ($dOther -ne '') { $a.SumOther += [double]$dOther }
            if ($dRead  -ne '') { $a.SumRead  += [double]$dRead }
            if ($dWrite -ne '') { $a.SumWrite += [double]$dWrite }

            # 新连接实时提示
            $noticeKey = "$($c.Pid)|$key"
            if (-not $seenKeys.ContainsKey($noticeKey)) {
                $seenKeys[$noticeKey] = $true
                $tag = '  新连接'
                $col = 'DarkGray'
                if ($known -eq 'NO') { $tag = '  ⚠ 可疑新连接'; $col = 'Yellow' }
                $desc = if ($hostName) { "$key  ($hostName)" } else { "$key  (域名未知)" }
                Write-Line ("{0}  PID {1,-6} -> {2}" -f $tag, $c.Pid, $desc) $col
            }
        }

        if ($csvRows.Count -gt 0) {
            [System.IO.File]::AppendAllLines($csvPath, [string[]]$csvRows, $utf8NoBom)
        }

        $prevIo = $ioSnapshot

        # 每 1 分钟打一次心跳
        if ($sampleIndex % $refreshEvery -eq 0) {
            $connCount = $csvRows.Count
            $ioNow = 0.0
            foreach ($p in $procList) {
                if ($ioSnapshot.ContainsKey($p.Id)) { $ioNow += $ioSnapshot[$p.Id].Other }
            }
            Write-Line ("[{0}] 采样 {1} 次 | 本次记录 {2} 条 | 进程 IO 累计 {3:N1} MB | 目标进程可见: {4}" -f
                $now.ToString('HH:mm:ss'), $sampleIndex, $connCount, ($ioNow / 1MB), $processSeen) 'DarkGray'
        }

        # 可中断的等待（单次采样模式不等待）
        if (-not $OneShot) {
            $waited = 0
            while ($waited -lt $IntervalSeconds -and -not $script:stopFlag) {
                Start-Sleep -Milliseconds 500
                $waited += 0.5
            }
        }
    }
} finally {
    try { [Console]::remove_CancelKeyPress($cancelHandler) } catch { }
}

# ---------------------------------------------------------------- 汇总

$endTime  = Get-Date
$elapsed  = $endTime - $startTime
$lines    = New-Object System.Collections.ArrayList

function Add-Sum {
    param([string]$Text = '')
    [void]$lines.Add($Text)
}

Add-Sum '===== WorkBuddy 联网蹲守 · 汇总 ====='
Add-Sum ("目标进程   : {0}" -f $ProcessName)
if ($InstallDir) { Add-Sum ("限定目录   : {0}" -f $InstallDir) }
Add-Sum ("开始时间   : {0}" -f $startTime.ToString('yyyy-MM-dd HH:mm:ss'))
Add-Sum ("结束时间   : {0}" -f $endTime.ToString('yyyy-MM-dd HH:mm:ss'))
Add-Sum ("持续时长   : {0}" -f (Format-Duration $elapsed))
Add-Sum ("采样次数   : {0}（间隔 {1} 秒）" -f $sampleIndex, $IntervalSeconds)
Add-Sum ("进程识别   : {0}" -f $(if ($processSeen) { '运行中，PID 已识别' } else { '全程未发现（可能没启动，或名字不符）' }))
if ($dnsFallbackHits -gt 0) {
    Add-Sum ("DNS 兜底   : 命中 {0} 次（靠域名反推认出连接，未拿到 PID）" -f $dnsFallbackHits)
}
Add-Sum ''

if ($agg.Count -eq 0) {
    Add-Sum '期间没有任何外连记录。'
    if (-not $processSeen) {
        Add-Sum ''
        Add-Sum '提示：没认出进程，也没匹配到连接。确认 WorkBuddy 正在运行、且名字确实是 WorkBuddy，'
        Add-Sum '      或试 -ProcessName 换个名字（例如 "WorkBuddy.exe" 去掉 .exe 后的名字）。'
    }
} else {
    Add-Sum ('{0,-22} {1,-8} {2,-6} {3,-8} {4,-45} {5,7} {6,9}' -f '远端地址', '首见', '持续', '类型', 'IP反查域名', '命中', 'IO(≈网)MB')
    Add-Sum ('-' * 118)
    foreach ($a in ($agg.Values | Sort-Object First)) {
        $dur = Format-Duration ($a.Last - $a.First)
        $hostText = if ($a.Host) { $a.Host } else { '(未解析)' }
        if ($hostText.Length -gt 43) { $hostText = $hostText.Substring(0, 40) + '...' }
        $kindText = switch ($a.Known) {
            'yes' { '已知' }
            'NO'  { '⚠未知' }
            default { '?' }
        }
        Add-Sum ('{0,-22} {1,-8} {2,-6} {3,-8} {4,-45} {5,7} {6,9:N1}' -f
            $a.Remote, $a.First.ToString('HH:mm:ss'), $dur, $kindText, $hostText, $a.Hits, $a.SumOther)
    }

    $unknown = @($agg.Values | Where-Object { $_.Known -eq 'NO' })
    $noHost  = @($agg.Values | Where-Object { -not $_.Host })
    $totalIo = ($agg.Values | Measure-Object -Property SumOther -Sum).Sum
    Add-Sum ''
    Add-Sum ("合计传输（进程级，已按并发连接均摊）: {0:N1} MB" -f $totalIo)
    Add-Sum ''
    if ($unknown.Count -gt 0) {
        Add-Sum '⚠ 以下目标不属于已知的 WorkBuddy/腾讯白名单，值得单独确认：'
        foreach ($u in $unknown) {
            Add-Sum ("   {0}   持续 {1}   IO≈{2:N1} MB   域名={3}" -f $u.Remote, (Format-Duration ($u.Last - $u.First)), $u.SumOther,
                $(if ($u.Host) { $u.Host } else { '未知' }))
        }
        Add-Sum '   （域名未知通常是对方没配反向解析，不代表一定有问题；但若持续大量传输，建议查一下。）'
    } else {
        Add-Sum '✓ 所有外连目标的域名都落在已知白名单内。'
    }

    if ($noHost.Count -gt 0) {
        Add-Sum ''
        Add-Sum '· 以下目标没能在本地 DNS 缓存里解析出域名（缓存过期或连接早于记录开始），需另行确认：'
        foreach ($n in $noHost) {
            Add-Sum ("   {0}   持续 {1}   IO≈{2:N1} MB" -f $n.Remote, (Format-Duration ($n.Last - $n.First)), $n.SumOther)
        }
    }
}

Add-Sum ''
Add-Sum '说明：'
Add-Sum '  · 「IP反查域名」是把远端 IP 拿去比对本地 DNS 缓存得到的，不是 TLS SNI。'
Add-Sum '    同一个 CDN IP 通常承载多个域名，这一列只能当线索，不能当作"它在访问谁"的铁证。'
Add-Sum '  · IO(≈网)MB 取自 Win32_Process 的 OtherTransferCount 增量（含网络和设备 IO），'
Add-Sum '    并按该进程当轮连接数均摊后写入，所以各行相加大致等于进程真实总量，不是重复计数。'
Add-Sum '    要每连接的精确收发字节，需要管理员权限做 ETW 抓包（资源监视器里也能直接看到）。'
Add-Sum '  · 只有 ESTABLISHED / SYN_SENT 状态、且非回环地址的连接会被记录。'
Add-Sum ("  · 明细数据：{0}" -f $csvPath)

[System.IO.File]::WriteAllLines($sumPath, [string[]]$lines.ToArray(), (New-Object System.Text.UTF8Encoding $true))

Write-Line ""
Write-Line '===== 汇总 =====' 'Cyan'
foreach ($l in $lines) { Write-Line $l }
Write-Line ""
Write-Line ("汇总已保存: {0}" -f $sumPath) 'Green'
Write-Line ("明细已保存: {0}" -f $csvPath) 'Green'
