# 运行方法

## Linux

需要 Bash 和 mktemp，首次安装、首次下载功能及更新时需要 wget。首次安装或从旧版迁移，在 Bash 中执行：

```bash
wget -O vps-start.sh https://raw.githubusercontent.com/GenkiBob/vps-scripts/main/start.sh && bash vps-start.sh
```

安装完成后，直接使用本地入口，无需再次下载启动文件：

```bash
bash "${XDG_DATA_HOME:-$HOME/.local/share}/vps-scripts/start.sh"
```

菜单中输入 `u` 检查并更新菜单和已下载功能；也可以运行：

```bash
bash "${XDG_DATA_HOME:-$HOME/.local/share}/vps-scripts/start.sh" --update
```

已下载完整项目时，仍可在项目目录使用本地源码运行：

```bash
bash main.sh
```

输入菜单编号并回车执行，执行结束返回菜单，输入 `0` 退出。

功能脚本首次选择时才下载并保存在本地，之后复用；默认保存目录为 `~/.local/share/vps-scripts`（设置 XDG_DATA_HOME 时跟随该目录）。界面显示实际保存路径和版本；不自动检查更新，离线可启动并使用已有脚本，功能本身可能仍需联网。

“配置 SmartDNS”需要 root，支持 Debian/Ubuntu + systemd、amd64/arm64，且 `/etc/resolv.conf` 为普通静态文件；不接管已有 SmartDNS、resolved/NetworkManager 或检测到的 DHCP 配置。需先准备工具：

```bash
apt install dnsutils curl python3 ca-certificates iproute2 util-linux
```

选择菜单 `2`，按提示输入 DNS 地址。脚本测试通过后下载并校验官方 SmartDNS，保存原 DNS；首选断连使用原 DNS，恢复后重新优先首选。成功后显示 9 项服务的访问测试，HTTP 拒绝或限流不代表解锁成功。使用独立 DNS/DoH 的应用不受系统 DNS 控制。

原配置备份在 `/var/lib/vps-smartdns/original-resolv.conf`，中断后可重新运行；需要手动恢复最初系统 DNS 时，以 root 执行：

```bash
cat /var/lib/vps-smartdns/original-resolv.conf > /etc/resolv.conf && systemctl disable --now vps-smartdns.service
```

Linux 菜单 `5` 测试 SOCKS5 代理，需要 Bash、curl 7.63 或更新版本、Python 3、系统 CA 证书和常用 GNU 工具，Ping 项另需 ping。输入 `IP:Port:user:passwd` 后测试三轮，分别显示代理入口 TCP、由代理连接域名后的 HTTPS 响应、UDP 公共 DNS 往返；失败时显示所在阶段。随后可按需选测，下载和上传每次各传输 10 MB 测试数据。

菜单 `4` 的 HEV 临时日志会短暂中断正在运行的实例。此时需要 util-linux 的 `nsenter`，以读取该实例实际使用的 DNS 配置供临时服务使用。已停止的实例使用本机 DNS 调试。

### SmartDNS 管理

菜单 `6`「SmartDNS」提供安装、启动／重启、停止、卸载、模式切换和 1stream 管理；菜单 `2` 保留旧版首选 DNS 配置器。两者不能同时接管系统解析。新管理器需要 root，支持 Debian/Ubuntu、systemd 和 amd64/arm64；需要 Bash、Python 3、curl、dig、系统 CA 证书、dpkg-deb、iproute2、util-linux 及 GNU 常用工具，编辑自定义规则另需 nano。缺少依赖时提示并退出，不自动安装。

首次选择「安装 SmartDNS」先保存原解析方式及实际普通 DNS 上游，下载并校验固定版本，验证本机 UDP/TCP 解析后才接入系统 DNS、启用开机自启。支持静态文件，以及标准 systemd-resolved、NetworkManager、Debian resolvconf 入口；恢复时还原符号链接、相关 DNS/NSS 设置和原 SmartDNS 服务状态，不锁定 resolv.conf。未知链接、独立挂载的 resolv.conf、无法识别的 DHCP 管理等环境会在变更前退出。无法可靠取得真实上游时要求补充原上游，验证未通过则保留原状态，不使用预设公共 DNS。第三方 SmartDNS 仅识别标准 `smartdns.service` 和旧版 `vps-smartdns.service`，需先备份并明确确认接管；未知服务管理方式需自行处理，第三方文件不会被卸载。

进入菜单会显示实际服务状态、开机自启、配置模式、1stream 是否配置／待应用，以及系统 DNS 是否接入。受支持的第三方 SmartDNS 会显示运行／停止及「其他配置」，多个服务分别列出；无法判定时明确提示，不在状态查询中接管。停止时显示「已选配置」，不表示正在生效。普通 DNS 模式只查询接管前保存的普通上游；1stream 模式仅将官方及有效自定义规则命中的域名送至 1stream，其余使用普通上游。故障时可手动切回普通模式，SmartDNS 继续运行，1stream 资料保留。NF 仅显示「尚未提供」。

1stream 操作顺序：

1. 选择「1stream 管理 → 初始化」，输入面板提供的 **1stream 接入地址**（仅主机名，不含协议、路径或端口）。工具组合为 `https://<主机名>/dns-query`，保留主机名拼写，验证正常 TLS 证书及实际 DoH DNS 响应；引导解析、地址重试、TLS、HTTP 标头和本文共用 30 秒接入测试期限。通过后保存，再询问是否切换。
2. 「测试」分别报告配置、DNS 接入及本机分流结果；通过不代表实际账号登录、地区或播放解锁成功。
3. 「修改接入地址」「编辑本地自定义配置」「更新官方规则」均基于最新候选资料，不丢失其他待应用变更；验证成功才保存。正在使用 1stream 时询问是否立即应用，否则只保存。普通模式或停止状态不会自动切换、启动。
4. 切换模式时应用完整候选版本并列出合并变更；服务已停止时询问是否同时启动，拒绝后仅保存选择。手动启动使用已选版本，不会悄悄应用其他候选修改。

自定义编辑使用 nano，只允许以下规则格式，以及空行和 `#` 注释：

```text
nameserver /example.com/onestream
nameserver /example.org/normal
```

`onestream` 表示 1stream 分流组，`normal` 表示普通上游组。规则按域名后缀匹配，也接受合法顶级域；自定义同名域规则明确替换官方规则，更具体的子域规则优先。重复自定义、通配符及其他 SmartDNS 指令会被拒绝。接入主机名固定由普通上游引导，禁止将它自定义至 1stream，避免循环。不能通过自定义修改监听、上游接入地址、文件位置或引用其他文件。普通模式不加载任何 1stream 自定义规则。规则更新仅手动执行，相同内容不重载；显示内容 SHA-256 及规则数量变化，不把规则变化解释为实际解锁能力增加。官方规则取自 [1stream 公开仓库](https://github.com/1-stream/1stream-public-utils)，接入方式见 [1stream 官方教程](https://docs.1stream.icu/new/smartdns-fen-liu-jiao-cheng)。

新管理器仅在本机回环地址监听，服务为 `vps-smartdns-manager.service`，生成配置为 `/etc/vps-smartdns-manager.conf`，安装目录为 `/usr/local/lib/vps-smartdns-manager`。原 DNS 恢复资料、候选资料、已选版本、备份及事务记录保存在仅 root 可读的 `/var/lib/vps-smartdns-manager`：`original` 是首次恢复资料，`candidate` 是最新已保存候选，`active` 是已部署／已选版本，`transaction` 记录最近事务；它们与菜单下载缓存分开。重复安装或更新不会覆盖最初恢复资料。接入地址及规则备份仅保存在 VPS 本地，请勿上传。

停止／卸载需要确认，先让原上游承担系统解析并验证，再停止服务、取消自启和恢复原解析管理方式；这样原 SmartDNS 服务也能重新取得监听端口。任一步失败都会尝试回滚，不显示成功。卸载保留恢复资料、候选和历史版本，界面显示位置；重新安装建立普通模式，不自动启用保存的 1stream 候选。中断卸载后重新进入管理器会在原 DNS 可用时继续清理已核对归属的本工具文件。接管前先核对相关设置；若其他工具修改了 NSS 等配置，拒绝操作并保留其修改。部分变更失败时按事务快照回退本工具造成的变化，遇到外部修改冲突则保留恢复记录，不覆盖或假报成功。不要将菜单 `2` 的手动恢复命令用于新管理器。

工具不修改或重启 SOGA，也无法完整扫描所有应用的 DNS 设置。直接指向本机 SmartDNS 的应用在服务停止后可能无法解析；SOGA／应用自身缓存及既有连接可能延后反映切换。SmartDNS 的内存和持久化缓存关闭，避免旧答案干扰验证；运行数据仅写本工具的运行目录，候选测试使用私有临时目录。DNS 检查通过不代表实际账号登录或播放解锁成功；主机重启后的恢复及不同 DNS 管理器适配仍需在对应环境验证。

## Windows

使用 Windows PowerShell 5.1 或 PowerShell 7。首次安装或从旧版迁移，在 PowerShell 窗口中执行：

```powershell
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/GenkiBob/vps-scripts/main/windows/start.ps1' -OutFile "$env:TEMP\vps-start.ps1" -ErrorAction Stop; if ($?) { powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\vps-start.ps1" }
```

安装后直接使用本地入口：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\VpsScripts\start.ps1"
```

菜单中输入 `u` 检查并更新；也可以运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\VpsScripts\start.ps1" -Update
```

已下载完整项目时，在项目目录运行本地源码：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\windows\main.ps1
```

Windows 菜单仅显示 Windows 项目，功能首次选择时下载并保存在 `%LOCALAPPDATA%\VpsScripts`，之后复用本地文件；执行结束返回菜单，输入 `0` 退出。界面显示保存路径和版本；执行策略参数仅对本次进程生效。

两平台的更新均先完整下载和验证，再切换版本；失败时保留旧版。更新只替换脚本，不自动执行配置操作。旧版本目录保留，不会因为重复启动而新增副本；密钥、服务配置及运维备份由各功能独立保存。

“配置 SSH 登录密钥”需要 Windows OpenSSH 客户端（ssh、ssh-keygen、ssh-keyscan、ssh-add），用于配置 Windows 到 Linux VPS 的登录。请使用日常 SSH 账号运行；目标地址、别名、账号等按提示输入，服务器端操作通过已有可信终端或控制台完成。脚本保留已有配置并备份修改，密钥保存在当前用户的 `.ssh` 中；启动 ssh-agent 服务时可能出现管理员确认。
