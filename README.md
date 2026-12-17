# MyStorageManager

在 Mac 上查看哪个目录占空间、最近哪里增长最快、哪些缓存清过又长了回来。应用和 `msm` 命令行共用本地快照和清理记录。

## 安装与更新

适用于 Apple Silicon、macOS 14 及以上。[下载最新安装包](https://github.com/houskii/MyStorageManager/releases/latest) 或在终端运行

```bash
curl -fsSL https://github.com/houskii/MyStorageManager/releases/latest/download/install.sh | bash
```

脚本校验安装包后安装应用，创建 `~/.local/bin/msm` 和 `~/.agents/skills/msm/SKILL.md` 两个链接。默认安装到 `/Applications`，新装且目录不可写时使用 `~/Applications`。如果终端找不到命令，可直接用 `~/.local/bin/msm --help`。安装脚本不会覆盖已有的其他同名文件。

此版本使用固定的本地证书签名，未经 Apple 公证。首次从浏览器下载安装时 macOS 可能提示无法验证开发者。Sparkle 每天检查一次 GitHub Release，也可在「设置与更新」手动检查。更新索引和安装包均有独立签名，安装前需要确认。

## 第一次使用

1. 打开「磁盘空间」点「智能扫描」。首次读取目录，之后根据 macOS 的文件变化通知更新缓存。只想试用时可先在终端执行 `msm scan ~/Projects`。
2. 目录名、文件夹和箭头共用展开区域。点数值查看右侧详情，星标加入「我的关注」。有两次可比扫描后，开启「仅看变化」隐藏未变化分支。可以选择较上次、近 1、3、7、14、30 天，或在「快照对比」选起止快照。
3. 「占上级」是当前项占父目录的比例。变化列依次显示大小变化、相对上期的增长率、占整卷净变化的比例。例如整卷增加 10 GB，其中一个目录增加 3 GB，圆环旁会显示 30%。其他目录减少时，这个比例可能超过 100%。整卷净变化为零时显示横线。
4. 在「开发类型」选择客户端、Python、Node.js、AI 工具等，按实际检测到的路径逐项确认。新用户没有默认启用的规则，关注目录不会授予清理权限。打开「清理候选」后需主动勾选、预览、确认。清理记录会区分路径移除量和整卷空闲空间变化。

## 命令行

每个命令都支持 `--help`、`-h` 和 `msm help <命令>`。帮助可以在首次扫描前使用。嵌套操作也有单独说明，例如 `msm git preview slim --help` 和 `msm rules set --help`。

```sh
msm --help
msm scan /                       # 扫描根目录，之后再次执行可增量刷新
msm sessions --root /            # 查看快照 ID 和时间
msm ls                           # 当前目录，默认占比严格大于 1% 的前 10 项
msm ls ~/Downloads --type file --min-share 0.5 --top 20
msm diff /                       # 最近两份快照，两层，按变化绝对值降序
msm diff ~/Projects --from 13 --to 14 --depth 3 --sort delta --change up
msm history                      # 最近一次已完成清理的前 50 项
msm history --runs all --all --json
msm habits --sort removed
msm advise / --prompt            # 查看脱敏的整盘提示词，不联网
msm advise / --json              # 本地建议和引用
msm git --refresh                # 刷新 Git 盘点
msm rules --id node.npx-stale
msm clean --rule node.npx-stale --dry-run
```

`--all` 在 ls 中解除数量和占比限制，在 diff 中解除数量和深度限制，在 history 中解除数量限制。范围仅限快照实际收录的项目。时间支持快照 ID 和带时区的 ISO 8601 时间。0.2 起，旧版缓存浏览使用 `msm ls --live`，旧版清理批次列表使用 `msm history --list`。参见[查询约定和示例](prototype/CLI.md)。

## 快照和静默巡检

- 「扫描与快照」显示本次耗时、实际重读目录数、递归任务、快照、缓存、共享路径和日志占用。开销取决于变化范围。系统事件丢失时保留上次有效快照，下一次扫描执行分批校准并补查期间变更。
- 默认记录前两层至少 1 MB、深层至少 20 MB 的目录及至少 1 MB 的文件。在设置中可对选定目录完整索引小文件。改变范围会带来重建和额外存储成本。旧版快照不能补出历史文件数据。
- 最近 14 天全留，之后每天一份，180 天后每周一份，清理记录引用的快照额外保留。
- 在「自定义巡检」启用定时扫描，默认时间 03:00，默认要求接通电源且空闲两分钟。**应用需要处于运行状态**。不会主动唤醒电脑，当天错过计划时间后会在条件满足时补扫。定时任务不执行清理。

## 分析和隐私

整盘分析默认在本地运行。程序在同一份数据库视图中读取 `ls /`、`diff /`、`history` 和 `habits` 的结果。没有足够历史时会标出缺少的依据。外部模型默认关闭。点击发送或启用扫描后自动调用时，会向配置的后端发送编号、常见类别、空间和清理统计、你主动填写的偏好。可以先展开「分析依据」查看提示词。

单项分析 `msm ai <路径>` 使用更详细的目录元数据，可能包含真实路径、两层子项名称、规则、仓库状态和历史记录。可先用 `msm ai <路径> --prompt` 预览。后端可选 dsh ACP、自定义命令或 OpenAI 兼容接口。请选择自己信任的后端，不在偏好里填写密钥。

数据位于 `~/Library/Application Support/MyStorageManager/`，包含 SQLite、配置、Git 盘点和备份、清理清单、单项分析和诊断日志。可用 `MSM_HOME` 隔离测试数据。快照只记录元数据，不保存文件内容。

## 从源码构建

```sh
swift build
swift test
scripts/test_help.sh
make app
```

使用 Swift 6 工具链，首次构建由 SwiftPM 获取 Sparkle。应用输出到 `dist/MyStorageManager.app`。普通开发构建可用临时签名。正式发布需要匹配仓库公钥的 Sparkle 发布密钥和固定代码签名身份。后续版本使用 `scripts/release.py <版本> <构建号> --previous <上次签名索引> --notes <说明文件>` 生成 DMG、更新索引、安装脚本和校验清单。
