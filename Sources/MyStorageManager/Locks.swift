import AppKit
import MSMCore
import SwiftUI

extension AppModel {
    func isLocked(_ path: String) -> Bool {
        if ProtectedPaths.permanentLock(path) { return true }
        guard !config.protectedPaths.isEmpty else { return false }
        let key = path.lowercased()
        return config.protectedPaths.contains { PathUtil.isSameOrAncestor(PathUtil.normalize($0).lowercased(), of: key) }
    }

    func toggleLock(_ raw: String) {
        guard !lockBusy, !isCleaning else { toast = "请等待当前任务完成"; return }
        let path = PathUtil.normalize(raw)
        guard !ProtectedPaths.permanentLock(path) else { toast = "此目录永久保护，子项可单独管理"; return }
        if let existing = config.overlappingProtection(path), existing != path {
            toast = "请先在设置里查看已有保护项 " + PathUtil.display(existing)
            return
        }
        pendingLock = path
    }

    func changeProtection(_ path: String, unlock: Bool) {
        guard let engine, !lockBusy, !isCleaning, !ProtectedPaths.permanentLock(path), unlock == isLocked(path) else { return }
        lockBusy = true
        let store = FileProtection(paths: engine.paths)
        // 先把路径列入应用保护范围，异常退出后仍能找到解除入口。
        if !unlock {
            updateConfig { $0.protectedPaths.append(PathUtil.display(path)) }
            guard isLocked(path) else { lockBusy = false; return }
        }
        toast = unlock ? "正在解除保护…" : "正在添加保护锁…"
        Task {
            defer { lockBusy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if unlock {
                        if try store.isRegistered(path) { try store.unlock(path) }
                    } else {
                        try store.lock(path)
                    }
                }.value
                if unlock {
                    updateConfig { $0.protectedPaths.removeAll { PathUtil.normalize($0) == path } }
                    guard !isLocked(path) else { return }
                }
                toast = (unlock ? "已解除保护 " : "已锁定 ") + PathUtil.display(path)
            } catch {
                if !unlock && (try? store.isRegistered(path)) == false {
                    updateConfig { $0.protectedPaths.removeAll { PathUtil.normalize($0) == path } }
                }
                toast = error.localizedDescription
            }
            evaluateRules()
        }
    }
}

struct LockPrompt: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        let path = model.pendingLock ?? ""
        let unlock = model.isLocked(path)
        return content.confirmationDialog(unlock ? "解除保护？" : "锁定文件及其内容？",
            isPresented: Binding(get: { model.pendingLock != nil }, set: { if !$0 { model.pendingLock = nil } }),
            titleVisibility: .visible, presenting: model.pendingLock) { target in
                Button(unlock ? "解除保护" : "设为只读并锁定") { model.changeProtection(target, unlock: unlock) }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text(PathUtil.display(target) + "\n" + (unlock
                    ? "解除后，符合清理规则的项目可以再次加入清理任务。"
                    : "锁定后也不能写入、移动或改名。文件夹会连同里面的项目一起锁定，可能影响正在使用它的应用。"))
            }
    }
}

struct LockSettings: View {
    @State private var registered: Set<String>?
    @State private var expanded = false
    @Environment(AppModel.self) private var model
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(ProtectedPaths.permanent, id: \.self) { path in
                HStack {
                    Label(path == "/" ? "启动盘  /" : "个人目录  ~", systemImage: "lock.fill")
                    Spacer()
                    Text("永久 · 仅保护目录本身").font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(model.config.protectedPaths, id: \.self) { path in
                HStack {
                    Image(systemName: "lock.fill").foregroundStyle(WorkspaceStyle.accent)
                    Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    if let registered, !registered.contains(path) {
                        Text("仅应用内保护").foregroundStyle(.secondary).font(.caption)
                    }
                    Button("解除") { model.toggleLock(path) }
                }
            }
            Button("添加文件或文件夹…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                if panel.runModal() == .OK, let url = panel.url { model.toggleLock(url.path) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("保护锁")
                    Spacer()
                    if model.lockBusy { ProgressView().controlSize(.small) }
                    Text("2 项永久保护 · \(model.config.protectedPaths.count) 项自定义").foregroundStyle(.secondary)
                }
                Text("启动盘和个人目录仅保护自身。手动加锁会同时锁定里面的内容，阻止修改和删除。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(model.isCleaning || model.lockBusy)
        .task(id: expanded && !model.lockBusy) {
            guard expanded, !model.lockBusy, let engine = model.engine else { return }
            let paths = model.config.protectedPaths
            let value = await Task.detached(priority: .utility) {
                let store = FileProtection(paths: engine.paths)
                guard let roots = try? store.registeredPaths() else { return Set<String>() }
                return Set(paths.filter { path in
                    let normalized = PathUtil.normalize(path)
                    return roots.contains(normalized) || roots.contains(FileStat.realPath(normalized) ?? normalized)
                })
            }.value
            if !Task.isCancelled { registered = value }
        }
    }
}
