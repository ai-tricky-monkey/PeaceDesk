import PeaceDeskCore
import SwiftUI

/// 右上角的统计。每秒变一次，所以数字等宽、整块定宽，不会跳来跳去。
struct StatisticsPanel: View {
    let statistics: SessionStatistics
    /// 人自己选的帧率。跟着屏幕走的时候是 nil，那台 Mac 给少了也不用说。
    let chosenFrames: Int?
    var route: ConnectionRoute.Kind?
    @Binding var isDetailed: Bool
    let areas: ClickableAreas

    var body: some View {
        let host = statistics.host, latency = statistics.latency
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                row(String(localized: "从那边采集到这边上屏"), milliseconds(latency?.total)).fontWeight(.semibold)
                note(String(localized: "不含按键送过去的时间"))
            }
            group {
                row(String(localized: "帧率"), frames(statistics.shownFrames))
                row(String(localized: "丢包"), number(statistics.loss * 100, "%.1f%%"))
                row(String(localized: "流量"), number(Double(statistics.receivedBitsPerSecond) / 1_000_000, "%.1f Mb/s"))
                row(String(localized: "画质"), host.isEconomical ? String(localized: "省流量") : String(localized: "清晰"))
            }
            if let chosenFrames, host.targetFrames > 0, host.targetFrames < chosenFrames { note(String(localized: "选了 \(chosenFrames) 帧，那台 Mac 现在送 \(host.targetFrames) 帧。")) }
            if isDetailed {
                group {
                    row(String(localized: "那边压缩"), milliseconds(latency?.encode))
                    row(String(localized: "路上"), milliseconds(latency?.network))
                    row(String(localized: "这边解开"), milliseconds(latency?.decode))
                    row(String(localized: "等上屏"), milliseconds(latency?.display))
                }
                group {
                    row(String(localized: "走哪条路"), route.map(Wording.route) ?? "—")
                    row(String(localized: "往返"), milliseconds(statistics.roundTrip))
                    row(String(localized: "声音缓冲"), milliseconds(statistics.soundBuffer))
                    row(String(localized: "分辨率"), host.width > 0 ? "\(host.width) × \(host.height)" : "—")
                    row(String(localized: "那边采到"), frames(host.capturedFrames))
                    row(String(localized: "那边送出"), frames(host.encodedFrames))
                }
            }
            Button { isDetailed.toggle() } label: { Label(isDetailed ? "收起" : "详细", systemImage: isDetailed ? "chevron.up" : "chevron.down").contentShape(.rect) }.buttonStyle(.plain).clickable(areas)
        }
        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.white)
        .padding(12)
        .frame(width: 236)
        // 不用玻璃和材质：画面每一帧都要重新模糊，会拖慢上屏，而这里正是拿来看延迟的。
        .background(.black.opacity(0.68), in: .rect(cornerRadius: 12))
    }

    private func group(@ViewBuilder _ rows: () -> some View) -> some View { VStack(spacing: 2) { rows() } }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: name).foregroundStyle(.white.opacity(0.72))
            Spacer(minLength: 0)
            Text(verbatim: value).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View { Text(verbatim: text).foregroundStyle(.white.opacity(0.55)).fixedSize(horizontal: false, vertical: true) }

    private func frames(_ count: Int) -> String { String(localized: "\(count) 帧/秒") }
    private func milliseconds(_ value: Double?) -> String { value.map { number($0, "%.1f ms") } ?? "—" }

    /// 那台 Mac 报来的数可能是任何东西，包括算不出来的。
    private func number(_ value: Double, _ format: String) -> String { value.isFinite ? String(format: format, min(max(value, 0), 99_999)) : "—" }
}
