import Accessibility
import Charts
import SwiftUI
import WindletCore

/// The last ten minutes: temperature above, fan speeds below, on one time axis. Vertical lines mark
/// when Windlet took over and when the fans confirmed that macOS has them again.
///
/// Two plots, because degrees and RPM on two scales in one plot would suggest a relation that is
/// only a matter of scaling.
struct HistoryView: View {
    let history: History
    let now: Double
    let report: StatusReport
    /// Seconds before now, negative, under the pointer.
    @ViewState private var pointer: Double?

    private var selected: History.Point? {
        pointer.flatMap { history.nearest(to: now + $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            legend {
                LineKey(color: Palette.temperature, name: "Hottest", value: selected.map { $0[.hottest]?.degreesText ?? "–" })
                if !history.values(.target).isEmpty {
                    LineKey(color: Self.quiet, isDashed: true, name: "Target", value: selected?[.target]?.degreesText)
                }
            }
            temperatures
            legend {
                ForEach(fanNames, id: \.index) { index, name in
                    LineKey(
                        color: Palette.fan(index), name: name,
                        value: selected.map { $0[.fan(index)]?.rpmText ?? "–" }
                    )
                }
            }
            fans
            HStack {
                Text("10 min ago")
                Spacer()
                if let selected { Text(Self.age(now - selected.time)) }
                Spacer()
                Text("now")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.trailing, Self.axisWidth)
            .accessibilityHidden(true)
            legend {
                ForEach(Self.markedKinds.filter { kind in history.marks.contains { $0.kind == kind } }, id: \.self) { kind in
                    Label(Self.name(of: kind), systemImage: Self.symbol(of: kind)).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Every fan with a line in the plot, including one that does not report at the moment.
    private var fanNames: [(index: Int, name: String)] {
        var names = Dictionary(report.fans.map { ($0.index, $0.name) }, uniquingKeysWith: { first, _ in first })
        for case .fan(let index) in history.points.flatMap(\.values.keys) where names[index] == nil {
            names[index] = FanID(index).description
        }
        return names.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private static let markedKinds = [StatusReport.Transition.Kind.tookOver, .returned]

    nonisolated static func name(of kind: StatusReport.Transition.Kind) -> String {
        kind == .tookOver ? "Windlet took over" : "back with macOS"
    }

    private static func symbol(of kind: StatusReport.Transition.Kind) -> String {
        kind == .tookOver ? "fanblades.fill" : "arrow.uturn.backward"
    }

    private static let axisWidth = 34.0
    /// Inside a chart, `.secondary` would be a shade of the accent color.
    private static let quiet = Color(nsColor: .secondaryLabelColor)

    private func legend(@ViewBuilder _ keys: () -> some View) -> some View {
        HStack(spacing: 12, content: keys).font(.caption).accessibilityHidden(true)
    }

    // MARK: - Plots

    private var temperatures: some View {
        let range = Self.temperatureRange(history)
        return Chart {
            changes(withSymbols: true)
            lines(of: .target, Self.quiet, StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            lines(of: .hottest, Palette.temperature, Self.line)
            crosshair
        }
        .chartYScale(domain: range)
        .chartYAxis { Self.axis([range.lowerBound, (range.lowerBound + range.upperBound) / 2, range.upperBound]) { "\(Int($0))°" } }
        .modifier(SharedAxis(pointer: $pointer, height: 58))
        .accessibilityLabel("Hottest temperature, last ten minutes")
        .accessibilityChartDescriptor(HistoryDescriptor(history: history, now: now, subject: .temperature(range)))
    }

    private var fans: some View {
        let top = Self.fanTop(report)
        return Chart {
            changes(withSymbols: false)
            ForEach(fanNames, id: \.index) { index, _ in lines(of: .fan(index), Palette.fan(index), Self.line) }
            crosshair
        }
        .chartYScale(domain: 0...top)
        .chartYAxis { Self.axis([0, top / 2, top]) { $0 == 0 ? "0" : "\(Int($0 / 1000))k" } }
        .modifier(SharedAxis(pointer: $pointer, height: 46))
        .accessibilityLabel("Fan speeds, last ten minutes")
        .accessibilityChartDescriptor(HistoryDescriptor(history: history, now: now, subject: .fans(fanNames, top)))
    }

    private static let line = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)

    /// Draws nothing where a reading is missing.
    private func lines(of series: History.Series, _ color: Color, _ style: StrokeStyle) -> some ChartContent {
        ForEach(history.points) { point in
            if let value = point.values[series] {
                LineMark(
                    x: .value("Time", point.time - now),
                    y: .value("Reading", value.number),
                    series: .value("Line", String(value.line))
                )
                .foregroundStyle(color)
                .lineStyle(style)
            }
        }
    }

    private func changes(withSymbols: Bool) -> some ChartContent {
        ForEach(history.marks) { mark in
            RuleMark(x: .value("Time", mark.time - now))
                .foregroundStyle(Self.quiet)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: mark.kind == .tookOver ? [] : [2, 2]))
                // At the bottom, because the Mac is warm when the fans change hands and the line is higher up.
                .annotation(position: .overlay, alignment: .bottom) {
                    if withSymbols {
                        Image(systemName: Self.symbol(of: mark.kind))
                            .font(.system(size: 9))
                            .foregroundStyle(Self.quiet)
                            .padding(1)
                            .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                    }
                }
        }
    }

    @ChartContentBuilder private var crosshair: some ChartContent {
        if let selected {
            RuleMark(x: .value("Time", selected.time - now))
                .foregroundStyle(Self.quiet)
                .lineStyle(StrokeStyle(lineWidth: 1))
        }
    }

    private static func axis(_ values: [Double], _ text: @escaping (Double) -> String) -> some AxisContent {
        AxisMarks(position: .trailing, values: values) { value in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
            AxisValueLabel(anchor: .leading) {
                Text(value.as(Double.self).map(text) ?? "")
                    .font(.caption2)
                    .foregroundColor(quiet)
                    .frame(width: axisWidth - 6, alignment: .leading)
            }
        }
    }

    // MARK: - Scales

    /// Round numbers around everything shown, and never a range so narrow that noise looks dramatic.
    nonisolated static func temperatureRange(_ history: History) -> ClosedRange<Double> {
        let values = history.values(.hottest) + history.values(.target)
        let low = ((values.min() ?? 40) / 10).rounded(.down) * 10
        let high = ((values.max() ?? 80) / 10).rounded(.up) * 10
        return low...max(high, low + 40)
    }

    /// From zero to the fastest fan's limit, so that a small change looks small.
    nonisolated static func fanTop(_ report: StatusReport) -> Double {
        ((report.fans.map(\.maximumRPM).max() ?? 6000) / 2000).rounded(.up) * 2000
    }

    nonisolated static func age(_ seconds: Double) -> String {
        guard let whole = max(0, seconds).wholeNumber else { return "–" }
        return whole < 60 ? "\(whole) s ago" : "\(whole / 60) min \(whole % 60) s ago"
    }
}

private struct LineKey: View {
    let color: Color
    var isDashed = false
    let name: String
    let value: String?

    var body: some View {
        HStack(spacing: 4) {
            Line().stroke(color, style: StrokeStyle(lineWidth: 2, dash: isDashed ? [4, 3] : [])).frame(width: 14, height: 2)
            Text(name).foregroundStyle(.secondary)
            if let value { Text(value).monospacedDigit() }
        }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

/// One time axis and one pointer for both plots.
private struct SharedAxis: ViewModifier {
    @Binding var pointer: Double?
    let height: Double

    func body(content: Content) -> some View {
        content
            .chartXScale(domain: -History.span...0)
            .chartXAxis(.hidden)
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            pointer = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].minX, as: Double.self)
                        case .ended:
                            pointer = nil
                        }
                    }
                }
            }
            .frame(height: height)
    }
}

/// What VoiceOver reads and plays as an audio graph.
struct HistoryDescriptor: AXChartDescriptorRepresentable {
    enum Subject {
        case temperature(ClosedRange<Double>)
        case fans([(index: Int, name: String)], Double)
    }

    let history: History
    let now: Double
    let subject: Subject

    func makeChartDescriptor() -> AXChartDescriptor {
        let time = AXNumericDataAxisDescriptor(
            title: "Time", range: -History.span...0, gridlinePositions: []
        ) { HistoryView.age(-$0) }

        switch subject {
        case .temperature(let range):
            let changes = history.marks.map { "\(HistoryView.name(of: $0.kind)) \(HistoryView.age(now - $0.time))." }
            return AXChartDescriptor(
                title: "Hottest temperature",
                summary: ([Self.summary(history.values(.hottest)) { $0.degreesText }] + changes).joined(separator: " "),
                xAxis: time,
                yAxis: AXNumericDataAxisDescriptor(title: "Temperature", range: range, gridlinePositions: []) { $0.degreesText },
                series: lines(of: .hottest, name: "Hottest")
            )
        case .fans(let fans, let top):
            return AXChartDescriptor(
                title: "Fan speeds",
                summary: Self.summary(fans.flatMap { history.values(.fan($0.index)) }) { $0.rpmText },
                xAxis: time,
                yAxis: AXNumericDataAxisDescriptor(title: "Speed", range: 0...top, gridlinePositions: []) { $0.rpmText },
                series: fans.flatMap { lines(of: .fan($0.index), name: $0.name) }
            )
        }
    }

    /// One data series per unbroken line, so that a gap is heard as one.
    private func lines(of series: History.Series, name: String) -> [AXDataSeriesDescriptor] {
        var lines: [Int: [AXDataPoint]] = [:]
        for point in history.points {
            guard let value = point.values[series] else { continue }
            lines[value.line, default: []].append(AXDataPoint(x: point.time - now, y: value.number))
        }
        return lines.sorted { $0.key < $1.key }.map { _, points in
            AXDataSeriesDescriptor(name: name, isContinuous: true, dataPoints: points)
        }
    }

    static func summary(_ values: [Double], _ text: (Double) -> String) -> String {
        guard let low = values.min(), let high = values.max() else { return "Nothing recorded yet." }
        return "Between \(text(low)) and \(text(high))."
    }
}
