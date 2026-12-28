import PeaceDeskCore
import SwiftUI

/// 连接记录：什么时候、哪台 Mac、从哪里来、连了多久，或者为什么没让它连。
struct ConnectionHistoryPage: View {
    let model: HostModel
    let state: HostWindowState

    private var entries: [ConnectionHistory.Entry] { model.connectionHistory?.entries ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("返回", systemImage: "chevron.left") { state.page = .home }.keyboardShortcut(.cancelAction)
                Spacer()
                if !entries.isEmpty {
                    Button("清空记录…") {
                        Task { if await state.confirm(.clearingConnectionHistory) { model.perform(.clearConnectionHistory) } }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            if let history = model.connectionHistory, !entries.isEmpty {
                Form {
                    ForEach(history.days()) { day in
                        Section(day.title) { ForEach(day.entries) { ConnectionRow(entry: $0, isInControl: $0.outcome == .open && model.controller != nil) } }
                    }
                }
                .formStyle(.grouped)
            } else {
                // 还没读出来的那一下，什么都不说。
                Text(model.connectionHistory.map { $0.isCleared ? "清空以后，还没有人连过" : "还没有人连过" } ?? "").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 开着这一页的时候，有人连上或者断开了，再读一遍。
        .task(id: model.controller) { model.perform(.refreshConnectionHistory) }
    }
}

private struct ConnectionRow: View {
    let entry: ConnectionHistory.Entry
    let isInControl: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(entry.clock).monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).lineLimit(1).truncationMode(.middle).help(entry.title).foregroundStyle(entry.isRefused ? .secondary : .primary)
                if !entry.detail.isEmpty { Text(entry.detail).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            Text(isInControl ? String(localized: "正在控制") : entry.result).font(.subheadline).foregroundStyle(.secondary).fixedSize()
        }
    }
}

private extension ConnectionHistory.Entry {
    var clock: String {
        let time = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: time)
        return String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0)
    }

    var isRefused: Bool { if case .refused = outcome { true } else { false } }

    var title: String {
        let name = name?.asName()
        return switch outcome {
        case .refused(.unpaired, _): String(localized: "多半是「\(name ?? "")」")
        case .refused: name ?? String(localized: "不认识的 Mac")
        case .open, .ended: name ?? ""
        }
    }

    /// 从哪里来的，没让它连的再说为什么。
    var detail: String {
        guard case .refused(let refusal, let times) = outcome else { return address ?? "" }
        let reason: String? = switch refusal {
        case .unrecognized: String(localized: "没配对过，或者取消过配对")
        case .fromPublicAddress: String(localized: "没走私有网络，或者没配对过")
        case .unpaired: String(localized: "取消过配对")
        case .versionMismatch: String(localized: "两边的版本对不上")
        case .disconnectedHere: String(localized: "在这台 Mac 上断开过，不让它自己连回来")
        case .anotherInControl: String(localized: "另一台正在控制，不让它自己连进来")
        case .failedToStart: nil
        }
        let source = address == HostLog.otherSources ? String(localized: "其他来源") : address
        return [source, reason, times > 1 ? String(localized: "试了 \(times) 次") : nil].compactMap(\.self).joined(separator: " · ")
    }

    /// 没写下来的空着。
    var result: String {
        switch outcome {
        case .open, .ended(after: nil): ""
        case .ended(after: let duration?): duration.spokenDuration
        case .refused(.failedToStart, _): String(localized: "没连成")
        case .refused: String(localized: "没让它连")
        }
    }
}
