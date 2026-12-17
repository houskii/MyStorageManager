import Foundation
import MSMCore

let usage = """
msm —— 本地磁盘扫描与清理（MyStorageManager 命令行）

扫描与浏览
  msm scan [路径] [--full]            扫描（首次全量，之后用 FSEvents 增量）；默认扫描整个磁盘（/）
  msm ls [路径] [--top N]             浏览缓存的目录树：大小、占父目录比例
  msm sessions [--root 路径]          历次扫描快照

对比与建议
  msm report [--root 路径] [--from 快照ID | --days N] [--rules]
                                      与上次（或 N 天前）对比：增长来自哪里、之前是否清理过、清理建议
清理
  msm rules [--id 规则] [--all]       评估清理规则（版本保留规则会列出每个版本的保留/清理理由）
  msm rules set <规则> keepLatest=3 keepWithinDays=7 keepReferenced=false olderThanDays=14 enabled=false
  msm clean --rule <规则>... [--path 路径...] [--dry-run] [--yes] [--delete|--trash]
  msm history [记录ID]                清理记录（清理前后实测大小、卷可用空间变化）
  msm import-luma [文件]              导入 LumaSweeper 的清理记录

AI 分析
  msm ai <路径> [--prompt] [--json]   让配置的 AI 判断这个路径能不能删；--prompt 只打印将发送的提示词
  msm ai --list                       已保存的分析结果

Git 仓库
  msm git [--refresh] [--all]         按远端聚合的仓库 / clone / worktree 盘点
  msm git preview <prune|remove|delete|slim> <路径>
  msm git run <prune|remove|delete|slim> <路径> [--yes] [--delete|--trash]

通用：--json 输出 JSON；MSM_HOME 环境变量可改数据目录（默认 ~/Library/Application Support/MyStorageManager）
"""

let arguments = Arguments(Array(CommandLine.arguments.dropFirst()))
guard let command = arguments.positional.first, command != "help" else {
    print(usage)
    exit(0)
}

do {
    let engine = try Engine()
    let cli = Commands(engine: engine, args: arguments)
    switch command {
    case "scan": try cli.scan()
    case "ls": try cli.ls()
    case "sessions": try cli.sessions()
    case "report": try cli.report()
    case "rules": try cli.rules()
    case "clean": try cli.clean()
    case "history": try cli.history()
    case "git": try cli.git()
    case "import-luma": try cli.importLuma()
    case "ai": try cli.ai()
    default:
        Out.error("未知命令：\(command)\n")
        print(usage)
        exit(2)
    }
} catch {
    Out.clearStatus()
    Out.error("错误：\(error)")
    exit(1)
}
