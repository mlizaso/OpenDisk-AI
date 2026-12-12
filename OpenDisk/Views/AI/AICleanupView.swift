import SwiftUI

struct AICleanupView: View {
    let workspace: AIWorkspace
    let disk: DeviceInfo?
    let openDisks: () -> Void

    @State private var filter: AIKind?
    @State private var reviewing = false
    @State private var showingNotices = false
    @State private var showingReceipt = false
    @State private var confirmScan = false
    @State private var requestedDeepScan = false

    var body: some View {
        let items = workspace.visibleItems
        HStack(spacing: 0) {
            AISidebar(workspace: workspace, disk: disk, openDisks: openDisks)
            Divider()
            VStack(spacing: 0) {
                header(items)
                    .padding(.horizontal, 30)
                    .padding(.top, 16).padding(.bottom, 22)
                if items.isEmpty {
                    empty
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    AIStorageChart(items: items, filter: $filter)
                        .padding(.horizontal, 30)
                    AIItemList(workspace: workspace, items: items, filter: $filter)
                        .padding(.top, 25)
                        .padding(.horizontal, 30)
                }
                Divider()
                footer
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
            if workspace.lastScan == nil && !workspace.cancelled && !OpenDiskApp.isTesting { workspace.start() }
        }
        .onChange(of: workspace.scope) { filter = nil }
        .onChange(of: workspace.scanning) {
            if workspace.scanning { filter = nil }
        }
        .onChange(of: workspace.removalCount) { before, after in
            if before > 0 && after == 0 { showingReceipt = true }
        }
        .sheet(isPresented: $reviewing) {
            AIReviewSheet(items: workspace.chosen, confirm: workspace.clean)
        }
        .sheet(isPresented: $showingReceipt) {
            AIReceiptSheet(receipts: workspace.receipts)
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

    private func header(_ items: [AIItem]) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(heading)
                    .font(.system(size: 27, weight: .bold))
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 7) {
                    if workspace.removalCount > 0 {
                        Text("Cleaning \(workspace.receipts.count) of \(workspace.removalCount)…")
                    } else if workspace.scanning {
                        ProgressView().controlSize(.small)
                        if workspace.deepScan && workspace.reports[.mac] == nil {
                            Text("Deep scan · \(workspace.foldersChecked.formatted()) folders · \(workspace.reports.count) containers checked")
                        } else {
                            Text(workspace.discovering ? "Finding containers…" :
                                 "Scanning \(workspace.reports.count) of \(workspace.targets.count) locations…")
                        }
                    } else {
                        Text(items.count == 1 ? "1 item" : "\(items.count.formatted()) items")
                        Text("·")
                        if case .target(let target) = workspace.scope, let image = target.image {
                            Text(verbatim: "\(image)  ·  \(target.id.prefix(12))")
                                .textSelection(.enabled)
                        } else if workspace.scope == .target(.mac) {
                            Text("Local storage")
                        } else {
                            let count = workspace.targets.count - 1
                            if workspace.scope == .all { Text("This Mac +") }
                            Text(count == 1 ? "1 container" : "\(count) containers")
                        }
                        if let date = workspace.lastScan, !workspace.cancelled {
                            Text("·")
                            Text("\(workspace.deepScan ? "Deep scan" : "Scanned") \(date, format: .dateTime.hour().minute())")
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
            if workspace.scanning {
                Button("Stop scan", systemImage: "stop.circle", action: workspace.stop)
                    .controlSize(.large)
            } else {
                Button("Rescan", systemImage: "arrow.clockwise") { rescan(deep: false) }
                .keyboardShortcut("r")
                .controlSize(.large)
                .disabled(workspace.busy)
                .help("Scan known AI locations and all running Docker containers")
                Button("Deep scan", systemImage: "sparkle.magnifyingglass") { rescan(deep: true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(workspace.busy)
                    .help("Also look across the startup disk for relocated AI data and renamed agent folders")
            }
        }
    }

    @ViewBuilder
    private var empty: some View {
        if workspace.scanning {
            ProgressView("Looking for AI files…")
        } else if workspace.cancelled {
            ContentUnavailableView("Scan stopped", systemImage: "stop.circle",
                                   description: Text("Rescan to check all locations."))
        } else if workspace.scope == .containers && workspace.targets.count == 1 {
            ContentUnavailableView(workspace.dockerError == nil ? "No running containers" : "Docker unavailable",
                                   systemImage: "shippingbox",
                                   description: Text(workspace.dockerError ?? "Start a container, then rescan."))
        } else {
            let warning = workspace.targets.filter(workspace.scope.includes).compactMap {
                workspace.reports[$0]?.warnings.first
            }.first
            ContentUnavailableView(warning == nil ? "No AI files found" : "Scan incomplete",
                                   systemImage: warning == nil ? "sparkles" : "exclamationmark.triangle",
                                   description: Text(warning ?? "No files matched the supported AI locations."))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if workspace.selection.isEmpty {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.secondary)
                Text("Select items to review before cleanup.")
                    .foregroundStyle(.secondary)
                if !workspace.receipts.isEmpty && workspace.removalCount == 0 {
                    Button("Last cleanup") { showingReceipt = true }.buttonStyle(.link)
                }
            } else {
                Text("\(workspace.selection.count) selected")
                Text("·").foregroundStyle(.secondary)
                Text(ByteFormatter.formatFileSize(Array(workspace.selection.values).totalBytes)).bold()
                Button("Clear", action: workspace.clear).buttonStyle(.link)
            }
            Spacer()
            Button("Review selection", systemImage: "checklist") { reviewing = true }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(workspace.selection.isEmpty || workspace.busy)
        }
        .padding(.horizontal, 30)
        .frame(height: 65)
    }
}
