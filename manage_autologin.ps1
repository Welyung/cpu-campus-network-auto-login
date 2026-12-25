<#
.SYNOPSIS
    校园网自动联网管理（交互式，双击「自动联网管理.cmd」运行）

.DESCRIPTION
    菜单功能：
      1. 启动自动联网 —— 依次输入：间隔时长（默认 4 小时）→ 账号 → 密码，自动注册计划任务
      2. 关闭自动联网 —— 删除计划任务（已保存的账号密码会保留，下次启用无需重输）
      3. 立即执行一次 —— 手动触发一次检测/登录，用于验证配置是否正确

    计划任务行为：按设定间隔执行 campus_login.ps1 -Action auto，
    已在线则跳过，仅在掉线时自动登录（不会抢占其他在线终端）。

.NOTES
    账号密码经 Windows DPAPI 加密保存于 campus_login_config.xml，仅当前用户可解密。
#>
[CmdletBinding()]
param()

#====================== 基本路径 ======================
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ScriptDir)) {
    try { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path } catch { }
}
if ([string]::IsNullOrWhiteSpace($ScriptDir)) { $ScriptDir = (Get-Location).Path }

$TaskName   = "CampusNetAutoLogin"
$BootTaskName = "CampusNetAutoLoginBoot"
$MainScript = Join-Path $ScriptDir "campus_login.ps1"
$ConfigPath = Join-Path $ScriptDir "campus_login_config.xml"
$LogFile    = Join-Path $ScriptDir "campus_login.log"

$ProgressPreference = "SilentlyContinue"
$ErrorActionPreference = "Stop"   # 确保注册任务等失败时进入 catch，不会误报成功

#====================== 输出工具 ======================
function Write-Head {
    param([string]$Text)
    Write-Host ""
    Write-Host ("=" * 58) -ForegroundColor DarkCyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ("=" * 58) -ForegroundColor DarkCyan
}
function Write-Ok   { param([string]$t) Write-Host "  [成功] $t" -ForegroundColor Green }
function Write-Err  { param([string]$t) Write-Host "  [失败] $t" -ForegroundColor Red }
function Write-Info { param([string]$t) Write-Host "  $t" -ForegroundColor Gray }

#====================== 计划任务操作 ======================
function Register-AutoLoginTask {
    <#
        注册/更新计划任务。为避免个别环境下「拒绝访问」，依次尝试三种方式：
          A. Register-ScheduledTask 不指定主体（默认当前用户，最宽松）
          B. Register-ScheduledTask 显式指定主体（登录时运行 + 每 N 小时重复）
          C. schtasks /create /rl limited /it（完全不同的底层路径，兜底）
        成功返回所用方法（"A"/"B"/"C"）；全部失败则抛出包含全部错误详情的异常。
    #>
    param([double]$IntervalHours)

    if (-not (Test-Path $MainScript)) {
        throw "找不到主脚本：$MainScript"
    }

    # 已存在同名任务先尝试删除（避免旧任务归属冲突导致注册失败）
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop | Out-Null } catch { }
    }

    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument ("-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"{0}`" -Action auto" -f $MainScript)

    # ---------- 方法 A：不指定主体（默认当前用户/交互式登录，最可能成功） ----------
    try {
        $triggerLogon  = New-ScheduledTaskTrigger -AtLogOn
        $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
            -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action `
            -Trigger $triggerLogon, $triggerRepeat -Settings $settings `
            -Description ("校园网自动登录：每 {0} 小时检测一次在线状态，掉线自动登录 p.cpu.edu.cn" -f $IntervalHours) `
            -Force -ErrorAction Stop | Out-Null
        return "A"
    } catch {
        $errA = $_.Exception.Message
    }

    # ---------- 方法 B：显式指定主体（仅当前用户、仅登录时运行） ----------
    try {
        $triggerLogon  = New-ScheduledTaskTrigger -AtLogOn
        $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
            -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal `
            -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) `
            -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $TaskName -Action $action `
            -Trigger $triggerLogon, $triggerRepeat -Settings $settings -Principal $principal `
            -Description ("校园网自动登录：每 {0} 小时检测一次在线状态，掉线自动登录 p.cpu.edu.cn" -f $IntervalHours) `
            -Force -ErrorAction Stop | Out-Null
        return "B"
    } catch {
        $errB = $_.Exception.Message
    }

    # ---------- 方法 C：schtasks（完全不同的底层路径，兜底） ----------
    try {
        $totalMinutes = [int][math]::Round($IntervalHours * 60)
        if ($totalMinutes -lt 1) { $totalMinutes = 1 }
        $tr = "powershell -ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"$MainScript`" -Action auto"
        $startTime = (Get-Date).ToString("HH:mm")
        # 整小时间隔用 hourly 表达（任务计划程序里显示「每 4 小时」更直观），否则用分钟
        if ($IntervalHours -ge 1 -and $IntervalHours -le 23 -and
            [math]::Abs($IntervalHours - [math]::Round($IntervalHours)) -lt 0.001) {
            $scaleArgs = @("/sc", "hourly", "/mo", ([int][math]::Round($IntervalHours)).ToString())
        } else {
            $scaleArgs = @("/sc", "minute", "/mo", $totalMinutes.ToString())
        }
        $schtasksArgs = @("/create", "/tn", $TaskName, "/tr", $tr) + $scaleArgs +
                        @("/st", $startTime, "/rl", "limited", "/it", "/f")
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"   # 避免 schtasks 的 stderr 触发 Stop
        $null = & schtasks.exe @schtasksArgs
        $code = $LASTEXITCODE
        $ErrorActionPreference = $oldEap
        if ($code -eq 0) { return "C" }
        $errC = "schtasks 退出码 $code"
    } catch {
        $errC = $_.Exception.Message
    }

    throw ("三种注册方式均失败。`n  A(默认主体): {0}`n  B(显式主体): {1}`n  C(schtasks): {2}" -f $errA, $errB, $errC)
}

function Unregister-AutoLoginTask {
    <# 删除计划任务；返回 $true 表示原本存在并已删除 #>
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $false }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    return $true
}

function Test-IsAdmin {
    $p = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Register-BootTask {
    <#
        注册「开机即联网」任务（与定时任务并存）：
          · 触发：系统启动，不依赖用户登录
          · 主体：当前用户 + S4U（不保存 Windows 密码；实测该上下文可正常解密 DPAPI 凭据）
          · 动作：campus_login.ps1 -Action boot -WaitForNetworkSec 240
        需要管理员权限。
    #>
    if (-not (Test-IsAdmin)) {
        throw "注册开机任务需要管理员权限。请右键 自动联网管理.cmd → 以管理员身份运行，再选 4。"
    }
    if (-not (Test-Path $MainScript)) { throw "找不到主脚本：$MainScript" }

    $existing = Get-ScheduledTask -TaskName $BootTaskName -ErrorAction SilentlyContinue
    if ($existing) {
        try { Unregister-ScheduledTask -TaskName $BootTaskName -Confirm:$false -ErrorAction Stop | Out-Null } catch { }
    }

    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument ("-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"{0}`" -Action boot -WaitForNetworkSec 240" -f $MainScript)
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
        -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal `
        -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) `
        -LogonType S4U -RunLevel Limited

    Register-ScheduledTask -TaskName $BootTaskName -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Force -ErrorAction Stop `
        -Description "校园网自动登录（开机即联网）：系统启动后等待网络就绪，检查并在掉线时登录 p.cpu.edu.cn" | Out-Null
}

function Unregister-BootTask {
    <# 移除开机任务；返回 $true 表示原本存在并已删除 #>
    $t = Get-ScheduledTask -TaskName $BootTaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $false }
    Unregister-ScheduledTask -TaskName $BootTaskName -Confirm:$false
    return $true
}

function Get-AutoLoginTaskState {
    <# 返回 $null（未启用）或包含 Interval/LastRunTime/LastResult 的哈希表 #>
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $null }
    $interval = $null
    foreach ($tr in $t.Triggers) {
        if ($tr.Repetition -and $tr.Repetition.Interval) {
            # 任务计划程序返回的是 ISO 8601 时长字符串（如 PT4H / PT240M），统一转为 TimeSpan
            $raw = [string]$tr.Repetition.Interval
            try { $interval = [System.Xml.XmlConvert]::ToTimeSpan($raw.Trim()) } catch { $interval = $null }
            break
        }
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    return @{
        Interval    = $interval
        LastRunTime = if ($info) { $info.LastRunTime } else { $null }
        LastResult  = if ($info) { [int]$info.LastTaskResult } else { $null }
    }
}

#====================== 账号配置操作 ======================
function Get-SavedAccount {
    <# 返回已保存的「账号+后缀」字符串，未配置返回 $null #>
    if (-not (Test-Path $ConfigPath)) { return $null }
    try {
        $cfg = Import-Clixml -Path $ConfigPath
        if ([string]::IsNullOrWhiteSpace($cfg.Username)) { return $null }
        return "$($cfg.Username)$($cfg.Suffix)"
    } catch { return $null }
}

function Save-AccountConfig {
    <# 用 DPAPI 加密密码并保存配置（仅当前 Windows 用户可解密） #>
    param(
        [string]$Username,
        [string]$Suffix,
        [SecureString]$Password
    )
    [pscustomobject]@{
        Username = $Username
        Suffix   = $Suffix
        Password = $Password | ConvertFrom-SecureString
    } | Export-Clixml -Path $ConfigPath
}

#====================== 交互输入 ======================
function Read-IntervalHours {
    <# 读取间隔时长（小时），空输入默认 4 #>
    while ($true) {
        $raw = Read-Host "  请输入自动联网间隔时长（小时，默认 4，回车确认）"
        if ($null -eq $raw) { $raw = "" }
        $raw = $raw.Trim()
        if ([string]::IsNullOrEmpty($raw)) { return 4.0 }
        $v = 0.0
        if ([double]::TryParse($raw, [ref]$v) -and $v -gt 0) { return $v }
        Write-Host "  请输入大于 0 的数字，例如 4 或 0.5（0.5 小时 = 30 分钟）" -ForegroundColor Yellow
    }
}

function Read-AccountSuffix {
    Write-Host "  请选择账号类型："
    Write-Host "    1) 校园用户（默认，无后缀）"
    Write-Host "    2) 校园电信（后缀 @dx）"
    Write-Host "    3) 校园联通（后缀 @lt）"
    while ($true) {
        $c = Read-Host "  请输入序号 [1]"
        if ($null -eq $c) { return "" }
        $c = $c.Trim()
        switch ($c) {
            ""    { return "" }
            "1"   { return "" }
            "2"   { return "@dx" }
            "3"   { return "@lt" }
            default { Write-Host "  请输入 1 / 2 / 3，或直接回车选择默认" -ForegroundColor Yellow }
        }
    }
}

function Read-YesNo {
    param(
        [string]$Prompt,
        [bool]$DefaultYes = $true
    )
    $tail = if ($DefaultYes) { "(Y/n)" } else { "(y/N)" }
    while ($true) {
        $c = Read-Host "  $Prompt $tail"
        if ($null -eq $c) { return $DefaultYes }
        $c = $c.Trim().ToLower()
        if ([string]::IsNullOrEmpty($c)) { return $DefaultYes }
        if ($c -in "y", "yes") { return $true }
        if ($c -in "n", "no") { return $false }
        Write-Host "  请输入 y 或 n" -ForegroundColor Yellow
    }
}

function Read-NonEmpty {
    param([string]$Prompt)
    while ($true) {
        $v = Read-Host "  $Prompt"
        if ($null -ne $v) { $v = $v.Trim() }
        if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
        Write-Host "  输入不能为空，请重新输入" -ForegroundColor Yellow
    }
}

function Format-Interval {
    <#
        把间隔时长格式化成中文描述。
        注意：既可接受 TimeSpan，也可接受 ISO 8601 时长字符串
        （任务计划程序读出的 Repetition.Interval 就是 "PT4H" 这种格式）
    #>
    param($Ts)
    $span = $null
    if ($Ts -is [TimeSpan]) {
        $span = [TimeSpan]$Ts
    } elseif ($Ts -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($Ts)) {
            try { $span = [System.Xml.XmlConvert]::ToTimeSpan($Ts.Trim()) } catch { $span = $null }
        }
    } elseif ($null -ne $Ts) {
        try { $span = [TimeSpan]$Ts } catch { $span = $null }
    }
    if ($null -eq $span -or $span.TotalSeconds -le 0) { return "未知" }
    if ($span.TotalHours -ge 1) { return ("{0} 小时" -f [math]::Round($span.TotalHours, 2)) }
    return ("{0} 分钟" -f [int][math]::Round($span.TotalMinutes))
}

function Show-LogTail {
    param([int]$Lines = 5)
    if (Test-Path $LogFile) {
        Get-Content $LogFile -Tail $Lines | ForEach-Object { Write-Info "  $_" }
    } else {
        Write-Info "  （暂无日志文件）"
    }
}

#====================== 菜单动作 ======================
function Show-Status {
    $state = Get-AutoLoginTaskState
    if ($state) {
        Write-Info ("任务状态  : 已启用（每 {0}自动检测一次）" -f (Format-Interval $state.Interval))
        if ($state.LastRunTime) {
            $r = if ($state.LastResult -eq 0) { "成功" } else { "失败（退出码 $($state.LastResult)）" }
            Write-Info ("上次运行  : {0:yyyy-MM-dd HH:mm:ss}  结果: {1}" -f $state.LastRunTime, $r)
        } else {
            Write-Info "上次运行  : 尚未执行"
        }
    } else {
        Write-Info "任务状态  : 未启用"
    }
    $boot = Get-ScheduledTask -TaskName $BootTaskName -ErrorAction SilentlyContinue
    if ($boot) { Write-Info "开机任务  : 已注册（开机后无需登录即检查联网）" }
    else { Write-Info "开机任务  : 未注册（仅登录后按间隔检查）" }
    $saved = Get-SavedAccount
    if ($saved) { Write-Info "账号配置  : 已保存（$saved）" }
    else { Write-Info "账号配置  : 未配置" }
}

function Start-EnableFlow {
    Write-Head "启动自动联网"

    # 第 1 步：间隔时长
    $hours = Read-IntervalHours
    Write-Info "间隔时长已设置为：$(Format-Interval (New-TimeSpan -Hours $hours))"

    # 第 2 步：账号密码（已有配置时可选择复用）
    $username = $null
    $suffix   = ""
    $saved = Get-SavedAccount
    if ($saved -and (Read-YesNo "检测到已保存的账号 $saved ，是否继续使用该账号？")) {
        $cfg = Import-Clixml -Path $ConfigPath
        $username = $cfg.Username
        $suffix   = $cfg.Suffix
        Write-Info "使用已保存账号：$saved"
    }
    if (-not $username) {
        $username = Read-NonEmpty "请输入登录账号（学号/工号）"
        $suffix   = Read-AccountSuffix
        $secure = Read-Host "  请输入校园网密码" -AsSecureString
        while ($secure.Length -eq 0) {
            Write-Host "  密码不能为空" -ForegroundColor Yellow
            $secure = Read-Host "  请输入校园网密码" -AsSecureString
        }
        try {
            Save-AccountConfig -Username $username -Suffix $suffix -Password $secure
            Write-Ok "账号密码已加密保存（仅当前 Windows 用户可解密）"
        } catch {
            Write-Err "保存账号配置失败：$($_.Exception.Message)"
            return
        }
    }

    # 第 3 步：注册计划任务
    try {
        $method = Register-AutoLoginTask -IntervalHours $hours
        Write-Ok "计划任务已注册：每 $(Format-Interval (New-TimeSpan -Hours $hours))检测一次，掉线自动登录"
    } catch {
        Write-Err "注册计划任务失败：$($_.Exception.Message)"
        Write-Host ""
        $isAdmin = (New-Object System.Security.Principal.WindowsPrincipal(
            [System.Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
            [System.Security.Principal.WindowsBuiltInRole]::Administrator)
        Write-Info "当前账户是否为管理员：$(if ($isAdmin) { '是' } else { '否' })"
        Write-Info "账号密码已保存，无需重新输入。请按顺序尝试："
        Write-Info "  1. 关闭本窗口 → 右键 自动联网管理.cmd → 「以管理员身份运行」 → 再选 1（间隔可重设）"
        Write-Info "  2. 若您是公司/学校统管的电脑，可能是组策略限制了创建计划任务，"
        Write-Info "     可改用方式：手动把 campus_login.ps1 加入「任务计划程序」或开机启动文件夹"
        Write-Info "  3. 把上面的完整错误信息反馈给助手，可进一步精准定位"
        return
    }

    # 第 4 步：立即执行一次验证
    if (Read-YesNo "是否立即执行一次以验证配置？") {
        try {
            $infoBefore = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
            $runBefore = if ($infoBefore) { $infoBefore.LastRunTime } else { $null }
            Start-ScheduledTask -TaskName $TaskName
            Write-Info "任务已触发，等待执行结果 ..."
            # 轮询等待本次执行完成（最多 30 秒），避免用固定等待误判
            $deadline = (Get-Date).AddSeconds(30)
            $result = $null
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 2
                $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
                if ($info -and $info.LastRunTime -ne $runBefore) {
                    $result = [int]$info.LastTaskResult
                    break
                }
            }
            if ($null -eq $result) {
                Write-Info "任务可能仍在执行，可稍后查看日志确认"
                Show-LogTail -Lines 5
            } elseif ($result -eq 0) {
                Write-Ok "验证成功，自动联网已生效"
                Write-Info "本次运行记录（见时间戳）："
                Show-LogTail -Lines 1
            } else {
                Write-Err "任务返回退出码 $result，最近日志如下："
                Show-LogTail -Lines 5
            }
        } catch {
            Write-Err "执行任务失败：$($_.Exception.Message)"
        }
    }
}

function Start-DisableFlow {
    Write-Head "关闭自动联网"
    try {
        $removed = Unregister-AutoLoginTask
        if ($removed) {
            Write-Ok "计划任务已删除，自动联网已停止"
        } else {
            Write-Info "当前没有已注册的定时任务，无需关闭"
        }
        # 开机任务一并移除，避免出现"关了还在跑"的情况
        $bootRemoved = $false
        try { $bootRemoved = Unregister-BootTask } catch { }
        if ($bootRemoved) {
            Write-Ok "开机任务也已移除"
        }
    } catch {
        Write-Err "删除计划任务失败：$($_.Exception.Message)"
        return
    }
    $saved = Get-SavedAccount
    if ($saved) {
        Write-Info "已保存的账号（$saved）和密码予以保留，下次启用无需重新输入"
    }
}

function Start-BootFlow {
    Write-Head "开机自动联网（无需登录 Windows）"

    if (-not (Test-IsAdmin)) {
        Write-Err "这个操作需要管理员权限"
        Write-Info "原因：注册「无人登录时运行」的任务需要一次提权"
        Write-Info "做法：关闭本窗口 → 右键 自动联网管理.cmd → 「以管理员身份运行」→ 再选 4"
        return
    }
    if (-not (Get-SavedAccount)) {
        Write-Err "还没有保存账号密码，请先选 1 完成配置"
        return
    }

    $existing = Get-ScheduledTask -TaskName $BootTaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Info "检测到已注册的开机任务（重启后无需登录即检查联网）"
        if (Read-YesNo "是否移除它？" $false) {
            try {
                Unregister-BootTask | Out-Null
                Write-Ok "开机任务已移除，之后只在登录后按间隔检查"
            } catch {
                Write-Err "移除失败：$($_.Exception.Message)"
            }
        } else {
            Write-Info "已取消，保持现状"
        }
        return
    }

    try {
        Register-BootTask
        Write-Ok "开机任务已注册：系统启动后自动等待网络并就绪联网"
        Write-Info "运行方式：当前用户 + S4U（不保存 Windows 密码），重启后无需登录即可执行"
        Write-Info "本次开机任务只用 HTTP 方式登录；拟人点击仍由原有的定时任务负责"
        Write-Info "两者通过 campus_login.lock 互斥，不会同时登录把彼此踢下线"
        Write-Info "检查完成即退出，任务保持「就绪」，下次开机照常执行"
    } catch {
        Write-Err "注册开机任务失败：$($_.Exception.Message)"
    }
}

function Start-TestFlow {
    Write-Head "立即执行一次"
    if (-not (Test-Path $MainScript)) {
        Write-Err "找不到主脚本：$MainScript"
        return
    }
    Write-Info "正在执行 campus_login.ps1 -Action auto ..."
    Write-Host ""
    & powershell.exe -ExecutionPolicy Bypass -NoProfile -File $MainScript -Action auto
    Write-Host ""
    Write-Info "（以上为本次执行输出；详细日志见 campus_login.log）"
}

#====================== 主菜单 ======================
function Show-Menu {
    while ($true) {
        Clear-Host
        Write-Head "校园网自动联网管理   p.cpu.edu.cn"
        try { Show-Status } catch { Write-Info "（状态信息读取失败：$($_.Exception.Message)）" }
        Write-Host ""
        Write-Host "    1. 启动自动联网（设置间隔时长 + 账号密码）"
        Write-Host "    2. 关闭自动联网（含开机任务）"
        Write-Host "    3. 立即执行一次（测试当前配置）"
        Write-Host "    4. 开机自动联网（重启后无需登录，需管理员）"
        Write-Host "    0. 退出"
        Write-Host ""
        $choice = (Read-Host "  请选择 [0]").Trim()
        switch ($choice) {
            "1" { Start-EnableFlow }
            "2" { Start-DisableFlow }
            "3" { Start-TestFlow }
            "4" { Start-BootFlow }
            "0" { return }
            ""  { return }
            default {
                Write-Host "  无效的选择，请输入 0-4" -ForegroundColor Yellow
                Start-Sleep -Seconds 1
                continue
            }
        }
        Write-Host ""
        Read-Host "  按回车键返回菜单" | Out-Null
    }
}

#====================== 入口 ======================
# 被「点号源引用」（. 脚本名）加载时不自动运行菜单，便于测试
if ($MyInvocation.InvocationName -ne '.') {
    if (-not (Test-Path $MainScript)) {
        Write-Err "找不到主脚本 campus_login.ps1，请将本脚本与 campus_login.ps1 放在同一目录"
        Read-Host "  按回车键退出" | Out-Null
        exit 1
    }
    try {
        Show-Menu
    } catch {
        # 兜底：把未预期的异常变成可读提示，避免双击时只看到一堆原始报错
        Write-Host ""
        Write-Err "程序出现未预期的错误：$($_.Exception.Message)"
        Write-Host "  排查线索（可截图反馈）：" -ForegroundColor Yellow
        Write-Host "  $($_.ScriptStackTrace)" -ForegroundColor DarkGray
        Write-Host ""
        Read-Host "  按回车键退出" | Out-Null
        exit 1
    }
}
