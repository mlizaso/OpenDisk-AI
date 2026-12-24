import Foundation

enum AIKind: String, CaseIterable, Sendable, Codable {
    case scratch, sessions, caches, logs, generated, models
}

struct AIRule: Hashable, Sendable {
    enum Layout: String, Sendable { case children, files, directory, file }

    let tool: String
    let kind: AIKind
    let relativePath: String
    let layout: Layout
    let reviewOnly: Bool

    init(_ tool: String, _ kind: AIKind, _ relativePath: String, _ layout: Layout = .children,
         reviewOnly: Bool = false) {
        self.tool = tool
        self.kind = kind
        self.relativePath = relativePath
        self.layout = layout
        self.reviewOnly = reviewOnly
    }

    func acceptsFile(_ path: String) -> Bool {
        layout != .files || path.hasSuffix(".jsonl")
    }

    // Only dedicated artifact locations. Never offer a tool's home, credentials or configuration.
    static let homeRules: [Self] = [
        AIRule("Codex", .sessions, ".codex/sessions", .files),
        AIRule("Codex", .sessions, ".codex/archived_sessions", .files),
        AIRule("Codex", .sessions, ".codex/history.jsonl", .file),
        AIRule("Codex", .sessions, ".codex/db-backups", .children, reviewOnly: true),
        AIRule("Codex", .sessions, ".codex/attachments", .children, reviewOnly: true),
        AIRule("Codex", .sessions, ".codex/sqlite", .directory, reviewOnly: true),
        AIRule("Codex", .scratch, ".codex/worktrees", .children, reviewOnly: true),
        AIRule("Codex", .scratch, ".codex/tmp"),
        AIRule("Codex", .scratch, ".codex/shell_snapshots"),
        AIRule("Codex", .caches, ".codex/cache"),
        AIRule("Codex", .logs, ".codex/log"),
        AIRule("Codex", .generated, ".codex/generated_images"),
        AIRule("Codex", .generated, ".codex/test-evidence"),
        AIRule("Codex", .generated, ".codex/visualizations"),
        AIRule("Claude Code", .sessions, ".claude/projects", .files),
        AIRule("Claude Code", .sessions, ".claude/history.jsonl", .file),
        AIRule("Claude Code", .sessions, ".claude/file-history", .children, reviewOnly: true),
        AIRule("Claude Code", .scratch, ".claude/worktrees", .children, reviewOnly: true),
        AIRule("Claude Code", .scratch, ".claude/paste-cache"),
        AIRule("Claude Code", .logs, ".claude/debug"),
        AIRule("Claude Code", .caches, ".claude/cache"),
        AIRule("Claude Code", .scratch, ".claude/shell-snapshots"),
        AIRule("Gemini CLI", .sessions, ".gemini/tmp"),
        AIRule("Aider", .caches, ".aider/caches"),
        AIRule("Aider", .sessions, ".aider.chat.history.md", .file),
        AIRule("Aider", .sessions, ".aider.input.history", .file),
        AIRule("Continue", .sessions, ".continue/sessions"),
        AIRule("Continue", .logs, ".continue/logs"),
        AIRule("Cline", .sessions, ".cline/data/tasks"),
        AIRule("Claude", .caches, ".config/Claude/Cache", .directory),
        AIRule("Cursor", .caches, ".config/Cursor/Cache", .directory),
        AIRule("Cursor", .logs, ".config/Cursor/logs"),
        AIRule("Windsurf", .logs, ".config/Windsurf/logs"),
        AIRule("Windsurf", .caches, ".config/Windsurf/Cache", .directory),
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
    ] + database("Codex", .sessions, ".codex/state_5.sqlite")
      + database("Codex", .logs, ".codex/logs_2.sqlite")
      + database("OpenCode", .sessions, ".local/share/opencode/opencode.db")
      + ["Claude", "Cursor", "Windsurf"].flatMap { tool in
          ["Code Cache", "GPUCache"].map {
              AIRule(tool, .caches, ".config/\(tool)/\($0)", .directory, reviewOnly: true)
          }
      }

    // A removable workspace can contain a copy of a read-only store.
    static let protectedStoreNames = homeRules
        .filter { $0.reviewOnly && $0.layout == .file }
        .map { ($0.relativePath as NSString).lastPathComponent }
    static let protectedDirectoryPaths = (homeRules + projectRules)
        .filter { $0.reviewOnly && $0.layout != .file }
        .map(\.relativePath) + [".cursor/rules"]

    // A database's recent writes can still be in its journal. Match only
    // the named stores and keep every part out of cleanup.
    private static func database(_ tool: String, _ kind: AIKind, _ path: String) -> [Self] {
        ["", "-wal", "-shm", "-journal"].map {
            AIRule(tool, kind, path + $0, .file, reviewOnly: true)
        }
    }

    static let macRules: [Self] = [
        AIRule("ChatGPT", .caches, "Library/Caches/com.openai.chat", .directory),
        AIRule("ChatGPT", .caches, "Library/Containers/com.openai.chat/Data/Library/Caches", .directory),
        AIRule("ChatGPT", .logs, "Library/Logs/com.openai.chat"),
        AIRule("ChatGPT", .sessions, "Library/Application Support/com.openai.chat", .directory, reviewOnly: true),
        AIRule("Codex", .caches, "Library/Caches/com.openai.codex", .directory),
        AIRule("Codex", .logs, "Library/Logs/com.openai.codex"),
        AIRule("Claude", .logs, "Library/Logs/Claude"),
        AIRule("Claude", .caches, "Library/Caches/com.anthropic.claudefordesktop", .directory),
        AIRule("Claude", .sessions, "Library/Application Support/Claude/claude-code-sessions", .children, reviewOnly: true),
        AIRule("Cline", .sessions, "Library/Application Support/Code/User/globalStorage/saoudrizwan.claude-dev/tasks"),
        AIRule("Roo Code", .sessions, "Library/Application Support/Code/User/globalStorage/rooveterinaryinc.roo-cline/tasks"),
        AIRule("Windsurf", .logs, "Library/Application Support/Windsurf/logs"),
        AIRule("Cursor", .logs, "Library/Application Support/Cursor/logs"),
        AIRule("Ollama", .caches, "Library/Caches/com.electron.ollama", .directory),
    ] + ["ChatGPT", "Codex", "Claude", "Cursor", "Windsurf"].flatMap { tool in
        ["Cache", "Code Cache", "GPUCache"].map {
            AIRule(tool, .caches, "Library/Application Support/\(tool)/\($0)", .directory)
        }
    }

    static let projectMarkers: Set<String> = [
        "AGENTS.md", "CLAUDE.md", "GEMINI.md", ".cursorrules", ".windsurfrules", ".clinerules"
    ]
    static let projectRules = [
        AIRule("Cursor", .scratch, ".cursor/worktrees", reviewOnly: true),
        AIRule("Cursor", .sessions, ".cursor/projects", reviewOnly: true)
    ]
    // Project context only. A build directory on its own says nothing about AI use.
    static let projectCaches: [(rule: AIRule, manifest: String)] = [
        (AIRule("Swift build", .caches, ".build", .directory, reviewOnly: true), "Package.swift"),
        (AIRule("Turborepo", .caches, ".turbo", .directory, reviewOnly: true), "turbo.json"),
        (AIRule("pytest", .caches, ".pytest_cache", .directory, reviewOnly: true), "pyproject.toml")
    ]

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
    // Only multiply linked files need cross-item accounting. Keys include target, device and inode.
    let linkedBytes: [String: Int64]
    let modified: Date
    let fingerprint: String
    let protection: String?
    var project: String?
    var discovery: String?

    // Encode the path once per scan. Linux filenames can have distinct bytes
    // even when their Unicode representations compare equal in Swift.
    let id: String

    init(target: AITarget, tool: String, kind: AIKind, path: String, bytes: Int64, modified: Date,
         fingerprint: String, protection: String?, project: String? = nil, discovery: String? = nil,
         linkedBytes: [String: Int64] = [:]) {
        self.target = target
        self.tool = tool
        self.kind = kind
        self.path = path
        self.bytes = bytes
        self.linkedBytes = linkedBytes
        self.modified = modified
        self.fingerprint = fingerprint
        self.protection = protection
        self.project = project
        self.discovery = discovery
        self.id = target.id + ":" + Data(path.utf8).base64EncodedString()
    }

    var ageEligibleAt: Date { modified.addingTimeInterval(3600) }
    var blockedReason: String? { blockedReason(at: .now) }

    func blockedReason(at now: Date) -> String? {
        if let protection { return protection }
        if now < ageEligibleAt { return "Modified within the last hour" }
        return nil
    }
}

// Attribute shared storage once per result set, consistently across tools and categories.
// Keep individual sizes intact for standalone rows, filtered selections and revalidation.
struct AIAllocation {
    private var owners: [String: String] = [:]

    init(_ items: [AIItem]) {
        for item in items where !item.linkedBytes.isEmpty {
            for key in item.linkedBytes.keys {
                owners[key] = min(owners[key] ?? item.id, item.id)
            }
        }
    }

    func bytes(for item: AIItem) -> Int64 {
        item.linkedBytes.reduce(item.bytes) { size, link in
            owners[link.key] == item.id ? size : size - link.value
        }
    }

    func total(_ items: [AIItem]) -> Int64 {
        items.reduce(0) { sum, item in sum + min(Int64.max - sum, bytes(for: item)) }
    }
}

struct AIReport: Hashable, Sendable {
    let target: AITarget
    var items: [AIItem] = []
    var warnings: [String] = []
    var coverage: [AICoverage] = []
}

struct AICoverage: Hashable, Sendable {
    enum State: String, Sendable { case checked, excluded, denied, limited, unavailable }
    let path: String
    let state: State
    let detail: String
}
