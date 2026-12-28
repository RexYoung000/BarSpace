import SwiftUI
import BarSpaceCore

extension UsagePeriod {
    var title: String {
        switch self {
        case .today: L10n.text("UI.usage.today")
        case .last24Hours: L10n.text("UI.usage.rolling")
        case .week: L10n.text("UI.usage.week")
        case .month: L10n.text("UI.usage.month")
        }
    }
}

private extension NetworkUsage.Problem {
    var message: String {
        switch self {
        case .read: L10n.text("UI.usage.readError")
        case .save: L10n.text("UI.usage.saveError")
        case .clear: L10n.text("UI.usage.clearError")
        case .busy: L10n.text("UI.usage.busy")
        }
    }
}

private extension UsageRow {
    func bytes(_ value: UInt64) -> String { Format.bytes(recorded ? Double(value) : nil) }
    var coverage: String {
        if !recorded { return L10n.text("UI.usage.empty") }
        return L10n.text(partial ? "UI.usage.partial" : "UI.usage.complete")
    }
}

@MainActor @Observable final class UsagePrompt {
    var presented = false
}

struct NetworkUsageView: View {
    let model: AppModel
    let details: Bool
    @State private var explaining = false
    @State var prompt = UsagePrompt()

    func openDetails() { model.go(.plugin(.network)) }

    private var period: UsagePeriod { model.prefs.usagePeriod }

    var body: some View {
        if model.prefs.isEnabled(.network) {
            content(model.usageReport())
        } else {
            TimelineView(.everyMinute) { tick in content(model.usageReport(at: tick.date)) }
        }
    }

    private func content(_ report: UsageReport) -> some View {
        let row = report.summary
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(L10n.text("UI.usage.title")).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Button { explaining.toggle() } label: {
                    Image(systemName: explaining ? "info.circle.fill" : "info.circle")
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }.buttonStyle(.borderless).help(L10n.text("UI.usage.explain"))
                    .accessibilityLabel(L10n.text("UI.usage.explain"))
                    .accessibilityValue(L10n.text(explaining ? "UI.usage.expanded" : "UI.usage.collapsed"))
                Spacer()
                if details {
                    Button(L10n.text("UI.usage.clear")) { prompt.presented = true }
                        .disabled(model.usageProblem == .busy)
                        .alert(L10n.text("UI.usage.confirmTitle"), isPresented: $prompt.presented) {
                            Button(L10n.text("UI.usage.cancel"), role: .cancel) {}
                            Button(L10n.text("UI.usage.confirm"), role: .destructive) { model.clearUsage() }
                        } message: { Text(L10n.text("UI.usage.confirmBody")) }
                } else {
                    Button(L10n.text("UI.usage.details"), action: openDetails)
                        .controlSize(.small).accessibilityLabel(L10n.text("UI.usage.details"))
                }
            }.font(.system(size: 12))
            if explaining {
                Hint(L10n.text("UI.usage.scope"))
                Hint(L10n.text("UI.usage.gaps"))
                if let first = row.first {
                    Hint(L10n.format("UI.usage.first", first.formatted(date: .abbreviated, time: .standard)))
                }
            }
            Picker(L10n.text("UI.usage.period"), selection: model.binding(\.usagePeriod)) {
                ForEach(UsagePeriod.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).accessibilityLabel(L10n.text("UI.usage.period"))
            HStack(spacing: 6) {
                MetricBlock(label: L10n.text("UI.network.upload"), value: row.bytes(row.upload), color: .upload)
                Divider().frame(height: 30)
                MetricBlock(label: L10n.text("UI.network.download"), value: row.bytes(row.download), color: .download)
                Divider().frame(height: 30)
                MetricBlock(label: L10n.text("UI.usage.total"), value: row.bytes(row.total))
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    interval(row)
                    Spacer(minLength: 8)
                    Text(row.coverage)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { interval(row); Text(row.coverage) }
            }.font(.system(size: 11)).foregroundStyle(.secondary)
            if let problem = model.usageProblem {
                Hint(problem.message, icon: "exclamationmark.triangle", warning: true)
            }
            if details { table(report) }
        }.monospacedDigit()
    }

    private func date(_ value: Date) -> String {
        value.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    }
    private func time(_ value: Date) -> String {
        value.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                                  timeZone: .current, calendar: .current))
    }
    private func interval(_ row: UsageRow) -> Text {
        let last = Calendar.current.isDate(row.start, inSameDayAs: row.end) ? "" : date(row.end) + " "
        return Text(verbatim: "\(date(row.start)) \(time(row.start)) – \(last)\(time(row.end))")
    }

    private func table(_ report: UsageReport) -> some View {
        let zone = TimeZone.current
        let offsets = period.hourly && zone.secondsFromGMT(for: report.summary.start) != zone.secondsFromGMT(for: report.summary.end)
        return VStack(spacing: 0) {
            Divider()
            HStack {
                Text(L10n.text(period.hourly ? "UI.usage.hour" : "UI.usage.day"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                column(L10n.text("UI.network.upload"))
                column(L10n.text("UI.network.download"))
                column(L10n.text("UI.usage.total"))
            }.foregroundStyle(.secondary).padding(.vertical, 9)
            ForEach(report.rows.reversed()) { row in
                let offset = offsets ? " " + row.start.formatted(.dateTime.timeZone(.iso8601(.short))) : ""
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        let label = period.hourly ? date(row.start) + " " + time(row.start) : date(row.start)
                        Text(verbatim: label + offset)
                        if row.partial {
                            Text(row.coverage).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    column(row.bytes(row.upload))
                    column(row.bytes(row.download))
                    column(row.bytes(row.total))
                }.padding(.vertical, 7)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.format("UI.usage.spoken", row.start.formatted(date: .abbreviated, time: .shortened) + offset,
                        row.bytes(row.upload), row.bytes(row.download), row.bytes(row.total), row.coverage))
            }
        }.font(.system(size: 12))
    }

    private func column(_ value: String) -> some View {
        Text(value).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, alignment: .trailing)
    }
}
