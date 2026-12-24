import SwiftUI

struct AISidebar: View {
    let workspace: AIWorkspace
    let disk: DeviceInfo?
    let openDisks: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 36, height: 36)
                Text("OpenDisk AI")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
            }
            .padding(.leading, 5)
            .padding(.bottom, 22)

            Button { workspace.scope = .all } label: {
                label("AI Cleanup", icon: "sparkles", selected: workspace.scope == .all)
            }
            Button(action: openDisks) {
                label("Disk Analyzer", icon: "internaldrive", selected: false)
            }
            .disabled(workspace.removalCount > 0)
            Divider().padding(.vertical, 9).padding(.horizontal, 9)
            ForEach(AIPanel.allCases) { panel in
                Button {
                    workspace.panel = panel
                } label: {
                    Label(panel.rawValue, systemImage: panel.icon)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .sidebarStyle(selected: false, compact: true)
                }
                .disabled(workspace.removalCount > 0 || (workspace.scanning && panel != .coverage))
            }
            Divider().padding(.vertical, 9).padding(.horizontal, 9)
            section("Locations")
            targetRow(.mac)

            Button { workspace.scope = .containers } label: {
                HStack {
                    Image(systemName: "shippingbox").frame(width: 19)
                    Text("Docker")
                    Spacer()
                    if workspace.discovering {
                        ProgressView().controlSize(.mini)
                    } else if workspace.dockerError != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else if workspace.discovered {
                        Text("\(workspace.targets.count - 1)")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                }
                .sidebarStyle(selected: workspace.scope == .containers)
            }
            .help(workspace.dockerError ?? (workspace.scannedWithDocker == false ? "Docker excluded from this scan" :
                                              "Show included containers"))
            .accessibilityIdentifier("containers-scope")
            .contextMenu {
                Button("Refresh Docker", systemImage: "arrow.clockwise", action: workspace.refreshDocker)
                    .disabled(!workspace.canRefreshDocker)
            }

            if workspace.targets.count > 1 {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(workspace.targets.dropFirst()) { target in
                            targetRow(target)
                        }
                    }
                    .padding(.top, 4)
                }
                .scrollIndicators(.automatic)
            } else {
                Text(workspace.dockerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 38)
                Spacer()
            }

            Divider().padding(.horizontal, 9).padding(.vertical, 14)
            if let disk, disk.totalBytes > 0 {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Mac storage").fontWeight(.medium)
                        Spacer()
                        Text("\(Double(disk.usedBytes) / Double(disk.totalBytes), format: .percent.precision(.fractionLength(0)))")
                    }
                    GeometryReader { proxy in
                        Capsule().fill(.secondary.opacity(0.18))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.indigo.gradient)
                                    .frame(width: proxy.size.width * Double(disk.usedBytes) / Double(disk.totalBytes))
                            }
                    }
                    .frame(height: 5)
                    Text("\(ByteFormatter.formatFileSize(disk.availableBytes)) available")
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
            SettingsLink {
                label("Settings", icon: "gearshape", selected: false)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 13)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(width: 234)
        .background(Color(nsColor: .windowBackgroundColor).overlay(Color.indigo.opacity(0.035)).ignoresSafeArea())
    }

    private func section(_ name: String) -> some View {
        Text(name).font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 11).padding(.bottom, 6)
    }

    private func label(_ name: String, icon: String, selected: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).frame(width: 19)
            Text(name)
            Spacer()
        }
        .sidebarStyle(selected: selected)
    }

    private func targetRow(_ target: AITarget) -> some View {
        let isMac = target == .mac
        let report = workspace.reports[target]
        let selected = workspace.scope == .target(target)
        return Button { workspace.scope = .target(target) } label: {
            HStack(spacing: 9) {
                Image(systemName: isMac ? "laptopcomputer" : "cube")
                    .font(.system(size: isMac ? 14 : 12))
                    .foregroundStyle(isMac || selected ? .primary : .secondary)
                    .frame(width: isMac ? 19 : 15)
                Text(target.name)
                    .font(.system(size: isMac ? 13 : 12))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 1)
                if workspace.retrying == target {
                    ProgressView().controlSize(.mini)
                } else if let report {
                    if !report.warnings.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    } else if !isMac {
                        Circle().fill(.green).frame(width: 6, height: 6)
                    }
                } else if workspace.scanning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "minus").font(.caption)
                }
            }
            .padding(.leading, isMac ? 0 : 10)
            .sidebarStyle(selected: selected, compact: !isMac)
        }
        .help(([target.name, target.image, isMac ? nil : String(target.id.prefix(12)),
                report.map { ByteFormatter.formatFileSize($0.items.totalBytes) }, report?.warnings.first])
                .compactMap { $0 }.joined(separator: "\n"))
        .contextMenu {
            Button(isMac ? (workspace.scanMode == .folders ? "Rescan folders" : "Rescan this Mac") : "Rescan this container") {
                workspace.retry(target)
            }
                .disabled(!workspace.canRetry(target))
            if !isMac {
                Button("Skip this container in scans") { workspace.pauseContainer(target) }
                    .disabled(!workspace.canPauseContainer(target))
            }
        }
    }
}

private extension View {
    func sidebarStyle(selected: Bool, compact: Bool = false) -> some View {
        fontWeight(selected ? .semibold : .regular)
            .foregroundStyle(selected ? Color.indigo : Color.primary)
            .padding(.horizontal, 10)
            .frame(height: compact ? 29 : 35)
            .background(Color.indigo.opacity(selected ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
            .hoverHighlight(isEnabled: !selected)
    }
}
