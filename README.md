# WorkBuddy NetWatch

> 在 Windows 上持续记录 WorkBuddy 后台的 TCP 外连：连了谁、连了多久、是否命中已知域名，最后给出一份看得懂的中文报告。

[![License: AGPL-3.0-only](https://img.shields.io/badge/License-AGPL--3.0--only-blue.svg)](#许可证)
![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)
![Platform: Windows](https://img.shields.io/badge/Platform-Windows-0078D6?logo=windows&logoColor=white)

**WorkBuddy NetWatch** 是一个运行在 Windows 上的 PowerShell 网络观测工具。它定时读取本机 TCP 连接表、目标进程信息和 DNS 缓存，长期记录 WorkBuddy（或任意指定进程）的外部连接，并在结束时生成 CSV 明细和 TXT 汇总。

工具只在本机做**被动采样**：不注入目标进程、不修改 WorkBuddy、不代理流量，也不解析 TLS 载荷。

## 特性

- **按进程归属识别连接**：默认监控 `WorkBuddy`，也支持多个进程名、通配符和安装目录过滤。
- **长时间连续观察**：可运行一整晚，也可随时 `Ctrl+C` 提前结束并立即生成报告。
- **域名辅助判断**：将远端 IP 与本机 DNS 缓存比对，并按可配置的白名单标记 `已知` / `⚠未知`。
- **CSV + 中文汇总**：明细方便筛选和二次分析，汇总直接回答“有没有连到不在预期内的目标”。
- **进程级流量估算**：记录进程 IO 增量，并按并发连接数均摊，避免汇总时重复计算。
- **DNS 兜底模式**：完全识别不到进程时，可用 `-UseDnsMatching` 退化为按 WorkBuddy 域名反推连接。
- **自带自测脚本**：通过一条真实外连快速验证“进程 → 连接 → 域名 → 汇总”整条链路。

## 环境要求

- Windows 10 / 11（或带 DNS Client 组件的 Windows Server）
- Windows PowerShell 5.1 或更高版本
- 无需安装额外模块。脚本依赖系统自带的 `netstat.exe`、CIM/WMI 和 DNS 客户端组件
- 通常不需要管理员权限；如果进程信息或 IO 计数器读取受限，可改用管理员 PowerShell 重试

## 快速开始

1. 确认 WorkBuddy 正在运行。
2. 将仓库克隆或下载到本地。
3. 双击 `启动蹲守.cmd`，或在仓库根目录打开 **Windows PowerShell** 后执行：

   ```powershell
   .\启动蹲守.cmd
   ```

   启动器默认运行 **480 分钟（8 小时）**，并同时观察 `WorkBuddy,workbuddy-*,qm-helper`。

也可以直接运行主脚本，只监控默认进程名 `WorkBuddy`，一直运行到按 `Ctrl+C`：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1
```

运行期间可以正常使用电脑。按下 `Ctrl+C` 后脚本会跳出循环、打印汇总，并把报告保存到 `logs\`。`-ExecutionPolicy Bypass` 只作用于本次 PowerShell 进程，不会修改系统执行策略。

## 常见用法

```powershell
# 单次快照：只看当前有哪些外连
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 -OneShot

# 连续观察 8 小时，并把辅助进程一起纳入
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 `
  -DurationMinutes 480 -ProcessName "WorkBuddy,workbuddy-*,qm-helper"

# 每 2 秒采样一次，降低漏掉短连接的概率
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 `
  -IntervalSeconds 2 -DurationMinutes 480

# 只关注安装目录下的进程，避免同名程序干扰
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 `
  -InstallDir "C:\Program Files\WorkBuddy"

# 完全识别不到目标进程时，改用 DNS 缓存兜底
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 -UseDnsMatching

# 把报告写到自定义目录
powershell -NoProfile -ExecutionPolicy Bypass -File .\Watch-WorkBuddyNet.ps1 -OutDir "D:\netwatch-logs"

# 让启动器只跑 60 分钟
.\启动蹲守.cmd 60
```

> `-InstallDir` 请替换成实际安装目录。示例中的路径仅用于演示。

## 参数

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-ProcessName` | `WorkBuddy` | 目标进程名（不含 `.exe`）。支持逗号分隔多个名字，例如 `"WorkBuddy,workbuddy-*,qm-helper"`；脚本会自动在名字后追加 `*` 做通配匹配 |
| `-InstallDir` | 空 | 只保留从该目录启动的进程，避免同名程序混入 |
| `-IntervalSeconds` | `5` | 采样间隔（秒），最小为 1。间隔越短越不容易漏掉短连接，但日志也会更大 |
| `-DurationMinutes` | `0` | 运行多少分钟后自动结束；`0` 表示一直运行到 `Ctrl+C` |
| `-MaxSamples` | `0` | 最多采样多少次；`0` 表示不限制，主要用于调试 |
| `-OutDir` | 脚本所在目录下的 `logs` | 输出目录，不存在时自动创建 |
| `-UseDnsMatching` | 关闭 | 兜底开关。仅在完全发现不了目标进程时，用本机 DNS 缓存中名称含 `workbuddy` 的 IP 反推连接；精度低于按 PID 匹配 |
| `-OneShot` | 关闭 | 只采样一次，立即生成报告并退出 |

> `启动蹲守.cmd` 默认使用 `-DurationMinutes 480` 和预设进程名列表；需要精细控制时请直接调用 PowerShell 脚本。

## 工作原理

1. 通过 `Get-Process`（失败时回退到 CIM/WMI）找到目标进程，并按 `-InstallDir` 过滤。
2. 用 `netstat -ano` 读取系统 TCP 连接表，只保留 `ESTABLISHED` / `SYN_SENT` 且非回环地址的连接。
3. 将连接所属 PID 映射到目标进程；如果启用了 `-UseDnsMatching` 且进程不可见，则用 DNS 缓存兜底。
4. 从本机 DNS 缓存中查找远端 IP 对应的域名，再与内置白名单正则比对。
5. 读取进程的累计 IO 计数器，计算相邻采样间的增量，记录明细并聚合汇总。

## 输出文件

每次运行会在 `-OutDir` 下创建一组新的时间戳文件，不会覆盖上一次的报告：

```text
logs/
├── connections-<yyyyMMdd-HHmmss>.csv   # 明细：每次采样、每条连接一行
└── summary-<yyyyMMdd-HHmmss>.txt       # 汇总：按远端地址聚合的中文报告
```

### `connections-*.csv`

| 列 | 含义 |
|---|---|
| `Time` | 采样时间（`yyyy-MM-dd HH:mm:ss`） |
| `PID` / `Process` | 归属进程的 PID 和名称；`DnsMatch` 模式下进程名可能为空 |
| `RemoteIP` / `RemotePort` | 对端地址和端口 |
| `State` | `ESTABLISHED` 或 `SYN_SENT` |
| `Scope` | `public`（公网）或 `private`（局域网） |
| `Hostname` | 从本机 DNS 缓存反查到的域名，多个域名用 `; ` 分隔；查不到时为空 |
| `Known` | `yes`（命中白名单）、`NO`（有域名但不在白名单）、`?`（没查到域名） |
| `IO_Other_MB` | 该进程本采样周期的网络/设备 IO 增量（MB），已按并发连接数均摊 |
| `IO_Read_MB` / `IO_Write_MB` | 进程磁盘读写 IO 增量（MB），不是网络收发字节 |
| `Source` | `Process`（按 PID 识别）或 `DnsMatch`（DNS 兜底识别） |

### `summary-*.txt`

汇总包含：

- 目标进程、运行起止时间、持续时长、采样次数；
- 按远端地址聚合的目标表：首次出现、持续时间、类型、反查域名、命中次数、IO 估算；
- 单独列出的 `⚠未知` 目标和未能解析域名的目标；
- 判定方式和数据局限说明。

**怎么看结果：**

- `Known = yes`：域名命中了白名单。
- `Known = NO`：解析到了域名，但不在白名单内。若持续出现并有明显流量，值得进一步确认。
- `Known = ?`：本地 DNS 缓存没有对应记录，不能据此判断安全或不安全。
- 白名单判断只基于域名文本；CDN 共享 IP、缓存过期、域名变更都可能造成误判或漏判。

## 已知白名单

白名单保存在 `Watch-WorkBuddyNet.ps1` 顶部的 `$script:KnownPatterns` 中，使用不区分大小写的正则表达式匹配域名：

```text
workbuddy\.cn$
workbuddy\.ai$
workbuddy\.com$
\.tencent-cloud\.net$
\.tencentcloudapi\.com$
\.qcloud\.com$
\.myqcloud\.com$
\.tencent\.com$
\.qq\.com$
\.gtimg\.com$
\.gtimg\.cn$
\.qpic\.cn$
\.dnse\d\.com$
\.dnspod\.cn$
\.weixin\.qq\.com$
\.eodeliver\.com$
\.txdl\d*\.com$
\.qeodns\.com$
```

要增删条目，编辑脚本顶部的 `$script:KnownPatterns` 即可。修改脚本时请保持 **UTF-8 with BOM** 编码，否则 Windows PowerShell 5.1 可能按 GBK 解码中文并报语法错误。

## 自测

仓库自带 `_selftest.ps1`。它会先由当前进程建立一条真实 TCP 外连，再调用主脚本观察这个 PowerShell 进程，用来验证完整链路：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\_selftest.ps1

# 换成未在白名单里的目标，验证“未知目标告警”分支
powershell -NoProfile -ExecutionPolicy Bypass -File .\_selftest.ps1 -TargetHost www.baidu.com
```

自测需要本机能够访问目标主机的 443 端口，并会像正常使用一样在 `logs\` 下生成报告文件。

## 局限与隐私

### 观测范围

- 只观察 **TCP** 连接（`ESTABLISHED` / `SYN_SENT`），不包含 UDP / QUIC。
- 采用定时快照，不抓包；生命周期完全落在两次采样之间的短连接可能漏记。需要时请减小 `-IntervalSeconds`。
- `Hostname` 来自本机 DNS 缓存，不是 PTR 反向解析，也不是 TLS SNI。同一 CDN IP 可能承载多个域名，域名只能作为线索。
- IPv6 连接一般会被记录，但脚本的 DNS 缓存映射主要面向 IPv4，因此 `Hostname` 往往为空。
- `IO_*_MB` 是进程级近似值，不是每条连接的真实收发字节；它包含网络/设备 IO，并与磁盘读写分开统计。
- 普通用户权限可能看不到全部进程或 IO 计数器；管理员权限通常更完整，但仍受系统策略影响。

### 日志隐私

`logs\` 中会包含本机进程名、PID、远端 IP、端口和域名等环境信息。**不要把实际运行日志上传到 GitHub，也不要把未脱敏日志直接贴到 Issue 中。** 建议在仓库根目录添加 `.gitignore`：

```gitignore
logs/
```

如果日志曾被误提交，请从 Git 历史中彻底清理后再公开仓库。

## 常见问题

**一条记录都没有？**

1. 确认 WorkBuddy 正在运行，并核对真实进程名：

   ```powershell
   Get-Process | Where-Object { $_.ProcessName -like '*work*' }
   ```

2. 用 `-ProcessName` 指定正确的进程名，或加 `-UseDnsMatching` 做兜底。
3. 确认目标确实建立了非回环的 TCP 连接。
4. 尝试用管理员 PowerShell 运行，排除进程/连接信息读取权限不足的情况。

**IO 列全是 0 或空？**

读取进程 IO 计数器依赖权限和系统策略。管理员身份运行通常更完整；即使 IO 读不到，连接清单本身仍可能正常。不同 Windows 版本上备用计数器的可用性也可能不同。

**能拿到每条连接的精确上传/下载字节吗？**

不能。Windows 没有向普通进程提供逐连接的字节计数；要精确到连接级别，需要使用 ETW 或抓包工具。本项目的 `IO_Other_MB` 是进程级近似值，汇总时已按并发连接数均摊。

**为什么域名是空的，`Known` 是 `?`？**

域名来自本机 DNS 缓存。缓存过期、连接早于监控开始、目标使用 IPv6，或者域名通过其他解析路径获得，都可能让该列为空。这不是“连接异常”的证据，但值得结合目标和流量判断。

**脚本能跨平台运行吗？**

不能。它依赖 Windows 的 `netstat.exe`、PowerShell 进程/CIM 接口和 DNS Client 模块。

**执行策略提示脚本被禁止运行？**

使用示例中的 `-ExecutionPolicy Bypass`，它只对当前 PowerShell 进程生效。如果机器受组策略限制，可能需要管理员或修改受控配置。

## 参与贡献

欢迎提交 Issue 和 Pull Request。提交前请注意：

- 不要附带真实运行日志、机器名或包含个人环境信息的截图；
- 保持对 Windows PowerShell 5.1 的兼容；
- 修改 `.ps1` 文件后确认编码仍为 **UTF-8 with BOM**；
- 改动行为时同步更新 README。

## 许可证

Copyright (C) 2026 WorkBuddy NetWatch contributors

本项目采用 **GNU Affero General Public License v3.0 only**（GNU AGPL v3.0，SPDX：`AGPL-3.0-only`）授权。完整许可条款见 [LICENSE](LICENSE)，也可以从 <https://www.gnu.org/licenses/agpl-3.0.html> 获取。

```text
This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, version 3 of the License.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public License
along with this program.  If not, see <https://www.gnu.org/licenses/>.
```

AGPL 是强著佐权许可证：分发本程序或其修改版本时，需要保留版权与许可声明、以同一许可证提供对应源代码；如果修改后的版本通过网络向用户提供服务，也需要按第 13 条向这些用户提供对应源代码。

## 商标与免责声明

WorkBuddy、Tencent、腾讯云等名称和标识归各自权利人所有。本项目是独立的第三方工具，与 WorkBuddy 官方无关，也未获得其认可或支持。

请仅监控你拥有或获授权管理的设备和进程。工具输出依赖操作系统采样与本地 DNS 缓存，可能存在漏记、误报或判断偏差，不应作为安全结论的唯一依据。
