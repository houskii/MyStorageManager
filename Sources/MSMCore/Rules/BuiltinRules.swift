import Foundation

/// 内置规则。版本类规则的默认策略偏保守：保留最新几个 + 被仓库引用的，
/// 用户可以在配置里按规则覆盖 keepLatest / keepWithinDays。
public enum BuiltinRules {
    static let gradleReferenceFiles = [
        "gradle.properties", "gradle/libs.versions.toml", "gradle/wrapper/gradle-wrapper.properties",
        "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"
    ]

    /// 旧版本的隐式默认值不代表用户授权。自定义规则仍使用各自保存的 enabled。
    public static let all: [CleanupRule] = (kotlin + gradle + android + jetbrains + xcode + harmony
        + node + otherLanguages + generic + ai).map { rule in
            var suggestion = rule
            suggestion.enabled = false
            return suggestion
        }

    static let ai: [CleanupRule] = [
        CleanupRule(
            id: "ai.codex-tmp", title: "Codex 过期临时文件", ecosystem: "AI 工具",
            category: .cache, risk: .review,
            summary: "仅复核闲置的 .tmp 文件，保留子目录和运行中的任务。",
            recovery: "仅清理过期临时文件，请先确认相关任务已结束。",
            target: .aged(AgedTarget(parents: ["~/.codex/tmp"], namePattern: "*.tmp", olderThanDays: 14))
        ),
        CleanupRule(
            id: "ai.claude-cache", title: "Claude 工具缓存", ecosystem: "AI 工具",
            category: .cache, risk: .review,
            summary: "仅复核闲置的 .cache 文件，保留子目录和会话。",
            recovery: "缓存可由工具重新生成，请先确认相关任务已结束。",
            target: .aged(AgedTarget(parents: ["~/.claude/cache"], namePattern: "*.cache", olderThanDays: 14))
        )
    ]

    static let kotlin: [CleanupRule] = [
        CleanupRule(
            id: "kotlin.konan-prebuilt",
            title: "Kotlin/Native 编译器版本",
            ecosystem: "Kotlin/Native",
            category: .toolchain,
            risk: .safe,
            summary: "~/.konan 下按版本号存放的 kotlin-native-prebuilt（每个 1~2 GB）。EAP 版本迭代快，旧版本会一直堆着。",
            recovery: "被删除的版本在下次构建需要时由 Gradle 重新下载（约 1 GB/个，耗时取决于网络）。",
            target: .versioned(VersionedTarget(
                parents: ["~/.konan"],
                pattern: #"^kotlin-native-prebuilt-(?<family>[a-z]+-[a-z0-9_]+)-(?<version>.+)$"#,
                policy: VersionPolicy(keepLatest: 2, keepReferenced: true),
                referenceFiles: gradleReferenceFiles
            ))
        ),
        CleanupRule(
            id: "kotlin.konan-dependencies",
            title: "Kotlin/Native 依赖包（LLVM、sysroot 等）",
            ecosystem: "Kotlin/Native",
            category: .toolchain,
            risk: .review,
            summary: "~/.konan/dependencies 下的 LLVM、libffi、目标平台 sysroot，不同编译器版本各自依赖不同的包。",
            recovery: "编译器需要时会重新下载；长期未使用的包通常属于已经不用的编译器版本。",
            target: .versioned(VersionedTarget(
                parents: ["~/.konan/dependencies"],
                pattern: #"^(?!cache$)(?!\.)(?<version>.+)$"#,
                policy: VersionPolicy(keepWithinDays: 30)
            ))
        )
    ]

    static let gradle: [CleanupRule] = [
        CleanupRule(
            id: "gradle.wrapper-dists",
            title: "Gradle Wrapper 发行包",
            ecosystem: "Gradle",
            category: .toolchain,
            risk: .safe,
            summary: "~/.gradle/wrapper/dists 下每个 Gradle 版本一个目录（100~400 MB）。",
            recovery: "项目执行 ./gradlew 时会按 gradle-wrapper.properties 重新下载。",
            target: .versioned(VersionedTarget(
                parents: ["~/.gradle/wrapper/dists"],
                pattern: #"^gradle-(?<version>.+)$"#,
                policy: VersionPolicy(keepLatest: 3, keepWithinDays: 14, keepReferenced: true),
                referenceFiles: ["gradle/wrapper/gradle-wrapper.properties"],
                referenceToken: .name
            ))
        ),
        CleanupRule(
            id: "gradle.caches-versions",
            title: "Gradle 各版本的缓存目录",
            ecosystem: "Gradle",
            category: .cache,
            risk: .safe,
            summary: "~/.gradle/caches/<版本号> 是每个 Gradle 版本自己的脚本编译、文件哈希等缓存，旧版本不会自动清理。",
            recovery: "对应版本的 Gradle 下次运行时重建，首次构建会变慢。",
            target: .versioned(VersionedTarget(
                parents: ["~/.gradle/caches"],
                pattern: #"^(?<version>\d+\.\d[\w.\-+]*)$"#,
                policy: VersionPolicy(keepLatest: 3, keepWithinDays: 14, keepReferenced: true),
                referenceFiles: ["gradle/wrapper/gradle-wrapper.properties"]
            ))
        ),
        CleanupRule(
            id: "gradle.daemon-versions",
            title: "Gradle Daemon 各版本目录",
            ecosystem: "Gradle",
            category: .logs,
            risk: .safe,
            summary: "~/.gradle/daemon/<版本号> 主要是 daemon 日志和注册表。",
            recovery: "无需恢复，下次启动对应版本 daemon 时重新生成。",
            target: .versioned(VersionedTarget(
                parents: ["~/.gradle/daemon"],
                pattern: #"^(?<version>\d[\w.\-+]*)$"#,
                policy: VersionPolicy(keepLatest: 3, keepWithinDays: 14, keepReferenced: true),
                referenceFiles: ["gradle/wrapper/gradle-wrapper.properties"]
            ))
        ),
        CleanupRule(
            id: "gradle.daemon-logs",
            title: "Gradle Daemon 旧日志",
            ecosystem: "Gradle",
            category: .logs,
            risk: .safe,
            summary: "daemon-<pid>.out.log，每次构建持续追加，单个可达数百 MB。",
            recovery: "日志只用于排查历史问题，删除不影响构建。",
            target: .aged(AgedTarget(parents: ["~/.gradle/daemon/*"], namePattern: "daemon-*.out.log", olderThanDays: 7))
        ),
        CleanupRule(
            id: "gradle.build-cache",
            title: "Gradle 本地构建缓存",
            ecosystem: "Gradle",
            category: .buildOutput,
            risk: .safe,
            summary: "~/.gradle/caches/build-cache-1，任务输出缓存。",
            recovery: "下次构建重新执行任务并重新填充缓存。",
            target: .paths(["~/.gradle/caches/build-cache-1"])
        ),
        CleanupRule(
            id: "gradle.transforms",
            title: "Gradle 依赖转换缓存",
            ecosystem: "Gradle",
            category: .cache,
            risk: .review,
            summary: "~/.gradle/caches/transforms-*、jars-*：AAR 解包、Jetifier、dex 等转换结果。",
            recovery: "下次同步/构建时重新转换，大项目首次构建会明显变慢（分钟级）。",
            target: .paths(["~/.gradle/caches/transforms-*", "~/.gradle/caches/jars-*"])
        ),
        CleanupRule(
            id: "gradle.modules",
            title: "Gradle 依赖下载缓存",
            ecosystem: "Gradle",
            category: .packageStore,
            risk: .review,
            summary: "~/.gradle/caches/modules-2，所有项目共享的 Maven 依赖。",
            recovery: "全部依赖需要重新下载，内网私有仓库或离线环境下代价很高。",
            target: .paths(["~/.gradle/caches/modules-2"])
        )
    ]

    static let android: [CleanupRule] = [
        CleanupRule(
            id: "android.build-tools",
            title: "Android SDK Build-Tools 旧版本",
            ecosystem: "Android",
            category: .toolchain,
            risk: .safe,
            summary: "每个 build-tools 版本约 100~300 MB，AGP 升级后旧版本不再使用。",
            recovery: "项目指定旧版本时由 AGP 或 sdkmanager 重新安装。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Android/sdk/build-tools"],
                pattern: #"^(?<version>\d.*)$"#,
                policy: VersionPolicy(keepLatest: 2, keepWithinDays: 30, keepReferenced: true),
                referenceFiles: gradleReferenceFiles
            ))
        ),
        CleanupRule(
            id: "android.ndk",
            title: "Android NDK 旧版本",
            ecosystem: "Android",
            category: .toolchain,
            risk: .review,
            summary: "每个 NDK 版本 1~3 GB。",
            recovery: "需要时通过 sdkmanager 或 AGP 的 ndkVersion 重新安装，下载量大。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Android/sdk/ndk"],
                pattern: #"^(?<version>\d.*)$"#,
                policy: VersionPolicy(keepLatest: 1, keepWithinDays: 30, keepReferenced: true),
                referenceFiles: gradleReferenceFiles
            ))
        ),
        CleanupRule(
            id: "android.platforms",
            title: "Android SDK Platform 旧版本",
            ecosystem: "Android",
            category: .toolchain,
            risk: .review,
            summary: "android-XX 编译平台，每个约 100~200 MB。",
            recovery: "compileSdk 指向它时需要重新安装。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Android/sdk/platforms"],
                pattern: #"^android-(?<version>.+)$"#,
                policy: VersionPolicy(keepLatest: 3, keepReferenced: true),
                referenceFiles: gradleReferenceFiles
            ))
        ),
        CleanupRule(
            id: "android.cmake",
            title: "Android SDK CMake 旧版本",
            ecosystem: "Android",
            category: .toolchain,
            risk: .safe,
            summary: "SDK 自带的 CMake 版本。",
            recovery: "需要时由 AGP 重新安装。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Android/sdk/cmake"],
                pattern: #"^(?<version>\d.*)$"#,
                policy: VersionPolicy(keepLatest: 2, keepReferenced: true),
                referenceFiles: gradleReferenceFiles
            ))
        )
    ]

    static let ideaPattern = #"^(?<family>[A-Za-z]+?)(?<version>\d+\.\d[\d.]*)$"#

    static let jetbrains: [CleanupRule] = [
        CleanupRule(
            id: "ide.jetbrains-caches",
            title: "JetBrains / Android Studio 旧版本缓存",
            ecosystem: "IDE",
            category: .cache,
            risk: .safe,
            summary: "每次 IDE 大版本升级会新建一个缓存目录（索引、本地历史），旧目录不会自动删除。",
            recovery: "只影响已经不用的旧版本 IDE；当前版本按产品保留最新一个。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Caches/JetBrains", "~/Library/Caches/Google", "~/Library/Caches/Huawei"],
                pattern: ideaPattern,
                policy: VersionPolicy(keepLatest: 1, keepWithinDays: 14)
            ))
        ),
        CleanupRule(
            id: "ide.jetbrains-logs",
            title: "JetBrains / Android Studio 旧版本日志",
            ecosystem: "IDE",
            category: .logs,
            risk: .safe,
            summary: "旧版本 IDE 的日志目录。",
            recovery: "不需要恢复。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Logs/JetBrains", "~/Library/Logs/Google"],
                pattern: ideaPattern,
                policy: VersionPolicy(keepLatest: 1)
            ))
        ),
        CleanupRule(
            id: "ide.jetbrains-support",
            title: "JetBrains / Android Studio 旧版本配置与插件",
            ecosystem: "IDE",
            category: .appData,
            risk: .review,
            summary: "旧版本的设置、插件目录；新版本首次启动时已经迁移过设置。",
            recovery: "删除后无法再从旧版本导入设置；确认新版本运行正常后再清。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Application Support/JetBrains", "~/Library/Application Support/Google"],
                pattern: ideaPattern,
                policy: VersionPolicy(keepLatest: 1, keepWithinDays: 30)
            ))
        )
    ]

    static let xcode: [CleanupRule] = [
        CleanupRule(
            id: "xcode.derived-data-stale",
            title: "Xcode DerivedData（久未构建的项目）",
            ecosystem: "Xcode",
            category: .buildOutput,
            risk: .safe,
            summary: "按项目划分的构建产物和索引，只清理 14 天没有更新的项目目录。",
            recovery: "下次打开项目时重新索引和构建。",
            target: .aged(AgedTarget(parents: ["~/Library/Developer/Xcode/DerivedData"], namePattern: "*-*", olderThanDays: 14))
        ),
        CleanupRule(
            id: "xcode.device-support",
            title: "iOS DeviceSupport 旧版本",
            ecosystem: "Xcode",
            category: .toolchain,
            risk: .safe,
            summary: "连接真机时为每个系统版本生成的调试符号，每个 2~5 GB。",
            recovery: "再次连接该系统版本的设备时自动重新生成。",
            target: .versioned(VersionedTarget(
                parents: ["~/Library/Developer/Xcode/iOS DeviceSupport", "~/Library/Developer/Xcode/watchOS DeviceSupport"],
                pattern: #"^(?:(?<family>\S+) )?(?<version>\d+\.\d.*)$"#,
                policy: VersionPolicy(keepLatest: 2, keepWithinDays: 60)
            ))
        ),
        CleanupRule(
            id: "xcode.simulators-unavailable",
            title: "已失效的模拟器",
            ecosystem: "Xcode",
            category: .simulator,
            risk: .safe,
            summary: "对应 runtime 已删除、无法再启动的模拟器。",
            recovery: "这些模拟器本来就无法使用。",
            target: .command(CommandTarget(executable: "xcrun", arguments: ["simctl", "delete", "unavailable"], measurePaths: ["~/Library/Developer/CoreSimulator/Devices"]))
        ),
        CleanupRule(
            id: "xcode.coresimulator-caches",
            title: "CoreSimulator 缓存",
            ecosystem: "Xcode",
            category: .cache,
            risk: .safe,
            summary: "模拟器的 dyld 共享缓存等。",
            recovery: "下次启动模拟器时重建。",
            target: .paths(["~/Library/Developer/CoreSimulator/Caches"])
        )
    ]

    static let harmony: [CleanupRule] = [
        CleanupRule(
            id: "harmony.hvigor-project-caches",
            title: "Hvigor 项目缓存（久未构建）",
            ecosystem: "HarmonyOS",
            category: .buildOutput,
            risk: .safe,
            summary: "~/.hvigor/project_caches 下按项目划分的缓存，只清理 30 天未更新的。",
            recovery: "对应项目下次构建时重建。",
            target: .aged(AgedTarget(parents: ["~/.hvigor/project_caches"], olderThanDays: 30))
        ),
        CleanupRule(
            id: "harmony.ohpm-cache",
            title: "OHPM 包缓存",
            ecosystem: "HarmonyOS",
            category: .packageStore,
            risk: .review,
            summary: "ohpm 下载的三方包缓存。",
            recovery: "依赖源可用时 ohpm install 会重新下载。",
            target: .paths(["~/.ohpm/cache"])
        )
    ]

    static let node: [CleanupRule] = [
        CleanupRule(
            id: "node.npx-stale",
            title: "npx 临时安装（久未使用）",
            ecosystem: "Node.js",
            category: .packageStore,
            risk: .safe,
            summary: "每次 npx 运行一个新包都会在 ~/.npm/_npx/<hash> 下装一整份 node_modules，不会自动清理。",
            recovery: "再次 npx 时重新安装该包。",
            target: .aged(AgedTarget(parents: ["~/.npm/_npx"], olderThanDays: 14))
        ),
        CleanupRule(
            id: "node.npm-cache",
            title: "npm 下载缓存",
            ecosystem: "Node.js",
            category: .packageStore,
            risk: .safe,
            summary: "~/.npm/_cacache，npm 的内容寻址缓存。",
            recovery: "npm install 时重新下载。",
            target: .paths(["~/.npm/_cacache"])
        ),
        CleanupRule(
            id: "node.pnpm-store-prune",
            title: "pnpm store 中未被引用的包",
            ecosystem: "Node.js",
            category: .packageStore,
            risk: .safe,
            summary: "pnpm store 通过硬链接共享给各项目，直接删目录释放不了空间，应使用 pnpm store prune。",
            recovery: "只删除没有任何项目引用的包。",
            target: .command(CommandTarget(executable: "pnpm", arguments: ["store", "prune"], measurePaths: ["~/Library/pnpm/store"]))
        ),
        CleanupRule(
            id: "node.yarn-cache",
            title: "Yarn 缓存",
            ecosystem: "Node.js",
            category: .packageStore,
            risk: .safe,
            summary: "Yarn 全局包缓存。",
            recovery: "yarn install 时重新下载。",
            target: .paths(["~/Library/Caches/Yarn"])
        ),
        CleanupRule(
            id: "node.bun-cache",
            title: "Bun 安装缓存",
            ecosystem: "Node.js",
            category: .packageStore,
            risk: .safe,
            summary: "Bun 全局安装缓存。",
            recovery: "bun install 时重新下载。",
            target: .paths(["~/.bun/install/cache"])
        ),
        CleanupRule(
            id: "node.nvm-versions",
            title: "nvm 旧 Node 版本",
            ecosystem: "Node.js",
            category: .toolchain,
            risk: .review,
            summary: "nvm 安装的 Node 版本（含全局包）。",
            recovery: "nvm install 重新安装；全局安装的 npm 包需要重装。",
            target: .versioned(VersionedTarget(
                parents: ["~/.nvm/versions/node"],
                pattern: #"^v(?<version>\d.*)$"#,
                policy: VersionPolicy(keepLatest: 2, keepWithinDays: 30, keepReferenced: true),
                referenceFiles: [".nvmrc", ".node-version"]
            ))
        )
    ]

    static let otherLanguages: [CleanupRule] = [
        CleanupRule(
            id: "python.uv-macos-cache", title: "uv 下载缓存（macOS）", ecosystem: "Python",
            category: .packageStore, risk: .safe,
            summary: "uv 下载和构建缓存。保留虚拟环境和已安装的包。",
            recovery: "uv 下次安装依赖时会重新下载或构建。",
            target: .paths(["~/Library/Caches/uv"])
        ),
        CleanupRule(
            id: "python.uv-cache",
            title: "uv 缓存",
            ecosystem: "Python",
            category: .packageStore,
            risk: .safe,
            summary: "uv 的 wheel/sdist 缓存。",
            recovery: "uv sync / pip install 时重新下载。",
            target: .paths(["~/.cache/uv"])
        ),
        CleanupRule(
            id: "python.pip-cache",
            title: "pip 缓存",
            ecosystem: "Python",
            category: .packageStore,
            risk: .safe,
            summary: "pip 下载缓存。保留虚拟环境和已安装的包。",
            recovery: "pip install 时重新下载。",
            target: .paths(["~/Library/Caches/pip"])
        ),
        CleanupRule(
            id: "rust.cargo-registry-cache",
            title: "Cargo 下载缓存",
            ecosystem: "Rust",
            category: .packageStore,
            risk: .safe,
            summary: "~/.cargo/registry/cache 中的 .crate 压缩包。",
            recovery: "cargo build 时重新下载。",
            target: .paths(["~/.cargo/registry/cache"])
        ),
        CleanupRule(
            id: "rust.nightly-toolchains",
            title: "Rust 旧 nightly 工具链",
            ecosystem: "Rust",
            category: .toolchain,
            risk: .review,
            summary: "带日期的 nightly 工具链，每个约 1 GB。stable 不受影响。",
            recovery: "rustup toolchain install 重新安装。",
            target: .versioned(VersionedTarget(
                parents: ["~/.rustup/toolchains"],
                pattern: #"^(?<family>nightly|beta)-(?<version>\d{4}-\d{2}-\d{2})-.+$"#,
                policy: VersionPolicy(keepLatest: 1, keepWithinDays: 30)
            ))
        ),
        CleanupRule(
            id: "go.build-cache",
            title: "Go 构建缓存",
            ecosystem: "Go",
            category: .buildOutput,
            risk: .safe,
            summary: "go build 的编译缓存。",
            recovery: "下次编译重新生成。",
            target: .paths(["~/Library/Caches/go-build"])
        ),
        CleanupRule(
            id: "cocoapods.cache",
            title: "CocoaPods 下载缓存",
            ecosystem: "iOS",
            category: .packageStore,
            risk: .safe,
            summary: "pod install 下载的源码缓存。",
            recovery: "pod install 时重新下载。",
            target: .paths(["~/Library/Caches/CocoaPods"])
        ),
        CleanupRule(
            id: "homebrew.cleanup",
            title: "Homebrew 旧版本与下载缓存",
            ecosystem: "Homebrew",
            category: .cache,
            risk: .safe,
            summary: "brew cleanup 会删除旧版本 formula 和下载缓存。",
            recovery: "需要旧版本时重新安装。",
            target: .command(CommandTarget(executable: "brew", arguments: ["cleanup", "--prune=all", "-s"], measurePaths: ["~/Library/Caches/Homebrew", "/opt/homebrew/Cellar"]))
        )
    ]

    static let generic: [CleanupRule] = [
        CleanupRule(
            id: "homebrew.downloads", title: "Homebrew 下载缓存", ecosystem: "Homebrew",
            category: .cache, risk: .review,
            summary: "仅复核超过 30 天的下载缓存，不涉及已安装的应用和软件包。",
            recovery: "下次安装相同版本时可能需要重新下载。",
            target: .aged(AgedTarget(parents: ["~/Library/Caches/Homebrew/downloads"], olderThanDays: 30))
        ),
        CleanupRule(
            id: "browser.chrome-cache",
            title: "Chrome 系浏览器缓存",
            ecosystem: "浏览器",
            category: .cache,
            risk: .safe,
            summary: "Chrome / Chrome Beta / Chrome for Testing 的 HTTP 缓存，不含登录状态和书签。",
            recovery: "浏览网页时重新缓存。",
            target: .paths(["~/Library/Caches/Google/Chrome*"])
        ),
        CleanupRule(
            id: "browser.automation",
            title: "Puppeteer / Playwright 浏览器",
            ecosystem: "浏览器",
            category: .toolchain,
            risk: .review,
            summary: "自动化测试框架下载的浏览器二进制。",
            recovery: "下次运行测试时重新下载。",
            target: .paths(["~/.cache/puppeteer", "~/Library/Caches/ms-playwright"])
        ),
        CleanupRule(
            id: "electron.app-caches",
            title: "Electron 应用缓存",
            ecosystem: "应用",
            category: .cache,
            risk: .review,
            summary: "VS Code、Cursor、Slack 等 Electron 应用的 Cache / Code Cache / GPUCache。按目录名通配匹配，清理前看一眼列表。",
            recovery: "应用运行时重建；清理前最好退出对应应用。",
            target: .paths([
                "~/Library/Application Support/*/Cache",
                "~/Library/Application Support/*/Code Cache",
                "~/Library/Application Support/*/GPUCache",
                "~/Library/Application Support/*/CachedData"
            ])
        ),
        CleanupRule(
            id: "system.diagnostic-reports",
            title: "旧诊断报告",
            ecosystem: "系统",
            category: .logs,
            risk: .safe,
            summary: "崩溃和卡顿报告。",
            recovery: "只用于排查历史问题。",
            target: .aged(AgedTarget(parents: ["~/Library/Logs/DiagnosticReports"], olderThanDays: 30))
        ),
        CleanupRule(
            id: "system.trash",
            title: "废纸篓",
            ecosystem: "系统",
            category: .trash,
            risk: .review,
            summary: "移入废纸篓的文件仍然占用磁盘。",
            recovery: "清空后无法恢复。",
            target: .aged(AgedTarget(parents: ["~/.Trash"], olderThanDays: 0)),
            alwaysDelete: true
        )
    ]
}
