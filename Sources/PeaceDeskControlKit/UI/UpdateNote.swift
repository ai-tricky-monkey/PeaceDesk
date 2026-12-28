import PeaceDeskCore
import SwiftUI

/// 「我的 Mac」最底下安静的一行：有新版了，或者问一次要不要每天看。一次只说一件，没什么可说就什么都不显示。
struct UpdateNote: View {
    let updates: UpdateWatch
    let hasPairedMac: Bool

    var body: some View {
        if let newer = updates.newer {
            HStack(spacing: 8) {
                Text(verbatim: String(localized: "有新版 \(String(describing: newer.version))")).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("去下载") { updates.openDownloadPage() }
            }
            .font(.subheadline).controlSize(.small)
        } else if updates.asksAboutDailyChecks, hasPairedMac {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("要每天看一次有没有新版吗？")
                    Text("只问 GitHub 最新是哪一版，不说你是谁。").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("不用") { updates.setChecksDaily(false) }
                Button("要") { updates.setChecksDaily(true) }
            }
            .font(.subheadline).controlSize(.small)
        }
    }
}
