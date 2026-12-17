import Sparkle
import SwiftUI

@MainActor
final class Updates {
    static let shared = Updates()
    private let controller: SPUStandardUpdaterController?

    private init() {
        // swift run 和隔离测试不能查询正式更新源或修改 Sparkle 偏好。
        guard ProcessInfo.processInfo.environment["MSM_HOME"] == nil,
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else {
            controller = nil
            return
        }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    var updater: SPUUpdater? { controller?.updater }

    func check() {
        guard updater?.canCheckForUpdates == true else { return }
        controller?.checkForUpdates(nil)
    }
}

struct UpdateSettings: View {
    @State private var canCheck = false
    @State private var lastCheck: Date?
    @State private var automatic = false

    var body: some View {
        Section("软件更新") {
            LabeledContent("MyStorageManager", value: version)
            if let updater = Updates.shared.updater {
                Toggle("每天自动检查", isOn: Binding(
                    get: { automatic },
                    set: { updater.automaticallyChecksForUpdates = $0 }
                ))
                .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { automatic = $0 }
                Text("安装前会提醒你，随应用安装的命令行和 Skill 将一起更新。")
                    .foregroundStyle(.secondary)
                HStack {
                    Text(lastCheck.map { "上次检查 " + $0.formatted() } ?? "尚未检查更新")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("检查更新…") { Updates.shared.check() }.disabled(!canCheck)
                }
                .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
                .onReceive(updater.publisher(for: \.lastUpdateCheckDate)) { lastCheck = $0 }
            } else {
                Text("当前为开发或隔离环境，已停用更新检查。").foregroundStyle(.secondary)
            }
        }
    }

    private var version: String {
        guard let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return "开发版" }
        return "v\(number) (\(build)) · macOS 14+"
    }
}
