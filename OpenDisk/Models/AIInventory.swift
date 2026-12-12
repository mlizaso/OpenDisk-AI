import Foundation

enum AIKind: String, CaseIterable, Sendable {
    case scratch, sessions, caches, logs, generated, models
}

struct AIRule: Hashable, Sendable {
    enum Layout: String, Sendable { case children, files, directory }

    let tool: String
    let kind: AIKind
    let relativePath: String
    let layout: Layout

    init(_ tool: String, _ kind: AIKind, _ relativePath: String, _ layout: Layout = .children) {
        self.tool = tool
        self.kind = kind
        self.relativePath = relativePath
        self.layout = layout
    }

    func acceptsFile(_ path: String) -> Bool {
        layout != .files || path.hasSuffix(".jsonl")
    }

    // Only dedicated artifact locations. Never offer a tool's home, credentials or configuration.
    static let homeRules: [Self] = [
        AIRule("Codex", .sessions, ".codex/sessions", .files),
        AIRule("Codex", .sessions, ".codex/archived_sessions", .files),
        AIRule("Codex", .scratch, ".codex/tmp"),
        AIRule("Codex", .scratch, ".codex/shell_snapshots"),
        AIRule("Codex", .caches, ".codex/cache"),
        AIRule("Codex", .logs, ".codex/log"),
        AIRule("Codex", .generated, ".codex/generated_images"),
        AIRule("Codex", .generated, ".codex/test-evidence"),
        AIRule("Codex", .generated, ".codex/visualizations"),
        AIRule("Claude Code", .sessions, ".claude/projects", .files),
        AIRule("Claude Code", .logs, ".claude/debug"),
        AIRule("Claude Code", .caches, ".claude/cache"),
        AIRule("Claude Code", .scratch, ".claude/shell-snapshots"),
        AIRule("Gemini CLI", .scratch, ".gemini/tmp"),
        AIRule("GitHub Copilot", .sessions, ".copilot/session-state"),
        AIRule("GitHub Copilot", .logs, ".copilot/logs"),
        AIRule("OpenCode", .logs, ".local/share/opencode/log"),
        AIRule("OpenCode", .caches, ".cache/opencode"),
        AIRule("Cursor", .logs, ".cursor-server/data/logs"),
        AIRule("Hugging Face", .models, ".cache/huggingface/hub"),
        AIRule("LM Studio", .models, ".lmstudio/models"),
        AIRule("Ollama", .models, ".ollama/models", .directory),
        AIRule("Ollama", .logs, ".ollama/logs"),
        AIRule("Whisper", .models, ".cache/whisper"),
        AIRule("PyTorch", .models, ".cache/torch/hub/checkpoints"),
    ]

    static let macRules: [Self] = [
        AIRule("ChatGPT", .caches, "Library/Caches/com.openai.chat", .directory),
        AIRule("Codex", .caches, "Library/Caches/com.openai.codex", .directory),
        AIRule("Codex", .logs, "Library/Logs/com.openai.codex"),
        AIRule("Claude", .logs, "Library/Logs/Claude"),
        AIRule("Cursor", .logs, "Library/Application Support/Cursor/logs"),
        AIRule("Ollama", .caches, "Library/Caches/com.electron.ollama", .directory),
    ] + ["Codex", "Claude", "Cursor", "Windsurf"].flatMap { tool in
        ["Cache", "Code Cache", "GPUCache"].map {
            AIRule(tool, .caches, "Library/Application Support/\(tool)/\($0)", .directory)
        }
    }

    static let temporaryRules: [Self] = [
        AIRule("AppTec Agent", .scratch, "apptec-agent"),
        AIRule("Codex", .scratch, "codex"),
        AIRule("Claude Code", .scratch, "claude"),
    ]
}

struct AITarget: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let image: String?

    static let mac = AITarget(id: "mac", name: "This Mac", image: nil)
}

struct AIItem: Identifiable, Hashable, Sendable {
    let target: AITarget
    let tool: String
    let kind: AIKind
    let path: String
    let bytes: Int64
    let modified: Date
    let fingerprint: String
    let protection: String?

    // Preserve byte-distinct Linux filenames even when their Unicode is canonically equivalent.
    var id: String { target.id + ":" + Data(path.utf8).base64EncodedString() }

    var blockedReason: String? {
        if let protection { return protection }
        if modified.timeIntervalSinceNow > -3600 { return "Modified within the last hour" }
        return nil
    }
}

struct AIReport: Hashable, Sendable {
    let target: AITarget
    var items: [AIItem] = []
    var warnings: [String] = []
}
