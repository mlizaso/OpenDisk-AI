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

1. **AI Cleanup** checks known locations on launch. In **Settings**, turn off automatic scanning or exclude Docker for Mac-only scans. Use **Scan** or **Rescan** to update the inventory.
2. Choose **Deep scan** to search the accessible startup disk and nested Docker project folders for additional tool directories, project-local history and renamed workspaces. An agent folder with paired `scratch` and `worktrees` directories can be recognized even if the parent has a custom name. Ambiguous matches are shown for inspection only. Use **Scan coverage** to check exclusions and limits.
3. Choose **This Mac**, **Docker** or a container. Click a chart segment or a category to filter the results. Expand a source and click the information icon to see the full path, match reason, project, size, modification time and cleanup status. On the Mac, the magnifier reveals an item in Finder.
4. Check the items to remove. A group checkbox selects eligible items in the current filtered group. Selections persist across filters and locations. **Review selection** lists everything selected, including hidden rows. Cancel to leave all files in place.
5. Close affected apps and stop any jobs writing to those paths. Confirm to start cleanup. **Stop after current item** finishes the current operation and skips the rest. The inventory refreshes after cleanup. Use **Last cleanup** to inspect failed or skipped paths. The receipt also flags completed paths that appear again in the current inventory, for example a log recreated by a running app. It leaves new files unselected.

The chart shows allocated bytes found, including protected items. Totals count hard-linked storage once per Mac or container, even across tools and categories. Individual rows show the size of each item on its own. Clones, links outside the selection, Docker layers and Trash can make the space actually recovered smaller.

### Plan a cleanup

Use **Command-F** to search by path, project, tool, category, container or image. Combine words such as `docker codex demo` to require all three in the same result. Enclose the entire search in double quotes to match a phrase. A pasted absolute path searches only file paths and preserves spaces, including at the end of the name. Start with `~/` to search inside your Mac home folder, for example `~/.codex/log/`.

Sort results by size, modification date or name. Choose a profile in **Filters**.

| Profile | What appears |
| --- | --- |
| Recent activity | Items modified within the last 24 hours, 7 days or 30 days. Older results leave this view automatically. Rescan to find new files. |
| Conservative | Caches and logs at least 30 days old. |
| Balanced | Caches and logs at least a week old, plus scratch and sessions at least 30 days old. |
| Inactive workspaces | Scratch and sessions untouched for 30 days. Age alone cannot establish whether someone still needs a workspace. |
| Custom | Combine age in days, minimum size in MB, categories and a tool. |

Filter by cleanup status to see eligible items, protected items or only your **Always keep** matches. The app remembers your filters and lets you save named presets. No profile selects or removes files automatically.

Control-click a row to keep its path or project. You can also add Mac files and folders directly under **Always keep**. This protects a kept folder's contents and any cleanup item containing a kept path. A project rule remembers scratch paths it sees until you remove the rule, even if a second worktree later makes the project name ambiguous. Unreadable saved rules pause AI cleanup until you recover or reset them.

The eligibility total updates as items reach age thresholds and when the Mac wakes. Use the **eligible here** menu to select eligible results across groups or deselect visible results. The footer flags selections outside the current view. In **Review selection**, search the whole selection, uncheck individual paths, or exclude Docker from this cleanup. **Exclude category** drops an entire category from the review across all locations, even when a search is active. If the search hides any selected items, show them or exclude them before confirming. Cancelling review leaves the original selection intact.

### Understand the inventory

| Sidebar | What it shows |
| --- | --- |
| Projects | Search by project name, tool or location. Expand a project and choose **View source** to inspect just one tool, category and location. Unrelated repositories with the same name may be grouped together. |
| What grew? | A chart of local readings and per-tool changes since the previous comparable scan or a reading at least 1, 7 or 14 days earlier. Scan mode, extra Mac folders, configured Mac tool locations and excluded paths affect the baseline. Offline and incomplete targets never count as zero. |
| Model manager | Local model files, versions, shared storage, incomplete downloads and estimated exclusive space where known. Container models show inventory totals. Model management here is read-only. |
| Duplicates | Suggestions match name, category and size. **Verify Mac files** compares eligible Mac files of matching length using local SHA-256 hashes. Search before verification to limit which files can be read. Matching suggestions show siblings for context. Only matching files are verified. You can exclude sessions. Folders, protected items and containers are excluded. Hard links count once. **Select all but newest** keeps the latest verified copy. Cleanup rechecks that an unchanged copy will remain. No hashes or contents are saved. |
| Scan coverage | Search limits and exclusions, view matching paths and add folders or external drives for read-only discovery. **Export summary** writes scan mode, Docker discovery status, coverage counts and category totals by platform. The JSON omits paths, project names, container identifiers, warning text and contents. |

For a focused check, open **Scan coverage**, add folders or drives and choose **Scan added folders only**. This read-only scan replaces the displayed results, skips the usual Mac and Docker locations, and has its own growth history. It needs an empty cleanup selection. Choose **Regular scan** to return to normal discovery. Uncheck a saved folder to pause it for future scans. Another selected parent, a standard tool location or a deep scan can still cover the same files.

**Rescan Mac** keeps Docker results and selections. **Refresh Docker** finds running containers again and keeps the Mac results and selections. Review or clear selections on the side being refreshed first. Stopping a scan keeps available measurements from unfinished locations read-only. Retry unfinished locations in **Scan coverage**. Opening results from a project, a growth row or a scanned folder temporarily pauses saved filters. Clear the focused result to resume them.

Use **Skip in scans** in Scan coverage to hide a container's current results and skip future checks inside it. This leaves the container running. The app remembers a hash of the full container ID across renames. A replacement with the same name has a new ID. Choose **Include next time** and refresh Docker to scan a skipped container again. **Clear all skips** also clears saved choices for stopped containers. Exported summaries include the count of skipped containers.

If the app can’t read saved folder choices, it pauses the added folders until you check them again. If it can’t read saved container skips, it disables Docker scans. Turning Docker back on clears the unreadable list and includes all running containers.

**Settings** offers a menu bar monitor, hourly checks while the app runs and growth notifications. These three options start off. Hourly checks use regular scans and pause while a deep or folder-only inventory is displayed, a review panel is open, a scan or cleanup is in progress, or items are selected. Alerts sum positive increases across comparable locations.

To compare individual paths, open **What grew? → File changes** and choose **Pin current scan**. Rescan the same locations and return to this tab. New, larger, smaller and missing paths appear in order of the size difference. A rename can appear as a missing path plus a new one. The net change counts hard links once across each comparable location and stays the same when you filter the list. **View current items** opens matching paths without selecting them. The pin stays in memory until you unpin, turn off history or quit. Incomplete or differently scoped locations are skipped.

**Project changes** uses the same pin to compare project totals within each location. A project on the Mac and one with the same name in Docker appear separately. Each shared file counts toward one project. Removing a hard link can change which project gets those bytes without changing the net total.

History stores times and tool totals locally under a hashed identifier for each of the 256 most recent scan scopes. It keeps the first reading of each UTC day and the last two scans for up to 30 days. The expanded catalog in version 1.4 starts a new baseline so newly detected files do not trigger growth alerts on upgrade. Turn history off to clear it. Saved folders and keep rules are separate local preferences.

### Coverage

| Source | Examples |
| --- | --- |
| ChatGPT and Codex | Desktop caches and logs, Codex session JSONL files, temporary files, generated images, shell snapshots and backups |
| Claude and Claude Code | Desktop caches, project transcripts, history, debug logs, snapshots and temporary workspaces |
| Other assistants and editors | Gemini CLI, Antigravity, OpenClaw, GitHub Copilot, Cursor, Windsurf, Aider, Continue, OpenCode, Cline, Roo Code, Kilo Code, VS Code and VS Code Insiders |
| Agent workspaces | Per-session temporary folders, scratch data, Codex and Claude worktrees, and recognizable workspace structures |
| Local model tools | Ollama, LM Studio, Hugging Face, llama.cpp, ModelScope, Whisper and PyTorch downloads, plus vLLM compilation caches |

The [location catalog](OpenDisk/Models/AIInventory.swift) defines the exact matches. See the storage notes for [Claude Code](https://code.claude.com/docs/en/how-claude-code-works), [Copilot CLI](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-config-dir-reference), [Gemini CLI](https://geminicli.com/docs/cli/auto-memory/) and [OpenCode](https://opencode.ai/docs/cli/providers/). Some databases contain account state, and some files are the only copy of a conversation or generated result. Sensitive mixed stores and uncertain matches stay read-only.

The inventory includes recognized Codex, OpenCode and [GitHub Copilot CLI](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-config-dir-reference) databases and their SQLite companion files (`-wal`, `-shm` and `-journal`). These files stay read-only even inside a larger cleanup item. The scanner also reports Copilot command history and platform caches. Both platforms report dedicated Codex and Claude worktrees and the Code Cache and GPUCache folders under `.config` for Claude, Cursor and Windsurf as read-only.

Both platforms report [OpenClaw](https://docs.openclaw.ai/concepts/agent) session folders and agent SQLite files under `.openclaw/agents/<agent>`. They also recognize [Antigravity](https://antigravity.google/docs/hooks/) brain directories under `.gemini`. These results stay read-only. [Gemini CLI checkpoints](https://geminicli.com/docs/cli/checkpointing/) can share `.gemini/tmp` with other data, so AI Cleanup now protects that whole location.

On Mac and in Docker project roots, **Deep scan** also looks for standalone Codex and OpenCode database files and renamed tool homes. It recognizes a Codex home by a known database or companion alongside `sessions` or `archived_sessions`. For Claude Code it looks for `history.jsonl`, `projects` and `file-history` together. Only matching catalog entries are shown, and these extra matches stay read-only.

The scanner checks dedicated chat and editing sessions, Copilot transcripts, resources and debug logs in [VS Code and VS Code Server workspaces](https://github.com/microsoft/AI-Engineering-Coach/blob/main/README.extension.md#supported-harnesses), including Insiders. Mac and Docker scans also check Cursor, Cursor Server and Windsurf. Dedicated global folders can include transferred chats, chats without a workspace, Cline, Roo Code and [Kilo Code tasks](https://github.com/Kilo-Org/kilocode/issues/1506). Generic editor state stays outside the catalog. New editor matches are read-only.

The **Caches** category includes [Hugging Face datasets](https://huggingface.co/docs/datasets/cache), [assets and Xet transfer data](https://huggingface.co/docs/huggingface_hub/main/en/package_reference/environment_variables) and the [vLLM compilation cache](https://docs.vllm.ai/en/latest/design/torch_compile/). These folders may contain staged uploads or costly work and stay read-only. Both platforms also protect archived Copilot CLI sessions and saved Claude Code tool results.

The scanner reports [llama.cpp downloads](https://github.com/ggml-org/llama.cpp/blob/master/common/common.cpp#L924-L943) in `~/Library/Caches/llama.cpp` on Mac and `~/.cache/llama.cpp` on either platform. It also checks the [ModelScope hub](https://github.com/modelscope/modelscope_hub/blob/main/src/modelscope_hub/_download.py#L1640-L1648) under `~/.cache/modelscope/hub` for models and datasets. These locations stay read-only in AI Cleanup.

For loose model files, add a Mac folder or choose **Deep scan**. Mac and Docker project scans can recognize standalone `.gguf` and `.safetensors` files by extension. These matches stay read-only and appear under **Model manager → Standalone**. Their contents are not verified. When model files are already counted in a larger scratch folder, the folder stays protected. Docker checks up to 4,096 standalone model files per project root in Deep mode, separately from its directory limit.

In **Model manager**, choose **Split files** to group names such as `model-00001-of-00003.gguf` by location, folder and expected part count. Unseen parts may be outside the scan. **Unlisted blobs** shows the size of regular single-link blob files outside the tags in a verified standard Mac Ollama store. Active downloads or other tools may still use them. These bytes never contribute to the savings estimate. Folder-only and container scans show inventory without opening manifests.

Discovery uses file and directory metadata. The model manager can read bounded Ollama manifests and inspect Hugging Face snapshot links to identify shared blobs. The app does not read prompts to infer a file’s origin, contact an AI service, or delete cloud history. A custom location without a recognizable name or structure can be missed. **Settings** checks a sample of protected paths. macOS permissions, inaccessible users, symlinks and volume boundaries limit what can be measured.

The scanner recognizes `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `XDG_CACHE_HOME`, `XDG_DATA_HOME`, `HF_HOME`, `TORCH_HOME`, `OLLAMA_MODELS` and `HF_HUB_CACHE`. It also checks dedicated data under [`COPILOT_HOME`](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-config-dir-reference), [`OPENCLAW_STATE_DIR`](https://docs.openclaw.ai/help/environment) and [`VLLM_CACHE_ROOT`](https://docs.vllm.ai/en/latest/configuration/env_vars/). These overrides need absolute paths available to the scanning process. A Finder launch may lack your shell settings. You can add a project or drive in **Scan coverage**. Configured model stores can share a directory, so the scanner looks for named entries such as Ollama manifests and Hugging Face repositories.

Project markers include `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, [Codex overrides](https://developers.openai.com/codex/guides/agents-md/), [local Claude instructions](https://code.claude.com/docs/en/memory), [VS Code prompts](https://code.visualstudio.com/docs/copilot/customization/prompt-files) and [custom agents](https://code.visualstudio.com/docs/copilot/customization/custom-agents). OpenDisk AI does not offer these instructions for deletion. It can report Cursor workspaces and project build caches as read-only context. Swift, Turborepo, pytest, [mypy](https://mypy.readthedocs.io/en/stable/command_line.html) and [Ruff](https://docs.astral.sh/ruff/settings/) caches require both a project marker and the corresponding manifest. Other development work can also contribute to these caches.

### Docker and Linux

Docker is optional. The Mac app uses the Docker CLI with the current local Unix-socket context to list running containers. It uses their full IDs and runs a metadata scan inside each container with its configured user. It checks `/root`, `/home/*`, the process home, temporary locations and supported tool overrides. The app never starts stopped containers or prunes images, volumes or build caches.

Under `/tmp`, the inventory includes numbered Codex, Claude and AppTec Agent workspaces. It also looks for paired `scratch` and `worktrees` folders inside renamed or hidden groups and reports the scratch folder once. This search checks up to six levels and 4,096 directories per container. **Scan notes** reports when a limit is reached. Partially measured folders show only the bytes observed and stay read-only.

Images need a compatible Linux `/bin/sh`, `/proc/self/mountinfo` and common tools such as `find` and `stat`. Without `sha256sum` the scanner reports measurements for review only. Directory removal also uses `base64` and `xargs`. Unavailable containers stay listed with a warning. Mounts are excluded, and measured siblings of a skipped mount stay read-only. Use this feature only with containers you trust.

The container scanner checks the configured working directory and common project roots under `/app`, `/src`, `/code`, `/workspace`, `/workspaces` and `/projects`. A regular scan visits up to 256 direct subdirectories per project root. **Deep scan** searches up to six levels and 4,096 directories per root, including hidden projects. Project discoveries are read-only. Bind mounts, temporary filesystems and Docker volumes appear as exclusions and contribute no extra bytes. Completed batches survive CLI timeouts or output limits as read-only results. **Rescan container** retries that target in the same mode. Unchanged eligible selections persist and other locations remain untouched.

### Explore a disk

In **Disk Analyzer**, open a folder and choose **Largest Files** to see the largest files beneath it. Switch between **This folder** and **Entire scan**, filter by minimum size on disk, or choose **Incomplete** to find folders that could not be fully read. Paste an absolute path or a path starting with `~/` to find one specific scanned entry. The list shows up to 500 matches and omits queued paths.

The first refresh after upgrading may take longer while the app rebuilds its local disk cache. Later refreshes check the scanned folder's identity before reusing a saved tree. If the snapshot changes during the check, Disk Analyzer falls back to a fresh scan. Where the volume supplies file IDs, Collector also checks them before queuing a file. This catches replacements even when the new file occupies the same space.

### Removal behavior

- **Mac AI cleanup** moves reviewed items to the Trash. You can restore them before emptying it.
- **Docker cleanup is permanent.** There is no container Trash. Cleanup rechecks metadata and mount boundaries, then removes checked paths. A writer can still change a path between a check and the filesystem operation. If an operation times out, verify the container before retrying.
- **Disk Analyzer** uses OpenDisk’s separate Collector. Its confirmed deletion is permanent. It does not apply AI-specific age or keep rules. Collector checks folders against the inventory captured when queued and removes only reviewed entries. Changed or unreadable folders require fresh review. Check partial results before retrying. Stop active writers first, as files can still change after the final check. Recognized standard model stores, standalone weights, Hugging Face datasets and Xet caches, folders containing them and other costly downloads start unchecked. Custom model locations can be missed.

AI cleanup protects items changed in the last hour, detected Git worktrees and incomplete results. Age alone cannot tell whether a session is in use. Review the paths, especially before removing conversations, scratch work or models.

## Test

For command-line tests without launching the application, use Swift Package Manager. The optional scale run uses generated projects, transcripts and results.

```sh
swift test
env OPENDISK_SCALE=1 swift test -c release --filter AIInventoryScaleTests
```

For the full Xcode suite including UI automation, use an interactive test session.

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
