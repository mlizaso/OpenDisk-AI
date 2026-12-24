import Charts
import SwiftUI

struct AIGrowthChart: View {
    let comparison: AIHistory.Comparison
    @State private var inspection: Date?

    var body: some View {
        let sample = comparison.nearest(to: inspection)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(ByteFormatter.formatFileSize(sample.bytes)).font(.headline)
                Text(sample.time, format: .dateTime.month().day().hour().minute().second())
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let delta = comparison.change, inspection == nil {
                    Text((delta > 0 ? "+" : "") + ByteFormatter.formatFileSize(delta) + " overall")
                        .foregroundStyle(delta > 0 ? Color.orange : .secondary)
                }
            }.monospacedDigit()
            Chart {
                ForEach(comparison.readings, id: \.time) { reading in
                    LineMark(x: .value("Scan", reading.time), y: .value("Allocated bytes", reading.bytes))
                        .foregroundStyle(.indigo)
                    PointMark(x: .value("Scan", reading.time), y: .value("Allocated bytes", reading.bytes))
                        .foregroundStyle(.indigo)
                        .symbolSize(reading.time == sample.time ? 48 : 15)
                        .accessibilityLabel(reading.time.formatted())
                        .accessibilityValue(ByteFormatter.formatFileSize(reading.bytes))
                }
                if let previous = comparison.previous {
                    RuleMark(x: .value("Comparison", previous.time))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary)
                }
                if inspection != nil {
                    RuleMark(x: .value("Reading", sample.time))
                        .foregroundStyle(.indigo.opacity(0.5))
                }
            }
            .chartXSelection(value: $inspection)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartYScale(domain: 0...max(1, comparison.readings.map(\.bytes).max() ?? 0))
            .frame(height: 85)
            .padding(.horizontal, 5)
            HStack {
                if let first = comparison.readings.first { Text(first.time, style: .date) }
                Spacer()
                Text("\(comparison.readings.count) saved readings")
                Spacer()
                Text(comparison.current.time, style: .date)
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}
