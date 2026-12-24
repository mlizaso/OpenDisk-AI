# OpenDisk AI

OpenDisk AI extends [OpenDisk](https://github.com/137137137/OpenDisk) with a cleanup view for the files that ChatGPT, Codex, Claude and other AI tools leave on your Mac and in running Docker containers. It keeps OpenDisk’s disk scanner, interactive rings, search, Quick Look, incremental rescans, volume picker and Collector.

An agent can finish a task and leave gigabytes in a temporary workspace. OpenDisk AI shows where that space went, separates cached data from conversations and generated files, and lets you review individual paths before removing anything.

## Run on macOS

Use macOS 15 or later and Xcode 26 or later. Open `OpenDisk.xcodeproj`, select **OpenDisk** and press Run. The command-line build uses the same scheme.

```sh
git clone https://github.com/mlizaso/OpenDisk-AI.git
cd OpenDisk-AI
xcodebuild -project OpenDisk.xcodeproj -scheme OpenDisk \
  -configuration Release -derivedDataPath build \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
open "build/Build/Products/Release/OpenDisk AI.app"
```

The app builds with Apple frameworks alone. This fork has its own application identifier and no update feed. Local builds use ad hoc signing and do not move themselves into Applications. To install the app, drag it there yourself. The separate sandboxed **OpenDisk MAS** scheme retains the original folder-grant workflow and only provides disk analysis.

## Find AI data

1. **AI Cleanup** checks known locations on launch. Click **Rescan** to update the Mac inventory and refresh the list of running containers.
2. Choose **Deep scan** to search the accessible startup disk and nested Docker project folders for additional tool directories, project-local history and renamed workspaces. An agent folder with paired `scratch` and `worktrees` directories can be recognized even if the parent has a custom name. Ambiguous matches are shown for inspection only. Use **Scan coverage** to check exclusions and limits.
3. Choose **This Mac**, **Docker** or a container. Click a chart segment or a category to filter the results. Expand a source to check individual paths, sizes, modification dates and protection reasons. On the Mac, the magnifier reveals an item in Finder.
4. Check the items to remove. A group checkbox selects eligible items in the current filtered group. Selections persist across filters and locations. **Review selection** lists everything selected, including hidden rows. Cancel to leave all files in place.
5. Close affected apps and stop any jobs writing to those paths. Confirm to start cleanup. Check the results for changes, failures or uncertain outcomes. The inventory refreshes after cleanup.

The chart shows allocated bytes found, including protected items. Totals count hard-linked storage once per Mac or container, even across tools and categories. Individual rows show the size of each item on its own. Clones, links outside the selection, Docker layers and Trash can make the space actually recovered smaller.

### Plan a cleanup

Use **Filters** or press **Command-F** to search. The Conservative profile shows caches and logs at least 30 days old. Balanced includes caches and logs at least a week old plus scratch and sessions at least 30 days old. Inactive workspaces uses modification time as a hint. Custom lets you combine age in days, minimum size in MB, categories and a tool. The app remembers your filters. No profile selects or removes files automatically.

Control-click a row to always keep its path or project. A project rule remembers scratch paths it sees until you remove the rule, even if a second worktree later makes the project name ambiguous. Manage exceptions under **Always keep**. The eligibility total updates as items reach age thresholds and when the Mac wakes. The footer flags selections outside the current view. You can uncheck paths or keep all Docker items in the final review. Cancelling review leaves the original selection intact.

### Understand the inventory

| Sidebar | What it shows |
| --- | --- |
| Projects | Related sessions, temporary work, worktrees and caches by project, tool and location. Names come from paths and repository markers. Unrelated repositories with the same name may be grouped together. |
| What grew? | Per-tool changes since the previous comparable scan or a saved reading at least seven days earlier. Each scan mode, set of extra Mac folders and set of excluded paths has a separate baseline. Offline and incomplete targets never count as zero. |
| Model manager | Local model files, versions, shared storage, incomplete downloads and estimated exclusive space where known. Container models show inventory totals. Model management here is read-only. |
| Duplicates | Suggestions based on name, category and size are informational. **Verify Mac files** reads eligible individual Mac files of matching lengths, including sessions, to compare SHA-256 hashes locally. Folders, protected items and containers are excluded from verification. Hard links count once. During the current scan, selection preserves one verified copy and cleanup checks that an unchanged copy will remain. No hashes or contents are saved. |
| Scan coverage | Per-location status, limits, exclusions and retries. Add folders and external drives for read-only discovery on future scans. **Export summary** writes aggregate JSON without file paths, project names, container identifiers, free-form warnings or contents. |

**Settings** offers a menu bar monitor, hourly checks while the app runs and growth notifications. These three options start off. Hourly checks use regular scans and pause while a deep inventory is displayed, a review panel is open, a scan or cleanup is in progress, or items are selected. Alerts sum positive increases across comparable locations.

History stores times and tool totals locally under a hashed identifier for each of the 256 most recent scan scopes. It keeps the first reading of each UTC day and the last two scans for up to 30 days. Turn history off to clear it. Saved folders and keep rules are separate local preferences.

### Coverage

| Source | Examples |
| --- | --- |
| ChatGPT and Codex | Desktop caches and logs, Codex session JSONL files, temporary files, generated images, shell snapshots and backups |
| Claude and Claude Code | Desktop caches, project transcripts, history, debug logs, snapshots and temporary workspaces |
| Other assistants | Gemini CLI, GitHub Copilot CLI, Cursor, Windsurf, Aider, Continue, OpenCode, Cline and Roo Code |
| Agent workspaces | Per-session temporary folders, scratch data, Codex and Claude worktrees, and recognizable workspace structures |
| Local model tools | Ollama, LM Studio, Hugging Face, Whisper and PyTorch downloads |

The [location catalog](OpenDisk/Models/AIInventory.swift) defines the exact matches. See the storage notes for [Claude Code](https://code.claude.com/docs/en/how-claude-code-works), [Copilot CLI](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-config-dir-reference), [Gemini CLI](https://geminicli.com/docs/cli/auto-memory/) and [OpenCode](https://opencode.ai/docs/cli/providers/). Some databases contain account state, and some files are the only copy of a conversation or generated result. Sensitive mixed stores and uncertain matches stay read-only.

The inventory includes recognized Codex and OpenCode databases and their SQLite companion files (`-wal`, `-shm` and `-journal`). These files stay read-only even inside a larger cleanup item. Both platforms also report dedicated Codex and Claude worktrees and the Code Cache and GPUCache folders under `.config` for Claude, Cursor and Windsurf as read-only.

On Mac, **Deep scan** also looks for standalone copies of those database files and renamed tool homes. It recognizes a Codex home by a known database or companion alongside `sessions` or `archived_sessions`. For Claude Code it looks for `history.jsonl`, `projects` and `file-history` together. Only matching catalog entries are shown, and these extra matches stay read-only.

Discovery uses file and directory metadata. The model manager can read bounded Ollama manifests and inspect Hugging Face snapshot links to identify shared blobs. The app does not read prompts to infer a file’s origin, contact an AI service, or delete cloud history. A custom location without a recognizable name or structure can be missed. Environment overrides such as `CODEX_HOME`, `CLAUDE_CONFIG_DIR` and `XDG_CACHE_HOME` must be visible to the process. **Settings** checks a sample of protected paths. macOS permissions, inaccessible users, symlinks and volume boundaries limit what can be measured.

In project directories, markers such as `AGENTS.md`, `CLAUDE.md` and `GEMINI.md` help identify workspaces. OpenDisk AI does not offer these instructions for deletion. It can report Cursor workspaces and project build caches as read-only context. Swift, Turborepo and pytest caches require both a project marker and the corresponding build manifest. These caches may also come from non-AI work.

### Docker and Linux

Docker is optional. The Mac app uses the Docker CLI with the current local Unix-socket context to list running containers. It uses their full IDs and runs a metadata scan inside each container with its configured user. It checks `/root`, `/home/*`, the process home, temporary locations and supported tool overrides. The app never starts stopped containers or prunes images, volumes or build caches.

Under `/tmp`, the inventory includes numbered Codex, Claude and AppTec Agent workspaces. It also looks for paired `scratch` and `worktrees` folders inside renamed or hidden groups and reports the scratch folder once. This search checks up to six levels and 4,096 directories per container. **Scan notes** reports when a limit is reached. Partially measured folders show only the bytes observed and stay read-only.

Images need a compatible Linux `/bin/sh`, `/proc/self/mountinfo` and common tools such as `find`, `stat` and `sha256sum`. Directory removal also uses `base64` and `xargs`. Unavailable containers stay listed with a warning. Rules crossing mounted storage are skipped. Use this feature only with containers you trust.

The container scanner also checks the configured working directory and up to 256 direct subdirectories per root under `/workspace`, `/workspaces` and `/projects`. **Deep scan** searches up to six levels and 4,096 directories per root, including hidden projects. Project discoveries are read-only. Bind mounts, temporary filesystems and Docker volumes appear as exclusions and contribute no extra bytes. Completed batches survive CLI timeouts or output limits as read-only results. **Rescan container** retries that target in the same mode. Unchanged eligible selections persist and other locations remain untouched.

### Removal behavior

- **Mac AI cleanup** moves reviewed items to the Trash. You can restore them before emptying it.
- **Docker cleanup is permanent.** There is no container Trash. Cleanup rechecks metadata and mount boundaries, then removes checked paths. A writer can still change a path between a check and the filesystem operation. If an operation times out, verify the container before retrying.
- **Disk Analyzer** uses OpenDisk’s separate Collector. Its confirmed deletion is permanent, including the contents of selected folders. It does not apply AI-specific age or keep rules. Collector checks nested entries when a folder is queued and again before deletion. Changed or unreadable folders require fresh review. Stop active writers first, as files can still change after the final check. Recognized model stores and other costly downloads start unchecked. Search excludes queued paths before choosing the largest 500 matches.

AI cleanup protects items changed in the last hour, detected Git worktrees and incomplete results. Age alone cannot tell whether a session is in use. Review the paths, especially before removing conversations, scratch work or models.

## Test

```sh
xcodebuild -project OpenDisk.xcodeproj -scheme OpenDisk \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

The UI tests need an interactive macOS session with permission to automate the app. For unit tests only, add `-only-testing:OpenDiskTests`. The Xcode suite uses disposable filesystem fixtures and an isolated Docker CLI double. No Docker daemon is required for that suite.

For the Linux integration check, run `sh IntegrationTests/test-docker.sh` with a local Docker engine and an existing `ubuntu:22.04` image. It creates one disposable container with networking disabled and no host folders mounted, verifies both scan modes and stops the container.

## Contributing

Include the macOS version, the affected tool and a minimal example of the directory layout. Replace private paths, container names and identifiers with synthetic examples. Do not attach transcripts, credentials or raw scan results. New cleanup rules should include a positive match, an unrelated file that survives and a test for changes between scan and removal.

## Credits and license

Based on the local OpenDisk source at `5c500cd`, originally by [137137137](https://github.com/137137137/OpenDisk). The upstream [MIT license](LICENSE) and attribution are retained. This is an independent extension. It does not distribute or install official OpenDisk updates.
