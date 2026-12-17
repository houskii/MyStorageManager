# MyStorageManager

本机磁盘扫描与清理工具（macOS 14+，Swift）。同一套引擎提供 SwiftUI App 和 `msm` 命令行。

在 LumaSweeper 的基础上，补了四件事：

- **按版本保留**：同一目录下的多个版本（konan、Gradle、SDK、IDE 等），按"最新 N 个 / 最近 D 天用过 / 被本机仓库引用"三条规则决定留哪些，而不是整个文件夹一起清掉
- **快照与历史对照**：每次扫描存一份快照，每次清理实测清理前后的大小。快照记下没有权限被跳过的目录，差异计算会把这部分从父目录里扣掉。可以回答"这次比上次多了多少""多出来的在哪""这里以前清过没有，清完是不是又长回来了"
- **git 资产盘点**：按远端 → clone → worktree 三层聚合，显示大小、未推送提交、未提交修改和最近活动时间；支持安全地移除 worktree、删除仓库、或用 depth=1 重新 clone 来瘦身（会先备份未跟踪文件）
- **按文件夹清理**：同一规则在一个目录下的候选合成一项，整目录或只清旧的都只执行一次；清理后直接用删除结果更新缓存，不再重新扫描
- **缓存 + FSEvents 增量扫描**：首次全量扫描之后，增量刷新通常不到一秒；打开任何目录都直接读缓存

设计细节和实测数据见 [docs/DESIGN.md](docs/DESIGN.md)。

## 构建

```sh
make test          # 单元测试 + 集成测试（只用临时目录，git 测试使用本地 bare 仓库）
make app           # 生成 dist/MyStorageManager.app，msm 在 Contents/Resources/bin/msm
make install-cli   # 把 msm 链接到 ~/.local/bin
```

默认使用 ad-hoc 签名，每次重新构建后，"完全磁盘访问"授权都要重新给一次。如果要固定授权，设置 `MSM_SIGN_IDENTITY` 为本机的签名身份。

## 命令行

```sh
msm scan                      # 扫描整个磁盘（/）：首次全量，之后增量
msm ls ~/.gradle/caches       # 浏览缓存：大小、占父目录比例、最近修改
msm report --rules            # 和上次对比：增长来源、清理过又长回来的、建议
msm report --days 7           # 和 7 天前的快照对比

msm rules                     # 评估所有规则，版本类规则会给出每个版本的保留/清理理由
msm rules --id kotlin.konan-prebuilt
msm rules set kotlin.konan-prebuilt keepLatest=3 keepWithinDays=14
msm clean --rule node.npx-stale --dry-run
msm clean --rule node.npx-stale --delete

msm git                       # git 资产盘点（结果会缓存，--refresh 重新盘点）
msm git preview slim ~/code/xxx
msm git run remove ~/wailmer/workspaces/xxx/yyy

msm history                   # 清理记录
msm history 12                # 某次清理的逐项明细，以及清理前后快照的对照
msm import-luma               # 导入 LumaSweeper 的历史清理记录

msm ai ~/.gradle/caches       # 让 AI 判断这个路径能不能删（需要先在设置里配置后端）
msm ai ~/.gradle/caches --prompt   # 只打印将发送的提示词，不调用后端
msm ai --list                 # 已保存的分析结果
```

所有命令都支持 `--json`。破坏性命令执行前会要求确认，非交互环境下需要显式加 `--yes`。

## AI 分析

AI 分析是可选能力，不会自动运行；只有你点「测试」或在磁盘页/清理页触发分析时，才会把下面列出的信息发给配置的后端。

- **常驻 dsh（ACP，默认）**：App 启动时在后台拉起一个 `dsh --profile acp`，所有分析复用它。协议是 Agent Client Protocol：stdin/stdout 上每行一个 JSON-RPC 2.0 消息，先 `initialize` 握手，之后每次分析依次 `session/new`、`session/set_config_option`（设置模型）、`session/prompt`、`session/close`。每次分析都在同一个进程里新开一个会话，会话之间不共享上下文。启动加握手约 1.2 秒，之后每次提问通常 1~3 秒。dsh 反过来发起的工具权限请求一律拒绝，因此它只能回答问题，不能读文件或执行命令。stderr 追加写到数据目录的 `dsh-acp.log`；进程意外退出时下一次分析会自动重启。
- **一次性命令行**：通过 `dsh --profile headless --permission-mode read-only --approval-policy never -` 调用，提示词从 stdin 传入、回答从 stdout 读出。每次启动约 1~2 分钟，适合不需要常驻进程的场景。
- **OpenAI 兼容接口**：`POST {baseURL}/chat/completions`，可以填 `model`、`apiKey`，或让 `apiKey` 留空并从 `MAGPIE_GATEWAY_KEY` 环境变量取。

发给模型的内容包括：路径、大小、文件/目录数、修改与创建时间、最近 12 次快照的大小、两层子目录（每层前 10 且占目标 ≥5%）、覆盖该路径的清理规则、相关 git 仓库状态、最近清理记录和受保护原因。模型的回复会解析成 `forbid / keep / review / delete` 四种结论，保存在 `ai-analyses.json`，按路径只保留最新一条。App 的磁盘页检查器、清理页都会用到这些结论；CLI 用 `msm ai <路径>` 查看或生成，命令结束前会关闭它启动的常驻 dsh。

## 数据

默认放在 `~/Library/Application Support/MyStorageManager/`：

- `msm.sqlite`：目录树缓存、扫描快照、清理记录
- `config.json`：扫描根、跳过/保护路径、删除方式、规则参数覆盖、自定义规则
- `git-inventory.json`：git 盘点结果
- `ai-analyses.json`：AI 分析结果（按路径只保留最新一条）
- `ai-work/`：AI 后端的工作目录（保持为空）
- `dsh-acp.log`：常驻 dsh 的 stderr 和客户端排错日志
- `runs/`：每次清理的 JSON 清单
- `git-backups/`：删除或瘦身仓库前打包的未跟踪文件

设置环境变量 `MSM_HOME` 可以换一个数据目录。`MSM_DEBUG=1` 时会把读取很慢的目录打印到 stderr。

## 界面

窗口顶部是「磁盘 / 快照对比 / Git 仓库 / 历史 / 设置」五个分段标签，右侧显示可用空间；没有左侧栏。磁盘页从上到下是：

1. 路径行：后退、前进、逐层面包屑（可点）、上一级、刷新此目录。⌘[、⌘]、⌘↑ 同样可用。
2. 固定 64 高的状态区：空闲、扫描、清理、完成共用一条进度条。空闲时可以切换“较上次”的基准（上一次扫描 / 1 天前 / 7 天前）。
3. 组成条与图例、可清理栏（按文件夹统计）、仓库信息条。
4. 目录表：名称后面跟 git 标签，列为大小、占当前目录、较上次、结论；Finder 式多选（单击、⌘ 单击、⇧ 单击、⌘A、方向键、Esc、回车和双击）。右侧是固定 340 宽的检查器，结论优先，AI 依据默认折叠。

快照对比页选两份快照，用五个数字块看卷已用空间、扫描总量、变大、减少和未授权跳过；可以按目录或按变化来源看，支持阈值、筛选、搜索和排序。Git 页按远端分组，卡片默认收起，展开后按 clone 看 `.git`、主工作区和 worktree，并提供瘦身、删除、移除和清理失效登记。

清理面板按文件夹分组列出「规则建议 · 安全」「AI 建议删除」「规则建议 · 需确认」「自定义清理项」和官方清理命令，每组可三态勾选；每个文件夹可以选择只清旧的或整个删除。确认后逐文件夹执行，进度按字节和文件 + 目录数显示，结束后不再扫描，直接用删除结果更新缓存。
