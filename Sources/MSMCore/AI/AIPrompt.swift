import Foundation

/// 发给模型的提示词：判定标准 + 上下文 JSON + 严格的输出格式。
public enum AIPrompt {
    public static func render(_ context: AIContext) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(context)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return """
        你在帮一位 macOS 开发者判断磁盘上的一个路径能不能删。不要调用任何工具、不要执行命令、不要读文件，只根据下面给出的信息判断。

        四个结论的判定标准：
        - forbid（禁止删除）：用户自己的文档/照片/源码、密钥与证书、数据库、有未推送提交或未提交修改的仓库、系统或应用运行必需的数据、受保护路径。
        - keep（建议保留）：正在使用的工具链/SDK/IDE 数据、最近仍在增长且删了会马上重新下载的缓存、删掉会丢配置或登录状态的目录。
        - review（需要分析）：信息不足以判断，或里面混有可删和不可删的内容。请指出该往哪个子目录看。
        - delete（建议删除）：可完全重新生成的缓存/构建产物/日志/临时文件、长期不用的旧版本。

        下面是这个路径的上下文（JSON）：
        \(json)

        输出要求：只输出一个 JSON 对象，不要 Markdown 代码块，不要其他文字。格式如下：
        {"verdict": "forbid|keep|review|delete", "summary": "一句话结论，不超过 30 个字，不要复述路径", "category": "这是什么（例如：Gradle 依赖缓存）", "source": "从哪来、为什么会增长", "impact": "删除后的影响", "reasons": ["依据1", "依据2"]}
        """
    }
}
