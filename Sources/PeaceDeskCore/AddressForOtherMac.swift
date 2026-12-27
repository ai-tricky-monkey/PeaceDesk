import SwiftUI

/// 要到另一台 Mac 上打开的网址：能选中，能拷，也能直接隔空投送过去。两个应用都用这一份。
public struct AddressForOtherMac: View {
    private let page: WebPage
    private let copy: () -> Void
    private let sendByAirDrop: () -> Void
    @State private var isCopied = false

    public init(_ page: WebPage, copy: @escaping () -> Void, sendByAirDrop: @escaping () -> Void) {
        self.page = page
        self.copy = copy
        self.sendByAirDrop = sendByAirDrop
    }

    public var body: some View {
        VStack(spacing: 8) {
            Text(verbatim: page.addressToType).font(.body.weight(.medium)).textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.8)
            HStack(spacing: 8) {
                Button(isCopied ? "已拷贝" : "拷贝") {
                    copy()
                    isCopied = true
                }
                Button("隔空投送…", action: sendByAirDrop)
            }
            .controlSize(.small)
        }
    }
}
