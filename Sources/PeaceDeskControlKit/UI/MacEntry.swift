import PeaceDeskCore
import SwiftUI

/// 系统自带的真实机型图，和「关于本机」里的一样。不知道型号，或者系统不认识时，只画一个轮廓。
struct MacPicture: View {
    var macModel: String?
    /// 不知道型号时，从名字里看是哪一种。
    var name = ""
    let size: CGFloat

    var body: some View {
        Group {
            if let picture = macModel.flatMap(MacModel.picture) {
                Image(nsImage: picture).resizable().scaledToFit()
            } else {
                Image(systemName: outline).font(.system(size: size * 0.6, weight: .light)).foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }

    /// 名字多半是系统起的，带着机型：「书房的 Mac mini」「Study-Mac-mini.local」。先认 iMac，免得把 iMac Pro 当成 Mac Pro。
    private static let outlines = [("iMac", "desktopcomputer"), ("MacBook", "laptopcomputer"), ("Macmini", "macmini"), ("MacStudio", "macstudio"), ("MacPro", "macpro.gen3")]

    var outline: String {
        for text in [macModel ?? "", name].map({ $0.filter(\.isLetter) }) {
            if let (_, symbol) = Self.outlines.first(where: { text.localizedCaseInsensitiveContains($0.0) }) { return symbol }
        }
        return "desktopcomputer"
    }
}

/// 只有一台时居中放大，像「关于本机」。多台时排成行。
enum MacEntryStyle { case card, row }

/// 一台 Mac：图、名字、一行状态、按钮。
struct MacEntry<Status: View, Buttons: View>: View {
    let style: MacEntryStyle
    let name: String
    var macModel: String?
    /// 地址平时不出现，鼠标停在这台上面才看得到。
    var addresses = ""
    /// 双击，和主按钮一样。
    let open: () -> Void
    @ViewBuilder let status: Status
    @ViewBuilder let buttons: Buttons

    var body: some View {
        Group {
            switch style {
            case .card:
                VStack(spacing: 0) {
                    MacPicture(macModel: macModel, name: name, size: 128)
                    // 机型图自己四周就留着空白。
                    title.font(.title.weight(.semibold)).padding(.top, 4)
                    status.foregroundStyle(.secondary).padding(.top, 4)
                    HStack(spacing: 8) { buttons }.controlSize(.large).padding(.top, 20)
                }
                .padding(.horizontal, 20).frame(maxWidth: .infinity)
            case .row:
                HStack(spacing: 12) {
                    MacPicture(macModel: macModel, name: name, size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 12) {
                            title.font(.title2.weight(.semibold))
                            Spacer(minLength: 0)
                            HStack(spacing: 8) { buttons }.fixedSize()
                        }
                        status.foregroundStyle(.secondary)
                    }
                }
                .padding(12).background(.quinary, in: .rect(cornerRadius: 10))
            }
        }
        .contentShape(.rect).help(addresses).onTapGesture(count: 2, perform: open)
    }

    private var title: some View { Text(verbatim: name.asLabel).lineLimit(1).truncationMode(.middle).help(name.asLabel) }
}
