import Foundation
import MSMCore

enum Help {
    static let commands: [(String, String)] = [
        ("scan", "扫描指定路径，默认使用配置的扫描根。首次全量，之后增量。"),
        ("ls", "列出最近快照的直属项，默认占比严格大于 1%，按大小取前 10。"),
        ("diff", "对比同一扫描根最近两份快照，默认两层，按变化绝对值取前 10。"),
        ("sessions", "按时间倒序列出快照编号和扫描范围。"),
        ("history", "显示最近一次已结束清理的明细，默认按实测移除量取前 50。"),
        ("habits", "按目录统计成功清理次数和实测移除量，同一批次只计一次。"),
        ("advise", "只读分析磁盘和清理习惯，默认路径 /。"),
        ("ai", "分析单个路径或查看已保存的分析。"),
        ("autopilot", "按偏好巡检。仅 --scan 会扫描，不执行清理。"),
        ("report", "查看空间变化、增长来源和清理建议。"),
        ("rules", "评估规则或用 set 修改指定规则。"),
        ("clean", "按规则或指定路径清理。建议先用 --dry-run 查看计划。"),
        ("import-luma", "导入 LumaSweeper 清理记录，跳过已导入项。"),
        ("git", "按远端盘点仓库，预览或执行仓库操作。")
    ]

    static func usage(_ words: [String]) throws -> String {
        guard let name = words.first else {
            let list = commands.map { "  " + Out.pad($0.0, 14) + $0.1 }.joined(separator: "\n")
            return """
            MyStorageManager 0.2 · msm <命令> [参数] [--json]
            \(list)

            msm <命令> --help 或 -h 查看参数。MSM_HOME 可指定数据目录。
            0.2 默认读取历史快照。旧版缓存浏览用 msm ls --live，批次列表用 msm history --list。
            """
        }
        guard let summary = commands.first(where: { $0.0 == name })?.1 else {
            throw SnapshotQueryError.invalid("未知命令：\(name)，请用 msm --help 查看命令列表")
        }
        let common = "通用选项  --json 输出 JSON，-h 或 --help 显示帮助。"
        if words.starts(with: ["rules","set"]) {
            return """
            更新单条规则，未指定的字段保持原值。不会发起清理。
              msm rules set <规则ID> <键=值> ...
              enabled=true|false         启用或停用
              keepLatest=N               至少保留最近 N 个版本
              keepWithinDays=N           保留最近 N 天使用过的版本
              keepReferenced=true|false  保留项目仍引用的版本
              olderThanDays=N            只考虑超过 N 天的候选
            示例  msm rules set node.npx-stale olderThanDays=30 enabled=false
            \(common)
            """
        }
        if name == "git", words.count > 1, ["preview","run"].contains(words[1]) {
            let execute = words[1] == "run"
            let actions = [("prune", "清理已失效的工作区登记"), ("remove", "移除指定工作区"),
                           ("delete", "删除本地克隆"), ("slim", "精简本地仓库")]
            let selected = actions.filter { words.count < 3 || words[2] == $0.0 }
            guard !selected.isEmpty else { throw SnapshotQueryError.invalid("未知操作，请用 msm git --help") }
            let verb = selected.map { $0.0 }.joined(separator: "|")
            let intro = execute ? "执行前重新检查仓库，有阻塞项时停止。" : "查看步骤、风险和备份清单，不执行清理。"
            let flags = execute ? " [--yes] [--delete | --trash]" : ""
            let lines = selected.map { "  " + Out.pad($0.0, 9) + $0.1 }
            let note = execute ? ["--yes 跳过确认，--delete 直接删除，--trash 移入废纸篓。"] : []
            return ([intro, "  msm git \(words[1]) \(verb) <路径>\(flags)"] + lines + note +
                    ["预览示例  msm git preview \(selected[0].0) ~/code/project", common]).joined(separator: "\n")
        }
        let times = "路径默认当前工作目录。时间点可用快照 ID 或带时区的 ISO 8601 时间，按时间取该时刻或之前最近的一份。"
        let syntax: String
        switch name {
        case "ls":
            syntax = """
            [路径] [--at 时间点] [--type file|dir] [--sort size|share|name] [--asc]
                   [--all | --top N --min-share 百分数]
              msm ls --live [路径] [--top N]  浏览旧版缓存，默认主目录和前 30 个目录。
            \(times)
            --min-share 范围 0 到 100。--all 取消条数和占比限制，只显示快照收录项。
            """
        case "diff":
            syntax = """
            [路径] [--from 时间点] [--to 时间点] [--type file|dir] [--change up|down]
                     [--sort abs|delta|after|name] [--asc] [--all | --top N --depth N]
            \(times)
            直属项为第 1 层。--all 取消条数和层级限制。覆盖不足时不把缺失项当作零。
            """
        case "history":
            syntax = """
            [清理ID | --runs all] [--type file|dir] [--sort removed|name] [--asc] [--all | --top N]
              msm history --list [--limit N]  列出旧版批次摘要，默认 50 批。
            --all 仅解除条数限制。移入废纸篓的大小不等于卷释放空间。
            """
        case "habits": syntax = "[--sort count|removed|recent] [--asc]\n统计全部已结束批次，单文件归入直属父目录，缺少实测的记录不计入。"
        case "advise": syntax = "[路径] [--prompt]\n--prompt 预览指令。--json 返回建议和引用。"
        case "scan": syntax = "[路径 ...] [--full]\n--full 强制全量扫描。"
        case "sessions": syntax = "[--root 路径] [--limit N]\n默认返回最近 30 份。"
        case "autopilot": syntax = "[--root 路径] [--scan]"
        case "report": syntax = "[--root 路径] [--from 快照ID | --days N] [--rules]\n--rules 额外评估清理规则。"
        case "rules":
            syntax = """
            [--id 规则 | --all]
              msm rules set <规则> [keepLatest=3] [keepWithinDays=7] [keepReferenced=false] [olderThanDays=14] [enabled=false]
            """
        case "clean":
            syntax = """
            [--rule 规则 ...] [--path 路径 ...] [--dry-run] [--yes] [--delete | --trash]
            至少指定一个 --rule 或 --path，可重复。--delete 直接删除，--trash 移入废纸篓，--yes 跳过确认。
            """
        case "import-luma": syntax = "[文件]\n默认使用 LumaSweeper 的 clean-records.json。"
        case "ai": syntax = "<路径> [--prompt]\n  msm ai --list\n--prompt 仅预览提示词，--list 列出已保存结果。"
        default:
            syntax = """
            [--refresh] [--all]
              msm git preview <prune|remove|delete|slim> <路径>
              msm git run <prune|remove|delete|slim> <路径> [--yes] [--delete | --trash]
            --refresh 重新盘点，--all 显示全部远端。run 执行预览中的操作。
            """
        }
        let example: String
        switch name {
        case "ls": example = "ls ~/Downloads --type file --min-share 0.5 --top 20"
        case "diff": example = "diff / --from 13 --to 14 --depth 3 --sort delta --change up"
        case "history": example = "history --runs all --type dir --top 20"
        case "habits": example = "habits --sort removed --json"
        case "advise": example = "advise / --prompt"
        case "scan": example = "scan ~/Projects"
        case "sessions": example = "sessions --root / --limit 10"
        case "autopilot": example = "autopilot --root / --json"
        case "report": example = "report --days 7"
        case "rules": example = "rules --id node.npx-stale"
        case "clean": example = "clean --rule node.npx-stale --dry-run"
        case "import-luma": example = "import-luma ~/Downloads/clean-records.json"
        case "ai": example = "ai ~/Library/Caches --prompt"
        default: example = "git preview slim ~/code/project"
        }
        return "\(summary)\n  msm \(name) \(syntax)\n示例  msm \(example)\n\(common)"
    }
}
