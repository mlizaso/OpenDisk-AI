import SwiftUI

extension AIKind {
    var color: Color {
        switch self {
        case .scratch: Color(red: 0.29, green: 0.38, blue: 0.95)
        case .sessions: Color(red: 0.03, green: 0.70, blue: 0.62)
        case .generated: Color(red: 0.98, green: 0.56, blue: 0.19)
        case .caches: Color(red: 0.64, green: 0.37, blue: 0.94)
        case .logs: Color(red: 0.95, green: 0.32, blue: 0.49)
        case .models: Color(red: 0.09, green: 0.62, blue: 0.92)
        }
    }

    var symbol: String {
        switch self {
        case .scratch: "terminal"
        case .sessions: "bubble.left.and.bubble.right"
        case .generated: "photo.on.rectangle.angled"
        case .caches: "square.stack.3d.up"
        case .logs: "doc.text"
        case .models: "cpu"
        }
    }

    var detail: String {
        switch self {
        case .scratch: "Temporary workspaces may still contain useful work. Check the path before removing them."
        case .sessions: "Removing session history can prevent you from resuming conversations."
        case .generated: "Generated images and other outputs may be your only copies."
        case .caches: "Apps may rebuild their caches the next time you use them."
        case .logs: "Removing logs discards troubleshooting information."
        case .models: "You may need to download these models again."
        }
    }
}

struct AIStorageChart: View {
    let groups: [Slice]
    let total: Int64
    @Binding var filter: AIKind?
    @State private var hover: AIKind?

    private static let diameter: CGFloat = 212

    struct Source: Equatable, Sendable {
        let revision: Int
        let scope: AIScope
    }

    struct Snapshot: Sendable {
        let source: Source
        let total: Int64
        let groups: [Slice]

        init(source: Source, items: [AIItem]) {
            self.source = source
            let allocation = AIAllocation(items)
            total = allocation.total(items)
            groups = AIStorageChart.slices(for: items, total: total, allocation: allocation)
        }
    }

    struct Slice: Identifiable {
        let id: AIKind
        let count: Int
        let bands: [Double]
        let bytes: Int64
        let start: Double
        let end: Double
    }

    nonisolated static func slices(for items: [AIItem], total: Int64, allocation: AIAllocation? = nil) -> [Slice] {
        let sizes = allocation ?? AIAllocation(items)
        let groups = Dictionary(grouping: items, by: \.kind).map {
            (kind: $0.key, items: $0.value, bytes: sizes.total($0.value))
        }
        let ordered = groups.sorted { lhs, rhs in
            if lhs.bytes == rhs.bytes { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.bytes > rhs.bytes
        }
        var angle = 0.0
        return ordered.map { group in
            let start = angle
            angle += Double(group.bytes) / Double(max(1, total))
            // Precompute only the visible bands. Pointer movement should never sort the inventory.
            var bands = [Double]()
            var end = start
            for bytes in group.items.map(sizes.bytes(for:)).sorted(by: >) where group.bytes > 0 {
                end += (angle - start) * Double(bytes) / Double(group.bytes)
                if end - (bands.last ?? start) >= 0.008 { bands.append(end) }
            }
            return Slice(id: group.kind, count: group.items.count, bands: bands,
                         bytes: group.bytes, start: start, end: angle)
        }
    }

    static func kind(at point: CGPoint, in slices: [Slice]) -> AIKind? {
        let x = point.x - diameter / 2, y = point.y - diameter / 2
        guard hypot(x, y) >= 66 else { return nil }
        let angle = (atan2(y, x) / (2 * .pi) + 1.25).truncatingRemainder(dividingBy: 1)
        return slices.first { $0.end > angle }?.id
    }

    var body: some View {
        let focus = groups.first { $0.id == (hover ?? filter) }
        HStack(spacing: 36) {
            ZStack {
                rings(groups)
                VStack(spacing: 3) {
                    Text(ByteFormatter.formatFileSize(focus?.bytes ?? total))
                        .font(.system(size: 25, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.65)
                    Text(focus?.id.title ?? "Total found")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(width: 116)
                .allowsHitTesting(false)
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .padding(.horizontal, 12)

            VStack(spacing: 2) {
                HStack {
                    Text("Category").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Items").frame(width: 66, alignment: .trailing)
                    Text("Size").frame(width: 96, alignment: .trailing)
                    Text("Share").frame(width: 62, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                ForEach(groups) { slice in
                    let fraction = slice.end - slice.start
                    Button {
                        filter = filter == slice.id ? nil : slice.id
                    } label: {
                        HStack {
                            Circle().fill(slice.id.color).frame(width: 10, height: 10)
                            Text(slice.id.title).fontWeight(.medium)
                            Spacer(minLength: 2)
                            Text(slice.count.formatted())
                                .foregroundStyle(.secondary)
                                .frame(width: 66, alignment: .trailing)
                            Text(ByteFormatter.formatFileSize(slice.bytes))
                                .fontWeight(.semibold)
                                .frame(width: 96, alignment: .trailing)
                            Text(fraction > 0 && fraction < 0.001 ? "<0.1%" :
                                fraction.formatted(.percent.precision(.fractionLength(0...1))))
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .trailing)
                        }
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .frame(height: 29)
                        .background(slice.id.color.opacity(slice.id == filter || slice.id == hover ? 0.10 : 0),
                                    in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in hover = inside ? slice.id : nil }
                    .help(slice.id.detail)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(.primary.opacity(0.022), in: RoundedRectangle(cornerRadius: 17))
        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.07)))
    }

    // Inner ring groups by category. The outer ring divides each category into individual artifacts.
    private func rings(_ slices: [Slice]) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            func segment(_ start: Double, _ end: Double, radius: Double, width: Double, color: Color) {
                guard end > start else { return }
                let gap = min(0.002, (end - start) * 0.06)
                var arc = Path()
                arc.addArc(center: center, radius: radius, startAngle: .degrees(360 * (start + gap) - 90),
                           endAngle: .degrees(360 * (end - gap) - 90), clockwise: false)
                context.stroke(arc, with: .color(color), lineWidth: width)
            }
            if slices.last?.end == 0 {
                segment(0, 1, radius: 84, width: 32, color: .secondary.opacity(0.16))
            }
            for slice in slices where slice.bytes > 0 {
                let active = hover ?? filter
                let tint = slice.id.color.opacity(active == nil || active == slice.id ? 1 : 0.32)
                segment(slice.start, slice.end, radius: 81, width: 29, color: tint)
                var start = slice.start
                for (band, end) in slice.bands.enumerated() {
                    segment(start, end, radius: 102, width: 8, color: tint.opacity(band.isMultiple(of: 2) ? 0.74 : 0.43))
                    start = end
                }
                segment(start, slice.end, radius: 102, width: 8, color: tint.opacity(0.6))
            }
        }
        .contentShape(Circle())
        .onContinuousHover { phase in
            guard case let .active(point) = phase else { hover = nil; return }
            hover = Self.kind(at: point, in: slices)
        }
        .onTapGesture { point in
            let tapped = Self.kind(at: point, in: slices)
            hover = tapped
            filter = tapped == filter ? nil : tapped
        }
        .accessibilityHidden(true)
    }
}
