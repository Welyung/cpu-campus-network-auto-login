# 中国药科大学校园网自动登录

面向 `p.cpu.edu.cn`（Dr.COM ePortal）的 Windows 自动联网脚本。支持定时登录、在线状态检测、外网连通性验证，以及“认证通过但无法上网”时的自动注销重登。

> 仅供使用本人校园网账号。密码通过 Windows DPAPI 加密保存在本机，不会上传到 Git 仓库。

## 功能

- 按设定间隔检测在线状态（默认 4 小时），掉线后自动登录。
- 已在线时探测 `www.bilibili.com` 的延迟与连通性，避免重复登录。
- 外网异常时自动注销并重登，最多重登 2 次。
- 浏览器自动化重登优先，缺少浏览器运行环境时降级为 HTTP 请求。
- 账号密码交互式配置，仅当前 Windows 用户可解密。
- 开机任务与定时任务互斥，避免同时执行导致重复登录。

## 文件

| 文件 | 用途 |
|---|---|
| `自动联网管理.cmd` | 双击入口：启用、关闭或立即执行自动联网 |
| `manage_autologin.ps1` | 交互式菜单与计划任务管理 |
| `campus_login.ps1` | 登录、状态查询、连通性检测和重登主逻辑 |
| `portal_browser.js` | 通过 Playwright 驱动 Edge/Chrome 完成注销与登录 |

## 环境要求

- Windows 10/11
- Windows PowerShell 5.1 或更高版本
- Edge 或 Chrome 浏览器（推荐 Edge）
- Node.js 与 `playwright-core`（仅浏览器自动化模式需要；缺少时自动使用 HTTP 模式）

项目脚本会自动查找已安装的 Node.js 与 `playwright-core`。也可以在项目根目录放置：

```text
runtime/node.exe
runtime/node_modules/playwright-core/
```

## 使用

1. 双击 `自动联网管理.cmd`。
2. 选择 `1` 启动自动联网。
3. 按提示输入间隔时长（默认 4 小时）、校园网账号和密码。
4. 注册完成后选择是否立即执行一次验证。

之后脚本按设定周期运行。需要停止时，再次双击入口并选择 `2`。

### 命令行

```powershell
# 配置账号密码
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action setup

# 查看在线状态
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action status

# 执行一次检测/登录
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action auto

# 强制登录
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action login

# 注销
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action logout
```

## 可调参数

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-PingTarget` | `www.bilibili.com` | 外网连通性探测目标 |
| `-MaxLatencyMs` | `1000` | 允许的最大延迟（毫秒） |
| `-MaxRetries` | `2` | 连通性异常时的最大重登次数 |
| `-ReloginMode` | `browser` | 重登方式：`browser` 或 `http` |
| `-BrowserDebug` | 关闭 | 保存浏览器截图与页面快照用于排错 |
| `-WaitForNetworkSec` | `0` | 开机模式等待网络就绪的秒数，建议 `240` |

示例：

```powershell
powershell -ExecutionPolicy Bypass -File .\campus_login.ps1 -Action auto -PingTarget www.baidu.com -MaxLatencyMs 500
```

## 退出码

| 退出码 | 含义 |
|---|---|
| `0` | 成功、在线且网络正常 |
| `1` | 登录失败 |
| `2` | 缺少账号配置 |
| `3` | 认证服务器不可达 |
| `4` | 重登后仍无法连通，疑似网络服务器故障 |

## 安全说明

- `campus_login_config.xml` 保存 DPAPI 加密后的密码，仅当前 Windows 用户可解密，不能直接拷贝到其他电脑使用。
- `.gitignore` 已排除账号配置、日志、浏览器调试文件、发布包和含个人学号的分析报告。
- 请勿将本机配置文件或运行日志提交到公开仓库。
