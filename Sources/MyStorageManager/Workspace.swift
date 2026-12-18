import MSMCore
import SwiftUI

enum WorkspaceStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.65, green: 0.62, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.34, green: 0.29, blue: 0.92, alpha: 1)
    })
    static let paper = Color(nsColor: .textBackgroundColor)
    static let canvas = Color(nsColor: .windowBackgroundColor)
}

struct WorkspaceHeader<Actions: View>: View {
    var page: Page
    var actions: Actions
    init(_ page: Page, @ViewBuilder _ actions: () -> Actions) {
        self.page = page
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: page.symbol).font(.title2)
                .frame(width: 36, height: 36).foregroundStyle(WorkspaceStyle.accent)
                .background(WorkspaceStyle.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            Text(page.title).font(.title.bold())
            Spacer()
            actions.controlSize(.large)
        }.padding(.horizontal, 24).frame(height: 74)
            .background(WorkspaceStyle.paper)
        Divider()
    }
}

struct WorkspaceCard<Content: View>: View {
    var title: String
    var content: Content
    init(_ title: String, @ViewBuilder _ content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !title.isEmpty { Text(title).font(.title3.bold()) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(20)
        .background(WorkspaceStyle.paper, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(.quaternary))
    }
}

struct WorkspaceSidebar: View {
    @Environment(AppModel.self) private var model
    private let accent = WorkspaceStyle.accent
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Dev" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "square.3.layers.3d").font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.linearGradient(colors: [.purple, .blue], startPoint: .top, endPoint: .bottom))
                Text("MyStorageManager").font(.system(size: 14, weight: .bold)).tracking(-0.35)
            }.frame(height: 64).padding(.leading, 5)
            entry(.disk)
            entry(.git)
            entry(.history)
            group("我的空间")
            entry(.profiles, detail: model.config.developerProfiles.isEmpty ? "未配置" : "")
            entry(.cleanup, count: model.manualCleanupQueue.count)
            entry(.watch, count: model.watched.count)
            group("工具")
            entry(.cli)
            entry(.storage, count: model.sessions.count)
            Spacer(minLength: 6)
            VStack(alignment: .leading, spacing: 10) {
                Button { model.navigate(page: .agent) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").font(.title2.bold())
                            .foregroundStyle(.white).frame(width: 34, height: 34)
                            .background(.linearGradient(colors: [.purple, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                            .shadow(color: accent.opacity(0.32), radius: 5, y: 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("巡检 Agent").font(.headline)
                            Text(model.patrolBusy ? "分析中…" : "整盘分析").font(.caption).foregroundStyle(accent)
                        }
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Text(model.config.patrol.scheduleLabel).font(.caption).foregroundStyle(.secondary)
                Button { model.navigate(page: .patrol) } label: {
                    Label("自定义巡检", systemImage: Page.patrol.symbol)
                        .font(.callout.weight(.medium)).foregroundStyle(accent)
                        .frame(maxWidth: .infinity, minHeight: 29)
                        .background(WorkspaceStyle.paper, in: RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain)
            }.padding(12)
                .background(accent.opacity(0.065), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(accent.opacity([Page.agent,.patrol].contains(model.page) ? 0.6 : 0.15)))
                .padding(.bottom, 6)
            entry(.settings, detail: version)
        }
        .padding(.horizontal, 11).padding(.bottom, 10)
        .frame(width: 196)
        .background(accent.opacity(0.04))
    }

    private func group(_ title: String) -> some View {
        Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 12)
    }

    private func entry(_ page: Page, count: Int = 0, detail: String = "") -> some View {
        let active = model.page == page || (model.page == .diff && page == .disk)
        return Button {
            if page == .cleanup { model.openCleanup(scope: model.primaryRoot ?? "/") }
            else { model.navigate(page: page) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol).frame(width: 17).foregroundStyle(active ? accent : .secondary)
                Text(page.title).font(.system(size: 13, weight: active ? .semibold : .medium))
                Spacer(minLength: 0)
                Text(count > 0 ? "\(count)" : detail).font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 10).frame(height: 35).contentShape(Rectangle())
                .foregroundStyle(active ? accent : .primary)
                .background(active ? accent.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent.opacity(active ? 0.18 : 0)))
        }.buttonStyle(.plain)
    }
}
