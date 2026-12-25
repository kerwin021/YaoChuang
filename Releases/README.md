# 遥窗维护与发布

每项改动从最新的 `main` 拉出短期分支，完成后通过 Pull Request 合并。提交前根据改动运行[本地检查](../CONTRIBUTING.md#本地开发)。GitHub 会编译 macOS 应用并运行连接、视频和更新保护测试。

## 版本准备

1. 在 [Info.plist](../Resources/Info.plist) 更新 `CFBundleShortVersionString`（如 `2.10.1`），同时递增整数 `CFBundleVersion`。Sparkle 用后者判断是否有更新。补丁递增末位，新增功能递增中间一位，重大不兼容变化递增首位。
2. 新增 `Releases/版本号.md`。以 `- ` 开头的行会显示在应用的更新提示中。完整文档用于 GitHub 发布页，需注明首次安装方法和该版本的 Apple 签名、公证状态。
3. 合并后检查 GitHub 的 macOS 测试结果。在维护者 Mac 上检出该提交，确保工作目录干净。请勿提前创建版本标签。

## 一条命令发布

在维护者的 Mac 上使用已经登录 GitHub 并具备仓库发布权限的 GitHub CLI。项目根目录执行以下命令。

```sh
./Scripts/release.py --publish
```

不带 `--publish` 时，脚本只在本机签名和验证，产物位于 `dist/releases/版本号/`。如只需测试打包，运行 `./Scripts/package.sh`，无需维护者密钥。

发布脚本从 Git 提交创建临时目录，构建 Apple 芯片和 Intel 通用应用，运行本机连接及 RDP 回环检查，打包并验证 DMG、ZIP，生成校验文件。脚本调用 Sparkle 签署 ZIP、DMG 和更新清单，并核对签名公钥与应用配置。发布前检查远端主分支、版本号、构建号与已有标签。附件先上传至 GitHub 草稿，核对每个附件的 SHA-256 后才转为公开的最新版本。

- 客户端固定读取 [最新正式版的 appcast.xml](https://github.com/kerwin021/YaoChuang/releases/latest/download/appcast.xml)，清单指向该版本的 ZIP。保持清单原始字节和附件名不变。不要将缺少更新清单的版本设为 Latest。
- GitHub 的 [Package macOS](../.github/workflows/package.yml) 在推送版本标签时运行，也可手动触发。它生成保留 7 天的测试产物，只有仓库读取权限。正式更新由维护者本机签署，私钥无需交给 GitHub。
- 草稿上传中断时，先检查已有草稿、提交号和附件。确认没有公开版本或已创建的同名标签后，可清理本次失败的草稿再重试。已发布版本遇到问题时，用更高的构建号发布修复，保留原标签和内容。

## 签名与公证

Sparkle 签名账户为 `app.yaochuang.desktop.releases`，私钥由维护者 Mac 的登录钥匙串保存。请通过 [Sparkle 官方工具](https://sparkle-project.org/documentation/) 安全备份该密钥，避免丢失后旧客户端无法自动更新。私钥和导出文件不得放入项目目录或上传到 GitHub。发布时只使用本机密钥对应的公钥，任何密钥轮换都需单独规划。

默认构建使用本地临时签名。若已配置 Developer ID Application 和 notarytool 钥匙串配置，在运行打包或发布命令时同时提供环境变量 `YC_DEVELOPER_ID` 和 `YC_NOTARY_PROFILE`。脚本会签署嵌套组件、应用和 DMG，并向 Apple 提交公证和装订票据。请勿把 Apple 账号密码写入脚本。

## 发布后核对

- 从最新发布页下载 DMG 和 ZIP，使用 `shasum -a 256 -c SHA256SUMS` 核对二者，确认磁盘映像可打开，应用和 RDP 助手均包含两种架构。
- 从此前已集成 Sparkle 的版本检查更新，确认提示、下载及验签正常。最新版不应重复提示。远程连接、共享和登录期间不应重启。
- 在获授权的 Mac 上验证升级后可重新打开、历史记录保留和屏幕共享权限。登录密码仅保存在进程内存，重启后需要重新输入。
