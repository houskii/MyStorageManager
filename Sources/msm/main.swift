import Foundation
import MSMCore

var raw = Array(CommandLine.arguments.dropFirst())
if raw.first == "--json" { raw.removeFirst(); raw.append("--json") }

do {
    if raw.isEmpty || raw.first == "help" || raw.prefix(while: { $0 != "--" }).contains(where: { $0 == "-h" || $0 == "--help" }) {
        let words = raw.dropFirst(raw.first == "help" ? 1 : 0).prefix { !$0.hasPrefix("-") }
        print(try Help.usage(Array(words)))
        exit(0)
    }
    let command = raw[0]
    guard Help.commands.contains(where: { $0.0 == command }) else {
        throw SnapshotQueryError.invalid("未知命令：\(command)，请用 msm --help 查看命令列表")
    }
    let arguments = Arguments(raw)
    let live = command == "ls" && raw.prefix(while: { $0 != "--" }).contains("--live")
    let list = command == "history" && arguments.has("--list")
    if !live && !list && ["ls", "diff", "history", "habits"].contains(command) {
        let engine = try Engine()
        print(try SnapshotCLI.run(raw, engine: engine))
        exit(0)
    }
    if command != "advise" { try arguments.validate(command) }
    let engine = try Engine()
    let cli = Commands(engine: engine, args: arguments)
    switch command {
    case "advise": print(try DiskAdvice.run(raw, engine: engine))
    case "scan": try cli.scan()
    case "ls": try cli.liveListing()
    case "sessions": try cli.sessions()
    case "autopilot":
        let root = arguments.value("--root") ?? engine.config.scanRoots.first ?? "/"
        if arguments.has("--scan") { _ = try engine.scanner.scan(path: root, forceFull: false) { _ in } }
        let report = try engine.reports.report(root: root)
        let patrol = try DiskPatrol(engine: engine, report: report, preferences: engine.config.patrol)
        if arguments.json { try Out.json(patrol) }
        else {
            Out.line("可用 " + Format.bytes(patrol.session.volumeFree))
            for item in patrol.findings { Out.line([item.reason, Format.bytes(item.bytes), PathUtil.display(item.path)].joined(separator: "  ")) }
        }
    case "report": try cli.report()
    case "rules": try cli.rules()
    case "clean": try cli.clean()
    case "history": try cli.historyList()
    case "git": try cli.git()
    case "import-luma": try cli.importLuma()
    case "ai": try cli.ai()
    default: throw SnapshotQueryError.invalid("未知命令：\(command)")
    }
} catch let error as SnapshotQueryError {
    if case .missingBaseline(_, let output) = error { print(output) }
    Out.error("错误：\(error)")
    exit(error.exitCode)
} catch {
    Out.clearStatus()
    Out.error("错误：\(error)")
    exit(1)
}
