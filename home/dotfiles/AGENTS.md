# 环境配置流程

## 工具与包管理

- 不使用 Homebrew。CLI 工具统一用 mise 管理（`mise use -g <tool>@latest`），工具清单以已追踪的 `~/.config/mise/config.toml` 为准。
- GUI 应用手动下载安装到 `/Applications`，并存档到 `~/dotfiles/apps.md`（名称、一句话描述、下载页）；更新走应用内置机制。应用清单以 `apps.md` 为准，不在此重复。
- 查 GUI 应用元数据可用 Homebrew cask API：`https://formulae.brew.sh/api/cask/<token>.json`（取 version/url/sha256）。安装流程：下载 → 校验 SHA-256 → `ditto` 复制到 `/Applications` → `codesign --verify --deep --strict` 验证。
- 腾讯 CDN（`qqdl.gtimg.cn`）的 QQ 安装包直链会返回 403，需先从官网 `pcConfig.json` 取 `downloadUrl`，再向 `https://im.qq.com/http2rpc/gotrpc/noauth/trpc.qqntv2.urlsign.UrlSign/GetSign` POST `{"url":"<直链>"}`（请求头 `x-oidb: {"uint32_command":"0x9b8e","uint32_service_type":1}`）换取带 `sign` 和 `t` 的签名地址。
- 从交互式 shell 启动的 omp 及其子 shell 会继承 mise 激活后的 PATH，可直接调用受管命令；仅在未继承该 PATH 的非交互环境（cron、launchd、`env -i`，或目录局部的 mise 配置未激活）才需用 `mise exec -- <cmd>`（最小 PATH 下 mise 在 `~/.local/bin/mise`）。交互式 zsh/fish 分别通过 `~/.zshrc`、`~/.config/fish/config.fish` 激活 mise。
- mise 官方安装脚本若因 shell 的 `debug` 内置命令冲突失败，改从 GitHub Release 下载 tarball 并用 `SHASUMS256.txt` 校验。

## 点文件与历史

- 用 `mise dot track <path>` 原地追踪；追踪清单以 `mise dot paths` 为准。
- watcher 服务声明在 mise 全局配置（`[bootstrap.services.mise-history]`，`builtin = "history-watch"`），用 `mise bootstrap services apply` 安装/重启；`mise dot status` 检查自动捕获。
- origin 连接到 `kidonng/dotfiles` 的 `main` 分支，`sync` 模式；连接信息在 `~/.config/mise/config.local.toml`（本机文件，不追踪）。
- 含凭据/密码的文件不追踪（例如 ClashMac 的 `work/nodes.yaml`）。
- 已有无关历史的远端仓库：先确认备份分支，再用本地 history repo 强推覆盖目标分支，然后 `mise dot origin set <url> --branch <branch> --sync sync`。
- 修改追踪文件后 watcher 自动保存；同步/冲突用 `mise dot sync` / `mise dot pull` / `mise dot status`。

## 工具配置流程

- Xcode：用 mise 的 `xcodes` 安装（`xcodes install --latest --select --experimental-unxip`）；`--select` 失败时手动 `sudo xcode-select --switch /Applications/Xcode-<ver>.app` 和 `sudo xcodebuild -license accept`，再用 `xcode-select -p`、`xcodebuild -version` 验证。
- GitHub CLI：`gh auth login`（凭据存 keyring），`gh auth setup-git` 写入 Git credential helper；git/ghq 配置写入已追踪的 `~/.gitconfig`。
- ghq：用 mise 管理，仓库根目录与用户配置见 `~/.gitconfig`；用 `ghq get` / `ghq list` 管理 Git 仓库。
- 1Password CLI：用 mise 管理（`op`），通过桌面 App 集成登录；`op signin` 幂等无输出；`op whoami` 可能误报未登录，以 `op vault list` / `op item list` 为准；含密文件不写入 dotfiles。
- ClashMac：CLI 为 `/usr/local/bin/clashmac`（别名 `cm`）。默认 profile 已追踪；节点放独立 file provider 文件 `~/Library/Application Support/ClashMac/work/nodes.yaml` 和 `uda.yaml`（Mihomo 限制 file provider 必须位于 work 目录，profile 内分别用 `path: ./nodes.yaml`、`path: ./uda.yaml` 引入），这些文件含密码不追踪。UDA 节点由 `~/dotfiles/clashmac-export-uda.sh` 从 1Password `op://Personal/Proxy - UDA/credential` 的 OOCv1 API Token 拉取并原子写入 `work/uda.yaml`（权限 600），之后用 `cm profile switch Default` 应用。改完 profile 同样用 `cm profile switch Default` 应用（`cm reload` 可能超时），用 `cm validate <profile>` 校验、`cm health-check` 验证节点。
- Safari 扩展（Surfingkeys、Refined GitHub）：仓库在 `~/dev/github.com/`，统一用 `~/dotfiles/safari-extensions/sign-safari-extensions.sh` 构建、用个人免费 Apple Team 重新签名并安装到 `~/Applications`。免费账号证书会过期，重跑该脚本即可续签。
- 免费签名要求 Xcode 已在 Settings → Apple Accounts 登录个人 Apple ID；Team ID 不在界面显示，从 `defaults read com.apple.dt.xcodebuild IDEProvisioningTeamByIdentifier` 读取（当前 `6A8TA8CD5V`）。Bundle ID 必须改成个人 Team 下唯一的 `com.kidonng.*`，否则与上游冲突；`xcodebuild` 用 `-allowProvisioningUpdates CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=<team>`。
- Surfingkeys 没有 lockfile，用 `bun install`（设 `PUPPETEER_SKIP_DOWNLOAD=1` 跳过浏览器下载），构建用 `browser=safari bun run build:prod`；Safari 入口 `src/content_scripts/safari.js` 被 `.gitignore` 忽略且仓库中缺失，需补成 `import { start } from './content.js'; start();`。Safari 还需要上游 PR #2492（`getExtensionOrigin` 返回值小写化）的补丁，该 PR 尚未合并，重拉仓库后用 `gh pr diff 2492 | git apply` 重新应用。
- `safari-web-extension-converter` 每次生成的工程会用模板覆盖 `SafariWebExtensionHandler.swift`，而 Surfingkeys 的剪贴板（`Clipboard.write` / `Clipboard.read`）和 `Settings.read` 依赖原生实现；真实处理器放在 `safari-extensions/SafariWebExtensionHandler.swift`，由签名脚本在每次转换后复制进去。Refined GitHub 自带 `safari/Refined GitHub.xcodeproj`，其 manifest 版本取 `git describe --tags --abbrev=0`（`package.json` 无 version）。
- Safari 只应看到一份扩展注册：安装后对 `~/Applications` 里的 app 执行 `lsregister -f` 并用 `pluginkit -a` 注册 appex，同时用 `pluginkit -r` / `lsregister -u` 注销构建产物路径并清理旧 build 目录，否则同 Bundle ID 的多个副本会在 Safari 设置里显示成重复条目。用 `pluginkit -m -v -D -p com.apple.Safari.web-extension` 检查是否残留。
- BetterTouchTool：CLI 是 `/Applications/BetterTouchTool.app/Contents/SharedSupport/bin/bttcli`，经 Unix socket `/tmp/com.hegenberg.BetterTouchTool.sock` 操作；需先启用 `defaults write com.hegenberg.BetterTouchTool BTTSocketServerEnabled -bool true` 并重启 BTT。预置 `Default` 存键盘快捷键、`mx_master_new` 存 MX Master 3S 鼠标；在仓库根目录运行 `btt/export.sh` 将全部预置导出到 `btt/`（含 general settings，自动等待异步写入并校验 JSON），恢复用 `bttcli import_preset path=<file>`。用 `bttcli update_trigger` 替换动作数组时须显式设置 `BTTOrder`（从 1 递增）。
- BTT 配置要点：Caps Lock 作为 Hyper Key 使用 BTT 特殊键码 `1004`（不是 macOS 键码 `57`），Hyper 修饰位 `1966080`；验证可看 UI 记录字段显示 `Caps Lock` 及 `hidutil property --get UserKeyMapping` 出现 `0x700000039` 映射。应用切换快捷键使用原生动作流：`431` IF JavaScript（判断 `BTTActiveAppBundleIdentifier`，JS 源码放在 `BTTScriptString`）+ `177` Show/Hide Specific Application + `333` ELSE + `49` Launch Application + `334` END IF；`49` 本身可原生切换并在目标 App 无窗口时 reopen，需 toggle（再按隐藏）才加 `177`，不要用 shell/sleep 补窗口。MX Master 的 Thumb Button 是 Button 6；当前启用的是由原 Gesture Button 改名并改绑 Button 6 的 Thumb 触发器，原 Thumb 触发器已禁用；Thumb 上滑为纯 Mission Control，左右切桌面 `BTTSpaceSwitchSpeed = -2`。
- BTT 原生 per-app 覆盖不用 IF：在预置 `BTTPresetContent` 里添加 app 组（`BTTAppBundleIdentifier`、`BTTAppName`、`BTTTriggers`），app 级 trigger 优先于全局。当前 `mx_master_new` 的 `com.google.antigravity`（Antigravity）组中 Button 3/4（`1003`/`1004`）各挂 `264` Send Keyboard Shortcut：Button 3 → ⌘[（`55,33`，后退）、Button 4 → ⌘]（`55,30`，前进）；全局 Button 3/4 保持 `77`/`78` Swipe Page Back/Forward。`bttcli` 没有直接添加 app 组的命令，BTT MCP 的 `create_new_btt_trigger_from_json(app_bundle_identifier)` 只导入 master 预置 `Default`；修改 `mx_master_new` 需导出预置 JSON 编辑（加 app 组与 trigger，带唯一 `BTTUUID`）后用 `bttcli import_preset path=... replaceExisting=true` 导入并确认 BTT 的 Import 弹窗。需要 MCP 时临时用 defaults 设 `BTTExternalMCPServerEnabled`/`BTTExternalMCPServerPort` 并重启 BTT，通过 `bttcli mcp --stdio` 连接，完成后恢复。导入会重写预置的 `BTTPresetUUID`，属正常现象。

## 证书自动化

- `~/dotfiles/renew-xuann-wang-cert.sh`：从 1Password 条目 `dolvj2z6q4lbssy4kvrrcghnty` 读取 Cloudflare API Token / Zone ID，用 mise 安装的 acme.sh（`http:acme.sh`，Let's Encrypt DNS-01）申请或续期 `xuann.wang` 证书，上传腾讯云 SSL 并部署到 CDN 域名 `xuann.wang|on`，成功后删除同 Alias 且未被任何 CDN 域名使用的旧证书；`--force` 可强制续期。不设定时任务，到期前手动执行。
- 脚本用 `tccli`（`pypi:tccli`，绑定独立 Python 3.11）操作腾讯云；证书及配置在 `~/.acme.sh/xuann.wang_ecc/`。腾讯云 `DeployCertificateInstance` 偶尔丢失响应但部署已生效，脚本以 CDN 配置实际生效的证书为准做轮询校验。
