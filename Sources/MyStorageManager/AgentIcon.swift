import AppKit
import MSMCore
import SwiftUI

/// 仅用于展示，桌面应用是否存在与 CLI 是否可用无关。
struct AgentIcon: View {
    let kind: AgentKind

    private static let native: [AgentKind: NSImage] = {
        let identifiers: [AgentKind: [String]] = [
            .codex: ["com.openai.codex"],
            .claude: ["com.anthropic.claudefordesktop"],
            .trae: ["com.trae.app", "cn.trae.app"],
            .dsh: ["com.dsh.desktop"],
            .agy: ["com.google.antigravity"],
        ]
        let workspace = NSWorkspace.shared
        return identifiers.compactMapValues { ids in
            for id in ids {
                if let url = workspace.urlForApplication(withBundleIdentifier: id) {
                    return workspace.icon(forFile: url.path)
                }
            }
            return nil
        }
    }()

    var body: some View {
        Group {
            if let icon = Self.native[kind] {
                Image(nsImage: icon).renderingMode(.original).resizable().scaledToFit()
            } else {
                fallback
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true) // 侧栏已有名称
    }

    private var fallback: some View {
        ZStack {
            let tile = RoundedRectangle(cornerRadius: 5, style: .continuous)
            tile.fill(Color.white)
            switch kind {
            case .codex:
                tile.fill(LinearGradient(colors: [Color.cyan.opacity(0.5), Color.blue.opacity(0.8)],
                                         startPoint: .top, endPoint: .bottom))
                Image(systemName: "cloud.fill").font(.system(size: 13)).foregroundStyle(.white)
                HStack(alignment: .bottom, spacing: 0.5) {
                    Image(systemName: "chevron.right").font(.system(size: 6, weight: .black))
                    Capsule().frame(width: 3.5, height: 1.25)
                }.foregroundStyle(.black).offset(y: 1)
            case .claude:
                ForEach(0..<6) { index in
                    Capsule().fill(Color(red: 0.82, green: 0.34, blue: 0.19))
                        .frame(width: 1.8, height: index.isMultiple(of: 2) ? 16 : 14)
                        .rotationEffect(.degrees(Double(index * 30 + 8)))
                }
            case .trae:
                tile.fill(Color(red: 0.19, green: 0.94, blue: 0.59))
                Rectangle().strokeBorder(.black, lineWidth: 2).frame(width: 14, height: 10)
                HStack(spacing: 1.6) {
                    ForEach(0..<2) { _ in
                        Rectangle().fill(.black).frame(width: 2.3, height: 2.3).rotationEffect(.degrees(45))
                    }
                }
            case .dsh:
                whale.fill(Color(red: 0.21, green: 0.39, blue: 0.94))
                Circle().fill(.white).frame(width: 1.5, height: 1.5).offset(x: -4.5, y: -0.5)
            case .agy:
                arch.fill(RadialGradient(colors: [.red, .orange, .green, .blue, .cyan],
                                         center: .top, startRadius: 0, endRadius: 18))
            case .custom:
                tile.fill(Color.indigo)
                Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            }
            tile.strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
        }
        .frame(width: 19, height: 19)
    }

    // 固定 19 点画布，四周留白与系统图标对齐。
    private var whale: Path {
        Path { p in
            p.move(to: CGPoint(x: 1, y: 10))
            p.addCurve(to: CGPoint(x: 12.5, y: 10), control1: CGPoint(x: 3, y: 3), control2: CGPoint(x: 8, y: 6))
            p.addQuadCurve(to: CGPoint(x: 13, y: 8), control: CGPoint(x: 13, y: 10))
            p.addQuadCurve(to: CGPoint(x: 12, y: 4), control: CGPoint(x: 11, y: 7))
            p.addQuadCurve(to: CGPoint(x: 15, y: 6), control: CGPoint(x: 14, y: 4))
            p.addQuadCurve(to: CGPoint(x: 18, y: 5), control: CGPoint(x: 16, y: 5))
            p.addQuadCurve(to: CGPoint(x: 15, y: 9), control: CGPoint(x: 18, y: 8))
            p.addCurve(to: CGPoint(x: 1, y: 10), control1: CGPoint(x: 13, y: 18), control2: CGPoint(x: 4, y: 16))
        }
    }

    private var arch: Path {
        Path { p in
            p.move(to: CGPoint(x: 1, y: 16))
            p.addCurve(to: CGPoint(x: 9.5, y: 2), control1: CGPoint(x: 5, y: 13), control2: CGPoint(x: 4, y: 2))
            p.addCurve(to: CGPoint(x: 18, y: 16), control1: CGPoint(x: 15, y: 2), control2: CGPoint(x: 14, y: 13))
            p.addCurve(to: CGPoint(x: 9.5, y: 10), control1: CGPoint(x: 15, y: 18), control2: CGPoint(x: 13, y: 10))
            p.addCurve(to: CGPoint(x: 1, y: 16), control1: CGPoint(x: 6, y: 10), control2: CGPoint(x: 4, y: 18))
        }
    }
}
