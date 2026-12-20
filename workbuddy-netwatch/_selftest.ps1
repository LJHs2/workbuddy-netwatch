# 自测脚本：本进程先挂一条真实外部连接，再调用蹲守脚本观察自己。
# 用途：在受限环境里验证「PID -> 连接 -> 域名 -> 汇总」整条链路是否正常。
param(
    [string]$TargetHost = 'www.workbuddy.cn',
    [int]$Port = 443,
    [int]$Samples = 3
)
$ErrorActionPreference = 'Continue'

$client = $null
try {
    $c = New-Object System.Net.Sockets.TcpClient
    $c.Connect($TargetHost, $Port)
    $client = $c
    Write-Host "[selftest] connected to ${TargetHost}:${Port}"
} catch {
    Write-Host "[selftest] connect failed: $($_.Exception.Message)"
}

$watch = Join-Path $PSScriptRoot 'Watch-WorkBuddyNet.ps1'
& $watch -ProcessName 'powershell' -IntervalSeconds 2 -MaxSamples $Samples

if ($client) { try { $client.Close() } catch { } }
Write-Host '[selftest] done'
