import SwiftUI

struct AICleanupView: View {
    @Bindable var workspace: AIWorkspace
    let disk: DeviceInfo?
    let openDisks: () -> Void

    @State private var results: AIResults?
    @State private var wakeRevision = 0
    @State private var chart: AIStorageChart.Snapshot?
    private struct Review: Identifiable {
        let id = UUID()
        let items: [AIItem]
    }
    @State private var review: Review?
    @State private var showingNotices = false
    @State private var showingReceipt = false
    @State private var confirmScan = false
    @State private var requestedDeepScan = false

    var body: some View {
        let request = AIResults.Request(workspace, wakeRevision: wakeRevision)
        let source = AIStorageChart.Source(revision: request.revision, scope: request.scope)
        let count = workspace.visibleCount
        HStack(spacing: 0) {
            AISidebar(workspace: workspace, disk: disk, openDisks: openDisks)
            Divider()
            VStack(spacing: 0) {
                header(count)
                    .padding(.horizontal, 30)
                    .padding(.top, 16).padding(.bottom, 22)
                if workspace.preferences.keep.isUnreadable {
                    Button { workspace.panel = .rules } label: {
                        Label("Cleanup paused. Review unreadable Always keep rules.", systemImage: "lock.trianglebadge.exclamationmark")
                    }
                    .buttonStyle(.link)
                    .padding(.bottom, 10)
                } else if workspace.preferences.notify, !workspace.busy, let message = workspace.growthNotice {
                    Button { workspace.panel = .history } label: {
                        Label(message, systemImage: "chart.line.uptrend.xyaxis")
                    }
                    .buttonStyle(.link)
                    .padding(.bottom, 10)
                }
                if count == 0 {
                    empty
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if let chart, chart.source == source {
                        AIStorageChart(groups: chart.groups, total: chart.total, filter: $workspace.category)
                            .padding(.horizontal, 30)
                    } else {
                        ProgressView("Summarizing storage…").frame(height: 212)
                    }
                    AIItemList(workspace: workspace, results: results?.request == request ? results : nil)
                        .padding(.top, 25)
                        .padding(.horizontal, 30)
                }
                Divider()
                footer(results?.request == request ? results : nil)
            }
            .background(Color(nsColor: .textBackgroundColor).ignoresSafeArea())
        }
        .frame(minWidth: 982, idealWidth: 1110, minHeight: 650, idealHeight: 748)
        .navigationTitle("OpenDisk AI")
        .toolbar(removing: .title)
        .toolbarVisibility(.visible, for: .windowToolbar)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .tint(.indigo)
        .onAppear {
            if !OpenDiskApp.isTesting { workspace.scanOnFirstAppearance() }
        }
        .task(id: source) {
            guard count > 0 else { chart = nil; return }
            guard chart?.source != source else { return }
            let items = workspace.visibleItems
            let prepared = await Task.detached(priority: .userInitiated) {
                AIStorageChart.Snapshot(source: source, items: items)
            }.value
            if !Task.isCancelled { chart = prepared }
        }
        .task(id: request) {
            if !request.query.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            let items = workspace.visibleItems
            while !Task.isCancelled {
                let filtered = await AIResults.prepare(items: items, request: request)
                guard !Task.isCancelled else { return }
                results = filtered
                guard let next = filtered.nextRefresh else { return }
                // Don't convert an arbitrarily large custom age to an unbounded sleep.
                let delay = min(86_400, max(0, next.timeIntervalSinceNow))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            wakeRevision &+= 1
        }
        .onChange(of: workspace.scope) { workspace.category = nil; workspace.search = "" }
        .onChange(of: workspace.preferences.history.pinned?.id) {
            if case .changes = workspace.focus { workspace.focus = nil }
        }
        .onChange(of: workspace.scanning) {
            if workspace.scanning && workspace.retrying == nil && !workspace.refreshingDocker { workspace.category = nil }
        }
        .onChange(of: workspace.removalCount) { before, after in
            if before > 0 && after == 0 { showingReceipt = true }
        }
        .sheet(item: $review) { snapshot in
            AIReviewSheet(original: snapshot.items) { workspace.cleanSubset($0, from: snapshot.items) }
        }
        .sheet(item: $workspace.panel) { panel in
            AIInsights(workspace: workspace, panel: panel)
        }
        .sheet(isPresented: $showingReceipt) {
            AIReceiptSheet(workspace: workspace)
        }
        .confirmationDialog("Clear the current selection and rescan?", isPresented: $confirmScan, titleVisibility: .visible) {
            Button("Clear selection and rescan") { workspace.start(deep: requestedDeepScan) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func rescan(deep: Bool) {
        requestedDeepScan = deep
        if workspace.selection.isEmpty { workspace.start(deep: deep) }
        else { confirmScan = true }
    }

    private var heading: String {
        switch workspace.scope {
        case .all: "AI Cleanup"
        case .target(let target): target.name
        case .containers: "Docker containers"
        }
    }

    private func header(_ count: Int) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(heading)
                    .font(.system(size: 27, weight: .bold))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 7) {
                    if workspace.removalCount > 0 {
                        ProgressView(value: Double(workspace.receipts.count), total: Double(workspace.removalCount))
                            .frame(width: 100)
                        Text("\(workspace.receipts.count) of \(workspace.removalCount) processed")
                    } else if workspace.scanning {
                        ProgressView().controlSize(.small)
                        if let target = workspace.retrying {
                            Text("Rescanning \(target.name)…")
                        } else if workspace.refreshingDocker {
                            Text(workspace.discovering ? "Finding containers…" :
                                "Checked \(workspace.reports.count - 1) of \(workspace.targets.count - 1) containers…")
                        } else if workspace.scanMode != .quick && workspace.reports[.mac] == nil {
                            Text("\(workspace.scanMode.title) · \(workspace.foldersChecked.formatted()) folders")
                            if workspace.scannedWithDocker == true {
                                Text("· \(workspace.reports.count) containers checked")
                            }
                        } else {
                            Text(workspace.discovering ? "Finding containers…" :
                                 "Scanning \(workspace.reports.count) of \(workspace.targets.count) locations…")
                        }
                    } else {
                        Text(count == 1 ? "1 item" : "\(count.formatted()) items")
                        Text("·")
                        if case .target(let target) = workspace.scope, let image = target.image {
                            Text(verbatim: "\(image)  ·  \(target.id.prefix(12))")
                                .textSelection(.enabled)
                        } else if workspace.scanMode == .folders && workspace.scope != .containers {
                            Text("Added folders only · Read-only")
                        } else if workspace.scope == .target(.mac) {
                            Text("Local storage")
                        } else {
                            if workspace.scope == .all { Text("This Mac +") }
                            Text(workspace.dockerStatus)
                        }
                        if let date = scanDate, !workspace.cancelled {
                            Text("·")
                            Text("Scanned \(date, format: .dateTime.hour().minute())")
                        }
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !workspace.notices.isEmpty {
                Button {
                    showingNotices.toggle()
                } label: {
                    Label("Scan notes", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingNotices) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Scan notes").font(.headline)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(Array(workspace.notices.enumerated()), id: \.offset) { _, notice in
                                    Text(notice).textSelection(.enabled)
                                }
                            }
                        }
                    }.padding().frame(width: 385, height: 240)
                }
            }
            if workspace.removalCount > 0 {
                Button(workspace.stoppingCleanup ? "Stopping…" : "Stop after current item",
                       systemImage: "stop.circle", action: workspace.stopCleanup)
                    .controlSize(.large)
                    .disabled(workspace.stoppingCleanup)
                    .help("Finish this item and skip all remaining items. Completed actions are not undone.")
            } else if workspace.scanning {
                Button("Stop scan", systemImage: "stop.circle", action: workspace.stop)
                    .controlSize(.large)
            } else {
                if case .target(let container) = workspace.scope, container != .mac {
                    Button("Rescan container", systemImage: "arrow.clockwise") { workspace.retry(container) }
                        .controlSize(.large).disabled(!workspace.canRetry(container))
                        .help("Keep other locations and recheck this container’s selection")
                }
                if workspace.scanMode == .folders {
                    Button("Rescan folders", systemImage: "folder", action: workspace.scanFolders)
                        .keyboardShortcut("r")
                        .controlSize(.large).disabled(!workspace.canScanFolders)
                }
                Button(workspace.scanMode == .folders ? "Regular scan" :
                       (workspace.lastScan == nil && !workspace.cancelled ? "Scan" : "Rescan"),
                       systemImage: "arrow.clockwise") { rescan(deep: false) }
                .keyboardShortcut(workspace.scanMode == .folders ? nil : KeyboardShortcut("r"))
                .controlSize(.large)
                .disabled(workspace.busy)
                .help(workspace.preferences.includeDocker ? "Scan known AI locations and running Docker containers" :
                          "Scan known AI locations on this Mac")
                Button("Deep scan", systemImage: "sparkle.magnifyingglass") { rescan(deep: true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(workspace.busy)
                    .help(workspace.preferences.includeDocker ? "Also search the startup disk and nested Docker workspaces" :
                              "Also search the startup disk for relocated AI data")
            }
        }
    }

    private var scanDate: Date? {
        if case .target(let target) = workspace.scope { return workspace.checkedAt[target] }
        if workspace.scope == .containers { return workspace.checkedDockerAt }
        return workspace.lastScan
    }

    @ViewBuilder
    private var empty: some View {
        if workspace.scanning {
            ProgressView("Looking for AI files…")
        } else if workspace.cancelled {
            ContentUnavailableView("Scan stopped", systemImage: "stop.circle",
                                   description: Text("Rescan to check all locations."))
        } else if workspace.lastScan == nil {
            ContentUnavailableView("Ready to scan", systemImage: "magnifyingglass",
                                   description: Text("Choose Scan for known AI locations or Deep scan to look for relocated workspaces."))
        } else if workspace.scope == .containers && workspace.scannedWithDocker == false {
            ContentUnavailableView("Docker excluded", systemImage: "shippingbox",
                                   description: Text("Enable Docker in Scan coverage and start a regular or deep scan."))
        } else if workspace.scope == .containers && workspace.targets.count == 1 {
            ContentUnavailableView {
                Label(workspace.dockerStatus, systemImage: "shippingbox")
            } description: {
                Text(workspace.dockerError ?? (workspace.skippedContainers.isEmpty ?
                    "Start a container, then refresh Docker." : "Review skipped containers in Scan coverage, then refresh Docker."))
            } actions: {
                if !workspace.skippedContainers.isEmpty {
                    Button("Scan coverage") { workspace.panel = .coverage }
                }
                Button("Refresh Docker", action: workspace.refreshDocker).disabled(!workspace.canRefreshDocker)
            }
        } else {
            let warning = workspace.visibleWarning
            ContentUnavailableView(warning == nil ? "No AI files found" : "Scan incomplete",
                                   systemImage: warning == nil ? "sparkles" : "exclamationmark.triangle",
                                   description: Text(warning ?? "No files matched the supported AI locations."))
        }
    }

    private func footer(_ filtered: AIResults?) -> some View {
        HStack(spacing: 10) {
            if let filtered {
                Menu {
                    Button("Select \(filtered.eligibleIDs.count) eligible here") {
                        workspace.selectVisible(filtered, enabled: true)
                    }.disabled(filtered.eligibleIDs.isEmpty)
                    Button("Deselect visible items") {
                        workspace.selectVisible(filtered, enabled: false)
                    }.disabled(workspace.selection.keys.allSatisfy { !filtered.visibleIDs.contains($0) })
                } label: {
                    Label("\(ByteFormatter.formatFileSize(filtered.eligibleBytes)) eligible here",
                          systemImage: "checklist")
                }
                .fixedSize()
                .disabled(workspace.busy)
                .help("Select or deselect matching items across groups. Hidden selections stay unchanged.")
            }
            if workspace.selection.isEmpty {
                if filtered == nil {
                    Label("Review before cleanup", systemImage: "checkmark.shield").foregroundStyle(.secondary)
                }
                if !workspace.receipts.isEmpty && workspace.removalCount == 0 {
                    Button("Last cleanup") { showingReceipt = true }.buttonStyle(.link)
                }
            } else {
                Text("\(workspace.selection.count) selected")
                if let filtered {
                    let hidden = workspace.selection.keys.filter { !filtered.visibleIDs.contains($0) }.count
                    if hidden > 0 { Text("\(hidden) hidden").foregroundStyle(.orange) }
                }
                Text("·").foregroundStyle(.secondary)
                Text(ByteFormatter.formatFileSize(workspace.selectionBytes)).bold()
                Button("Clear", action: workspace.clear).buttonStyle(.link)
            }
            Spacer()
            Button("Review selection", systemImage: "checklist") {
                review = Review(items: workspace.chosen)
            }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(workspace.selection.isEmpty || workspace.busy)
        }
        .padding(.horizontal, 30)
        .frame(height: 65)
    }
}
