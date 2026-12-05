import Foundation

enum AIProviderBrand: String, Sendable {
    case codex, claudeCode, zcode, deepSeek, openAI, gemini, openRouter, zai, siliconFlow
    case openCode, copilot, cursor, qwen, kimi

    var color: UInt32 {
        switch self {
        case .codex: 0x605EED
        case .claudeCode: 0xD97757
        case .zcode, .zai: 0x635BFF
        case .deepSeek: 0x4D6BFE
        case .openAI: 0x17866A
        case .gemini: 0x557CE8
        case .openRouter: 0x6B638B
        case .siliconFlow: 0x5448DA
        case .openCode: 0x757575
        case .copilot: 0x8265D9
        case .cursor: 0x727680
        case .qwen: 0x615CED
        case .kimi: 0x4375E7
        }
    }
}

enum AIAPIPreset: String, CaseIterable, Identifiable, Sendable {
    case deepSeek, openAI, gemini, openRouter, zai, bigModel, siliconFlow

    var id: Self { self }

    var title: String {
        switch self {
        case .deepSeek: "DeepSeek"
        case .openAI: "OpenAI"
        case .gemini: "Google Gemini"
        case .openRouter: "OpenRouter"
        case .zai: "Z.ai"
        case .bigModel: studioText("智谱 BigModel")
        case .siliconFlow: studioText("硅基流动 SiliconFlow")
        }
    }

    var brand: AIProviderBrand {
        switch self {
        case .deepSeek: .deepSeek
        case .openAI: .openAI
        case .gemini: .gemini
        case .openRouter: .openRouter
        case .zai, .bigModel: .zai
        case .siliconFlow: .siliconFlow
        }
    }

    var endpoint: String {
        switch self {
        case .deepSeek: "https://api.deepseek.com/chat/completions"
        case .openAI: "https://api.openai.com/v1/chat/completions"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        case .openRouter: "https://openrouter.ai/api/v1/chat/completions"
        case .zai: "https://api.z.ai/api/paas/v4/chat/completions"
        case .bigModel: "https://open.bigmodel.cn/api/paas/v4/chat/completions"
        case .siliconFlow: "https://api.siliconflow.cn/v1/chat/completions"
        }
    }

    var model: String {
        switch self {
        case .deepSeek: "deepseek-flash"
        case .openAI: "gpt-5.4-mini"
        case .gemini: "gemini-3.1-flash-lite"
        case .openRouter: "openrouter/auto"
        case .zai, .bigModel: "glm-5.4"
        case .siliconFlow: "deepseek-ai/DeepSeek-V4-Flash"
        }
    }

    static func matching(_ address: String) -> Self? {
        allCases.first { $0.endpoint == address.trimmed }
    }
}

enum AIAgentCLI: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex, claude, zcode, dsh, opencode, gemini, copilot, cursor, qwen, kimi

    var id: Self { self }

    var title: String {
        switch self {
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .zcode: "ZCode"
        case .dsh: "DeepSeek Harness"
        case .opencode: "OpenCode"
        case .gemini: "Gemini CLI"
        case .copilot: "GitHub Copilot CLI"
        case .cursor: "Cursor CLI"
        case .qwen: "Qwen Code"
        case .kimi: "Kimi Code CLI"
        }
    }

    var brand: AIProviderBrand {
        switch self {
        case .codex: .codex
        case .claude: .claudeCode
        case .zcode: .zcode
        case .dsh: .deepSeek
        case .opencode: .openCode
        case .gemini: .gemini
        case .copilot: .copilot
        case .cursor: .cursor
        case .qwen: .qwen
        case .kimi: .kimi
        }
    }

    var supportsDiagnosis: Bool { self == .codex || self == .claude }

    var commands: [String] { self == .cursor ? ["cursor-agent"] : [rawValue] }

    var bundledPaths: [String] {
        switch self {
        case .codex:
            ["ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
             "Codex.app/Contents/Resources/codex"]
        case .zcode: ["ZCode.app/Contents/Resources/tools/zcode", "ZCode.app/Contents/Resources/glm/zcode.cjs"]
        case .dsh: ["DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"]
        default: []
        }
    }

    var relatedAPI: AIAPIPreset? {
        switch self {
        case .codex: .openAI
        case .dsh: .deepSeek
        case .zcode: .zai
        case .opencode: .openRouter
        case .gemini: .gemini
        default: nil
        }
    }
}
