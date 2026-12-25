<#
.SYNOPSIS
    校园网自动登录脚本（中国药科大学 Dr.COM ePortal / p.cpu.edu.cn）

.DESCRIPTION
    定期检测校园网在线状态，仅在掉线时自动登录，避免把其他终端踢下线。
    每次检测到已在线、或登录成功后，都会 ping bilibili 实测外网连通性
    （校园网禁 ICMP 时自动降级为 TCP 443 探测）；
    若延迟过大或无法连通，则注销并重新登录，最多重登 2 次，
    仍不通则判定为网络服务器出现故障（退出码 4）。

    注销重登使用「浏览器自动化」：调用本机 Edge/Chrome 打开 p.cpu.edu.cn，
    按拟人鼠标轨迹点击页面上的「注销」，等登录表单出现后逐字输入账号密码，
    再点击「登录」，最后仍由 chkstatus + 外网探测复核结果。
    依赖 Node.js 与 playwright-core（已装在 node 工作区的 node_modules 中）；
    若环境缺失，自动降级为原来的 HTTP 表单方式，功能不中断。

    首次使用：
        powershell -ExecutionPolicy Bypass -File campus_login.ps1 -Action setup

    日常用法：
        campus_login.ps1 -Action status    # 查看当前在线状态
        campus_login.ps1 -Action auto      # 自动模式：在线则检测连通性，掉线则登录（默认）
        campus_login.ps1 -Action login     # 强制登录
        campus_login.ps1 -Action logout    # 注销当前账号（浏览器点击注销）
        campus_login.ps1 -Action relogin   # 立刻做一次「点注销 → 点登录」验证（手动测试用）
        campus_login.ps1 -Action boot      # 开机模式（由独立的开机任务调用）：先等网络就绪，再检查/登录

.NOTES
    密码经 Windows DPAPI 加密后保存在 campus_login_config.xml 中，
    仅当前 Windows 用户账户可解密。请勿把该文件拷贝到其他电脑使用。
    退出码：0=成功/在线且网络正常  1=登录失败  2=配置缺失
             3=认证服务器不可达  4=重登 2 次后仍无法连通（疑似网络服务器故障）

    可调参数（任务计划程序使用默认值，无需传递）：
        -PingTarget    连通性检测目标，默认 www.bilibili.com
        -MaxLatencyMs  可接受的最大延迟（毫秒），默认 1000
        -MaxRetries    连通性异常时的注销重登次数上限，默认 2
        -ReloginMode   注销重登方式：browser（浏览器点击，默认）/ http（表单接口）
        -BrowserDebug  保留浏览器截图与页面快照到 browser_debug\ 目录（排错用）
        -WaitForNetworkSec  开机模式等待网络就绪的最长秒数，默认 0（不等）；开机任务建议 240

    开机模式（-Action boot）与定时模式（-Action auto）的区别：
        · 先轮询等待 DNS/门户可达，避免开机瞬间网络未就绪导致空跑；
        · 注销重登强制走 HTTP（任务可能在 session 0 运行，那里不适合启动浏览器）；
        · 两个任务通过 campus_login.lock 互斥，不会同时登录把彼此踢下线；
        · 检查完成即退出，任务本身保持"就绪"，下次开机会照常执行。
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("auto", "login", "logout", "relogin", "boot", "probe", "status", "setup")]
    [string]$Action = "auto",

    [string]$ConfigPath = "",

    <# 外网连通性检测：ping 目标与延迟阈值（毫秒），默认 ping bilibili #>
    [string]$PingTarget = "www.bilibili.com",
    [int]$MaxLatencyMs = 1000,

    <# 连通性异常时，注销并重新登录的次数上限 #>
    [int]$MaxRetries = 2,

    <# 注销重登方式：browser = 浏览器模拟鼠标点击（默认）；http = 旧的表单接口方式 #>
    [ValidateSet("browser", "http")]
    [string]$ReloginMode = "browser",

    <# 排错用：把浏览器截图 / 页面 HTML 保存到 browser_debug 目录 #>
    [switch]$BrowserDebug,

    <#
        开机模式下等待网络就绪的最长秒数（0 = 不等待）。
        开机时 DNS/DHCP 往往要几秒到几十秒才可用，先等再查，避免空跑。
    #>
    [int]$WaitForNetworkSec = 0
)

# 兼容 $PSScriptRoot 为空的调用方式（如 powershell -Command 启动）
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ScriptDir)) {
    try { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path } catch { }
}
if ([string]::IsNullOrWhiteSpace($ScriptDir)) { $ScriptDir = (Get-Location).Path }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptDir "campus_login_config.xml"
}

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"   # 隐藏 Invoke-WebRequest 的进度输出

#====================== 基本配置（一般无需修改） ======================
$PortalBase   = "https://p.cpu.edu.cn"
$ChkStatusUrl = "$PortalBase/drcom/chkstatus"
$LoginUrl     = "$PortalBase/drcom/login"
$LogoutUrl    = "https://p.cpu.edu.cn:802/eportal/?c=ACSetting&a=Logout&ver=1.0"
$LogFile      = Join-Path $ScriptDir "campus_login.log"
$UserAgent    = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
$HttpTimeout  = 15

# 浏览器自动化（注销重登）相关
$PortalUrl        = "$PortalBase/"
$BrowserScript    = Join-Path $ScriptDir "portal_browser.js"
$BrowserDebugDir  = Join-Path $ScriptDir "browser_debug"
$BrowserTimeoutSec = 90
#=====================================================================

# 兼容旧系统默认 TLS 1.0 导致 HTTPS 失败的问题
try {
    if ([Net.ServicePointManager]::SecurityProtocol -notmatch 'Tls12') {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
} catch { }

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}

# ---------- 账号配置 ----------
function Read-Config {
    if (-not (Test-Path $ConfigPath)) {
        Write-Log "配置文件不存在：$ConfigPath ，请先执行： campus_login.ps1 -Action setup" "ERROR"
        exit 2
    }
    $cfg = Import-Clixml -Path $ConfigPath
    $secure = $cfg.Password | ConvertTo-SecureString   # DPAPI 解密（仅当前用户）
    $plain  = (New-Object System.Management.Automation.PSCredential($cfg.Username, $secure)).GetNetworkCredential().Password
    [pscustomobject]@{
        Username = $cfg.Username
        Suffix   = $cfg.Suffix
        Password = $plain
    }
}

function Invoke-Setup {
    Write-Host "=== 校园网自动登录 账号配置 ===" -ForegroundColor Cyan
    $username = Read-Host "请输入校园网账号（学号/工号）"
    if ([string]::IsNullOrWhiteSpace($username)) { Write-Host "账号不能为空" -ForegroundColor Red; exit 2 }

    Write-Host "请选择账号类型："
    Write-Host "  1) 校园用户（无后缀，默认）"
    Write-Host "  2) 校园电信（后缀 @dx）"
    Write-Host "  3) 校园联通（后缀 @lt）"
    $choice = (Read-Host "请输入序号 [1]").Trim()
    $suffix = switch ($choice) {
        "2" { "@dx" }
        "3" { "@lt" }
        default { "" }
    }

    $secure = Read-Host "请输入校园网密码" -AsSecureString
    if ($secure.Length -eq 0) { Write-Host "密码不能为空" -ForegroundColor Red; exit 2 }

    [pscustomobject]@{
        Username = $username
        Suffix   = $suffix
        Password = $secure | ConvertFrom-SecureString   # DPAPI 加密，仅当前用户可解密
    } | Export-Clixml -Path $ConfigPath

    Write-Host ""
    Write-Host "配置已保存：$ConfigPath" -ForegroundColor Green
    Write-Host "密码已用 Windows DPAPI 加密，仅当前账户可解密。" -ForegroundColor Green
    Write-Host "现在可以执行  campus_login.ps1 -Action status  测试连通性。"
}

# ---------- 网络工具 ----------
function Get-LocalIPv4 {
    # 取默认路由网卡的 IPv4 地址，作为登录参数 v4ip（服务器也可自行识别来源 IP，此参数仅作补充）
    try {
        $ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object {
            $_.IPAddress -ne '127.0.0.1' -and
            $_.IPAddress -notlike '169.254.*' -and
            $_.InterfaceAlias -notlike '*Loopback*'
        } | Sort-Object InterfaceMetric, SkipAsSource | Select-Object -First 1 -ExpandProperty IPAddress
        if ($ip) { return $ip }
    } catch { }
    try {
        $ip = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
              Where-Object { $_.AddressFamily -eq 'InterNetwork' -and $_.IPAddressToString -ne '127.0.0.1' } |
              Select-Object -First 1 -ExpandProperty IPAddressToString
        if ($ip) { return $ip }
    } catch { }
    return $null
}

# ---------- 在线状态查询 ----------
function Get-OnlineStatus {
    <#
        返回 @{ Online=[bool]; Uid=账号; Error=错误信息 }
        注意：chkstatus 是 JSONP 接口，必须带 callback 参数，否则返回 HTTP 400
        在线: {"result":1,...}  离线: {"result":0,...}
    #>
    try {
        $rand = Get-Random -Minimum 1000 -Maximum 9999
        $url = "{0}?callback=dr1000&v={1}&lang=zh" -f $ChkStatusUrl, $rand
        $resp = Invoke-WebRequest -Uri $url -UserAgent $UserAgent -TimeoutSec $HttpTimeout -UseBasicParsing
        $content = [string]$resp.Content
        $online = $content -match '"result"\s*:\s*"?1\b'
        $uid = ""
        if ($content -match '"uid"\s*:\s*"([^"]*)"') { $uid = $matches[1] }
        return @{ Online = [bool]$online; Uid = $uid; Error = $null }
    } catch {
        return @{ Online = $false; Uid = ""; Error = $_.Exception.Message }
    }
}

# ---------- 登录 ----------
function Invoke-CampusLogin {
    param($Account, $Password)

    $body = @{
        DDDDD         = $Account
        upass         = $Password
        '0MKKey'      = '123456'
        R6            = '0'
        terminal_type = '1'
        lang          = 'zh'
    }
    $ip = Get-LocalIPv4
    if ($ip) { $body['v4ip'] = $ip }

    return Invoke-WebRequest -Uri $LoginUrl -Method POST -Body $body `
        -UserAgent $UserAgent -TimeoutSec 30 -UseBasicParsing
}

function Parse-LoginResult {
    <#
        登录响应分两类页面：
          成功页  Dr.COMWebLoginID_3.htm
          失败页  Dr.COMWebLoginID_2.htm（含 Msg=xx 与 msga='错误描述'）
    #>
    param($Content)
    $content = [string]$Content
    if ($content -match 'WebLoginID_3\.htm') {
        return @{ Success = $true; Msg = "" }
    }
    $msg = ""
    if ($content -match "msga\s*=\s*'([^']*)'") { $msg = $matches[1] }
    elseif ($content -match 'Msg\s*=\s*(\d+)') { $msg = "Msg=$($matches[1])" }
    if ([string]::IsNullOrWhiteSpace($msg)) { $msg = "未识别的响应（页面结构可能已改版）" }
    return @{ Success = $false; Msg = $msg }
}

# ---------- 注销 ----------
function Invoke-CampusLogout {
    return Invoke-WebRequest -Uri $LogoutUrl -UserAgent $UserAgent -TimeoutSec $HttpTimeout -UseBasicParsing
}

# ---------- 外网连通性检测 ----------
function Test-InternetConnectivity {
    <#
        实测外网连通性：ping 目标网站，延迟超过阈值视为不通。
        注意：不少校园网禁用 ICMP（能上网但 ping 不通），
        因此 ping 失败时降级用 TCP 443 连接判定，避免误判。

        返回 @{ Ok=[bool]; LatencyMs=[int]（-1 表示完全不通）; Detail=说明 }
    #>
    param(
        [string]$Target = $PingTarget,
        [int]$MaxLatencyMs = 1000
    )

    # 1) Ping：发 2 个包，取成功包的平均延迟
    try {
        $replies = Test-Connection -ComputerName $Target -Count 2 -ErrorAction Stop
        $okReplies = @($replies | Where-Object { $_.StatusCode -eq 0 })
        if ($okReplies.Count -gt 0) {
            $avg = ($okReplies | Measure-Object -Property ResponseTime -Average).Average
            $lat = [int][math]::Round($avg)
            if ($lat -le $MaxLatencyMs) {
                return @{ Ok = $true; LatencyMs = $lat; Detail = "ping $Target 延迟 ${lat}ms" }
            }
            return @{ Ok = $false; LatencyMs = $lat; Detail = "ping $Target 延迟 ${lat}ms，超过阈值 ${MaxLatencyMs}ms" }
        }
    } catch { }

    # 2) Ping 不通：TCP 443 兜底（禁 ICMP 的网络里网页通常仍可用）
    #    用 BeginConnect + 3 秒超时，避免目标不可达时干等系统默认的 ~21 秒
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect($Target, 443, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(3000)) {
            $client.Close()
            throw "TCP 连接超时（3 秒）"
        }
        $client.EndConnect($ar)
        $sw.Stop()
        $client.Close()
        $lat = [int]$sw.ElapsedMilliseconds
        if ($lat -le $MaxLatencyMs) {
            return @{ Ok = $true; LatencyMs = $lat; Detail = "ICMP 不通但 TCP 443 可连（延迟 ${lat}ms，网络可能禁 ping）" }
        }
        return @{ Ok = $false; LatencyMs = $lat; Detail = "TCP 443 连接延迟 ${lat}ms，超过阈值 ${MaxLatencyMs}ms" }
    } catch {
        return @{ Ok = $false; LatencyMs = -1; Detail = "ping 与 TCP 443 均无法访问 $Target" }
    }
}

# ---------- 连通性异常处理：注销并重登 ----------
function Wait-SessionTornDown {
    <#
        注销后轮询 chkstatus，确认会话真正失效（或超时）。
        返回 $true = 已确认离线；$false = 超时或认证服务器不可达。
        为什么需要它：Dr.COM 的注销是服务器端异步生效的，实测耗时 5~30 秒不等，
        生效窗口内登录会被拒绝（error5 waitsec <3）。固定 sleep 是在猜，
        轮询状态才是确定性的。
    #>
    param([int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $st = Get-OnlineStatus
        if ($st.Error) { return $false }
        if (-not $st.Online) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Get-BrowserRuntime {
    <#
        定位 node.exe 与 playwright-core 模块目录。
        返回 $null 表示浏览器自动化不可用（调用方自动降级为 HTTP 方式）。
    #>
    $node = $null
    # 1) 随包携带的运行时优先（发布版目录 runtime\node.exe），换电脑也能直接跑
    $bundledNode = Join-Path $ScriptDir "runtime\node.exe"
    if (Test-Path $bundledNode) { $node = $bundledNode }
    # 2) PATH 里的 node
    if (-not $node) {
        $cmd = Get-Command node.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $node = $cmd.Source }
    }
    # 3) 本机 WorkBuddy 自带的 node
    if (-not $node) {
        $pick = Get-ChildItem -Path (Join-Path $env:USERPROFILE ".workbuddy\binaries\node\versions\*\node.exe") -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | Select-Object -First 1
        if ($pick) { $node = $pick.FullName }
    }
    # 4) 系统安装的 Node.js
    if (-not $node) {
        $pick = Get-ChildItem -Path (Join-Path $env:ProgramFiles "nodejs\node.exe") -ErrorAction SilentlyContinue |
                Select-Object -First 1
        if ($pick) { $node = $pick.FullName }
    }
    if (-not $node) { return $null }

    $dirs = @()
    $dirs += (Join-Path $ScriptDir "runtime\node_modules")
    if ($env:NODE_PATH) { $dirs += ($env:NODE_PATH -split ';') }
    $dirs += (Join-Path $ScriptDir "node_modules")
    $dirs += (Join-Path $env:USERPROFILE ".workbuddy\binaries\node\workspace\node_modules")

    foreach ($d in $dirs) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        if (Test-Path (Join-Path $d "playwright-core\package.json")) {
            return [pscustomobject]@{ Node = $node; ModuleDir = $d }
        }
    }
    return $null
}

function Invoke-PortalBrowser {
    <#
        调用 portal_browser.js：真实浏览器打开门户，拟人点击「注销」，再填表点击「登录」。
        返回 @{ Ok; Stage; Detail; LoggedOut; LoggedIn }
        Stage = no-runtime 表示浏览器环境缺失，调用方应降级为 HTTP 方式。
    #>
    param(
        [ValidateSet("relogin", "logout", "login", "probe")]
        [string]$Mode,
        [string]$Username,
        [string]$Password,
        [string]$Suffix = ""
    )

    $fail = @{ Ok = $false; Stage = "error"; Detail = ""; LoggedOut = $false; LoggedIn = $false }

    if (-not (Test-Path $BrowserScript)) {
        $fail.Stage = "no-runtime"
        $fail.Detail = "找不到 portal_browser.js"
        return [pscustomobject]$fail
    }
    $rt = Get-BrowserRuntime
    if (-not $rt) {
        $fail.Stage = "no-runtime"
        $fail.Detail = "未找到 node.exe 或 playwright-core 模块"
        return [pscustomobject]$fail
    }

    $nodeArgs = @($BrowserScript, "--mode", $Mode, "--timeout", "45000", "--debug-dir", $BrowserDebugDir)
    if ($BrowserDebug) { $nodeArgs += "--debug" }

    # 凭据走环境变量传递，避免明文出现在命令行参数 / 进程列表里
    $env:PORTAL_USER = $Username
    $env:PORTAL_PASS = $Password
    $env:PORTAL_SUFFIX = $Suffix

    $prevNodePath = $env:NODE_PATH
    $env:NODE_PATH = $rt.ModuleDir
    $prevEnc = $null
    try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

    $raw = ""
    # node 的进度日志走 stderr，脚本级 ErrorActionPreference=Stop 会把 stderr 当成异常，这里临时放宽
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = & $rt.Node @nodeArgs 2>&1 | Out-String
    } catch {
        $fail.Detail = "调用 node 失败：$($_.Exception.Message)"
    } finally {
        $ErrorActionPreference = $prevEap
        $env:NODE_PATH = $prevNodePath
        if ($prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
        Remove-Item Env:PORTAL_USER, Env:PORTAL_PASS, Env:PORTAL_SUFFIX -ErrorAction SilentlyContinue
    }

    $line = @($raw -split "`r?`n" | Where-Object { $_ -match '^\s*RESULT:\s*\{' }) | Select-Object -Last 1
    if (-not $line) {
        if (-not $fail.Detail) {
            $tail = @($raw -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | '
            $fail.Detail = "浏览器脚本无有效输出：$tail"
        }
        return [pscustomobject]$fail
    }

    try {
        $obj = $line.Substring($line.IndexOf('{')) | ConvertFrom-Json
    } catch {
        $fail.Detail = "无法解析浏览器脚本输出"
        return [pscustomobject]$fail
    }

    return [pscustomobject]@{
        Ok        = [bool]$obj.ok
        Stage     = [string]$obj.stage
        Detail    = [string]$obj.detail
        LoggedOut = [bool]$obj.loggedOut
        LoggedIn  = [bool]$obj.loggedIn
    }
}

function Invoke-HttpReloginAttempt {
    <# 旧方式：GET 注销 → 轮询确认下线 → POST 登录（waitsec 时 8 秒后重试一次） #>
    param([string]$Account, [string]$Password, [int]$Index, [int]$Total)

    Write-Log "第 $Index/$Total 次重登（HTTP）：先注销，再登录 ..."
    try {
        $null = Invoke-CampusLogout
    } catch {
        Write-Log "注销请求失败：$($_.Exception.Message)（继续尝试登录）" "WARN"
    }

    if (Wait-SessionTornDown -TimeoutSeconds 30) {
        Write-Log "注销已生效，正在重新登录 ..."
    } else {
        Write-Log "未能确认注销生效（可能仍在处理），仍尝试登录 ..." "WARN"
    }

    for ($j = 1; $j -le 2; $j++) {
        if ($j -gt 1) {
            Write-Log "上次登录被注销生效窗口拒绝，8 秒后重试登录 ..."
            Start-Sleep -Seconds 8
        }
        try {
            $resp = Invoke-CampusLogin -Account $Account -Password $Password
            $r = Parse-LoginResult -Content $resp.Content
            if ($r.Success) {
                Write-Log "登录请求已被接受（HTTP）"
                return $true
            }
            if ($r.Msg -match "waitsec") {
                Write-Log "第 $j 次登录被拒绝：$($r.Msg)（注销生效中，属正常现象）" "WARN"
                continue
            }
            Write-Log "第 $j 次登录被拒绝：$($r.Msg)" "ERROR"
            return $false
        } catch {
            Write-Log "第 $j 次登录请求失败：$($_.Exception.Message)" "ERROR"
            return $false
        }
    }
    return $false
}

function Invoke-ReloginAttempt {
    <#
        一次「注销 + 重登」，默认走浏览器拟人点击。
        降级与补救规则：
          - 浏览器环境缺失（no-runtime）→ 本次直接改用 HTTP 方式；
          - 注销已点掉但登录没成功 → 同一次尝试内补一次 HTTP 登录，
            避免把终端留在断网状态（这不算额外的重登轮次）。
    #>
    param([string]$Username, [string]$Password, [string]$Suffix = "", [int]$Index = 1, [int]$Total = 1)
    $fullAccount = "$Username$Suffix"

    if ($ReloginMode -ne "browser") {
        return (Invoke-HttpReloginAttempt -Account $fullAccount -Password $Password -Index $Index -Total $Total)
    }

    Write-Log "第 $Index/$Total 次重登：打开门户，拟人点击「注销」→ 输入账号密码 → 点击「登录」 ..."
    $r = Invoke-PortalBrowser -Mode relogin -Username $Username -Password $Password -Suffix $Suffix

    if ($r.Ok) {
        Write-Log "浏览器操作完成：已注销并重新登录（stage=$($r.Stage)）"
        return $true
    }

    if ($r.Stage -eq "no-runtime") {
        Write-Log "浏览器自动化不可用（$($r.Detail)），本次降级为 HTTP 方式重登" "WARN"
        return (Invoke-HttpReloginAttempt -Account $fullAccount -Password $Password -Index $Index -Total $Total)
    }

    Write-Log "浏览器重登失败（stage=$($r.Stage)）：$($r.Detail)" "WARN"

    if ($r.LoggedOut) {
        Write-Log "已点掉注销但登录未完成，本次尝试内补一次 HTTP 登录，避免留在断网状态 ..." "WARN"
        try {
            $resp = Invoke-CampusLogin -Account $fullAccount -Password $Password
            $res = Parse-LoginResult -Content $resp.Content
            if ($res.Success) {
                Write-Log "补救登录请求已被接受" "WARN"
                return $true
            }
            Write-Log "补救登录被拒绝：$($res.Msg)" "ERROR"
        } catch {
            Write-Log "补救登录请求失败：$($_.Exception.Message)" "ERROR"
        }
    }
    return $false
}

function Confirm-ConnectivityOrRelogin {
    <#
        先实测外网连通性；若不通，则注销并重新登录，最多 $MaxRetries 次（默认 2）。
        返回 $true = 网络已恢复正常；$false = 仍不通（疑似网络服务器故障）。

        次数语义：注销重登只做 $MaxRetries 轮，不再额外追加兜底轮次。
        （旧版末尾那段「30 秒冷却后直接登录」已移除，避免形成第 3 次尝试。）
    #>
    param([string]$Username, [string]$Password, [string]$Suffix = "")

    $net = Test-InternetConnectivity -Target $PingTarget -MaxLatencyMs $MaxLatencyMs
    if ($net.Ok) {
        Write-Log "外网连通正常（$($net.Detail)）"
        return $true
    }
    Write-Log "外网连通性异常：$($net.Detail)，将注销并重新登录" "WARN"

    for ($i = 1; $i -le $MaxRetries; $i++) {
        $ok = Invoke-ReloginAttempt -Username $Username -Password $Password -Suffix $Suffix -Index $i -Total $MaxRetries
        if (-not $ok) {
            Write-Log "第 $i/$MaxRetries 次重登未成功" "WARN"
            continue
        }

        Start-Sleep -Seconds 3   # 等待会话生效
        $net2 = Test-InternetConnectivity -Target $PingTarget -MaxLatencyMs $MaxLatencyMs
        if ($net2.Ok) {
            Write-Log "第 $i 次重登成功，网络已恢复（$($net2.Detail)）"
            return $true
        }
        Write-Log "第 $i 次重登后仍无法连通：$($net2.Detail)" "WARN"
    }

    Write-Log "连续 $MaxRetries 次重登后仍无法连通，疑似网络服务器出现故障（请检查网线/无线连接，或联系网络中心）" "ERROR"
    return $false
}

# ---------- 开机模式：等待网络就绪 / 跨任务互斥 ----------
function Wait-PortalReady {
    <#
        开机时 DHCP/DNS 往往还没就绪，先轮询 chkstatus 直到可达，再进入正式检查。
        返回 $true = 已就绪；$false = 超时。
        注意：这里只判断"认证服务器能否访问"，不判断是否在线。
    #>
    param([int]$TimeoutSeconds = 240, [int]$IntervalSeconds = 5)

    $start = Get-Date
    $deadline = $start.AddSeconds($TimeoutSeconds)
    $attempt = 0
    while ((Get-Date) -lt $deadline) {
        $attempt++
        $st = Get-OnlineStatus
        if (-not $st.Error) {
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            Write-Log "网络已就绪（第 $attempt 次探测，耗时 ${elapsed} 秒）"
            return $true
        }
        # 每 4 次才记一条，避免等待期间刷屏
        if ($attempt % 4 -eq 1) {
            Write-Log "等待网络就绪（第 $attempt 次）：$($st.Error)" "WARN"
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
    Write-Log "等待网络就绪超时（$TimeoutSeconds 秒），本次开机检查放弃" "WARN"
    return $false
}

function Enter-InstanceLock {
    <#
        定时任务与开机任务可能在同一时刻启动，用独占文件锁做互斥。
        进程退出时句柄自动释放，不会留下"死锁"；锁文件本身残留无害。
        返回 FileStream（拿到锁）或 $null（等待超时）。
    #>
    param([int]$WaitMs = 20000)

    $lockPath = Join-Path $ScriptDir "campus_login.lock"
    $deadline = (Get-Date).AddMilliseconds($WaitMs)
    do {
        try {
            return [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate,
                                          [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch {
            Start-Sleep -Milliseconds 600
        }
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Exit-WithBootSummary {
    <# 统一出口：开机模式补一条"本次结束"日志，事后能确认开机任务确实跑过 #>
    param([int]$Code)
    if ($Action -eq "boot") {
        if ($Code -eq 0) {
            Write-Log "开机联网检查完成，本次任务结束（任务保持就绪，下次开机仍会执行）"
        } else {
            Write-Log "开机联网检查未通过（退出码 $Code），本次结束" "WARN"
        }
    }
    exit $Code
}

# ======================= 主流程 =======================
switch ($Action) {

    "setup" {
        Invoke-Setup
        exit 0
    }

    "status" {
        $st = Get-OnlineStatus
        if ($st.Error) {
            Write-Log "无法连接认证服务器：$($st.Error)（请检查网络连接）" "ERROR"
            exit 3
        }
        if ($st.Online) {
            $who = if ($st.Uid) { "（账号 $($st.Uid)）" } else { "" }
            Write-Log "当前状态：在线 $who"
        } else {
            Write-Log "当前状态：离线"
        }
        exit 0
    }

    "logout" {
        # 优先用浏览器点「注销」（和真人操作一致）；浏览器不可用时退回 HTTP 注销
        if ($ReloginMode -eq "browser") {
            $r = Invoke-PortalBrowser -Mode logout -Username "" -Password "" -Suffix ""
            if ($r.Ok) {
                Write-Log "已通过浏览器点击「注销」完成注销（stage=$($r.Stage)）"
                exit 0
            }
            if ($r.Stage -ne "no-runtime") {
                Write-Log "浏览器注销失败（stage=$($r.Stage)）：$($r.Detail)" "ERROR"
                exit 1
            }
            Write-Log "浏览器自动化不可用（$($r.Detail)），改用 HTTP 注销" "WARN"
        }
        try {
            $null = Invoke-CampusLogout
            Write-Log "注销请求已发送（HTTP）"
        } catch {
            Write-Log "注销失败：$($_.Exception.Message)" "ERROR"
            exit 1
        }
        exit 0
    }

    "probe" {
        # 排错用：只打开门户看看页面长什么样，不做任何点击、不改变登录状态
        $r = Invoke-PortalBrowser -Mode probe -Username "" -Password "" -Suffix ""
        if ($r.Ok) {
            Write-Log "门户探测成功：$($r.Detail)"
            exit 0
        }
        Write-Log "门户探测失败（stage=$($r.Stage)）：$($r.Detail)" "ERROR"
        exit 1
    }

    "relogin" {
        # 手动验证：立刻做一次「点注销 → 点登录」，跑完再复核状态与外网连通性
        $cfg = Read-Config
        if (-not (Invoke-ReloginAttempt -Username $cfg.Username -Password $cfg.Password -Suffix $cfg.Suffix -Index 1 -Total 1)) {
            Write-Log "重登失败，失败截图见 browser_debug 目录" "ERROR"
            exit 1
        }
        Start-Sleep -Seconds 3
        $st = Get-OnlineStatus
        if ($st.Error) {
            Write-Log "重登后无法连接认证服务器：$($st.Error)" "ERROR"
            exit 3
        }
        if (-not $st.Online) {
            Write-Log "重登后状态复核显示离线" "ERROR"
            exit 4
        }
        $net = Test-InternetConnectivity -Target $PingTarget -MaxLatencyMs $MaxLatencyMs
        if ($net.Ok) {
            Write-Log "重登成功，外网连通正常（$($net.Detail)）"
            exit 0
        }
        Write-Log "重登请求成功，但外网仍无法连通：$($net.Detail)" "ERROR"
        exit 4
    }

    { $_ -in "auto", "login", "boot" } {
        # 定时任务与开机任务可能同时触发，先拿互斥锁，避免两边同时登录互相踢
        $lock = Enter-InstanceLock -WaitMs 20000
        if (-not $lock) {
            Write-Log "另一个实例正在运行（定时检查与开机检查撞在一起），本次跳过" "WARN"
            exit 0
        }

        if ($Action -eq "boot") {
            # 开机触发：先等网络就绪；本次一律走 HTTP（session 0 里不启动浏览器）
            Write-Log "== 开机触发：检查联网状态 =="
            $ReloginMode = "http"
            if ($WaitForNetworkSec -gt 0) {
                if (-not (Wait-PortalReady -TimeoutSeconds $WaitForNetworkSec)) { Exit-WithBootSummary 3 }
            }
        }

        $cfg = Read-Config
        $account = "$($cfg.Username)$($cfg.Suffix)"

        if ($Action -in @("auto", "boot")) {
            $st = Get-OnlineStatus
            if ($st.Error) {
                Write-Log "无法连接认证服务器：$($st.Error)（本次跳过，等待下次重试）" "WARN"
                Exit-WithBootSummary 3
            }
            if ($st.Online) {
                # 已在线 —— 不重复登录，但要实测外网连通性
                # （存在「认证显示在线、实际却上不了网」的情况）
                $who = if ($st.Uid) { "（$($st.Uid)）" } else { "" }
                Write-Log "已在线 $who，正在检测外网连通性 ..."
                if (Confirm-ConnectivityOrRelogin -Username $cfg.Username -Password $cfg.Password -Suffix $cfg.Suffix) { Exit-WithBootSummary 0 }
                Exit-WithBootSummary 4
            }
            Write-Log "检测到离线，正在登录账号 $account ..."
        } else {
            Write-Log "强制登录账号 $account ..."
        }

        try {
            $resp = Invoke-CampusLogin -Account $account -Password $cfg.Password
        } catch {
            Write-Log "登录请求失败：$($_.Exception.Message)" "ERROR"
            Exit-WithBootSummary 1
        }

        $result = Parse-LoginResult -Content $resp.Content
        if (-not $result.Success) {
            Write-Log "登录失败：$($result.Msg)" "ERROR"
            Exit-WithBootSummary 1
        }

        # 登录后复核在线状态，确认真正生效
        Start-Sleep -Seconds 1
        $st2 = Get-OnlineStatus
        if (-not $st2.Online) {
            Write-Log "登录请求已被接受，但状态复核显示离线（可能是会话生效延迟，下次轮询会重试）" "WARN"
            Exit-WithBootSummary 0
        }

        Write-Log "登录成功，当前在线。"
        # 登录成功 ≠ 能上网：实测外网连通性，不通则注销重登
        if (Confirm-ConnectivityOrRelogin -Username $cfg.Username -Password $cfg.Password -Suffix $cfg.Suffix) { Exit-WithBootSummary 0 }
        Exit-WithBootSummary 4
    }
}
