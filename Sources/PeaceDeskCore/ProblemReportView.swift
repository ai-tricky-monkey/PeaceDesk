import SwiftUI

/// 「反馈问题…」打开的小窗。要拷走的内容先原样给人看，点了才拷、才打开网页。
public struct ProblemReportView: View {
    public static let size = CGSize(width: 460, height: 400)

    public let text: String
    private let copyAndOpen: () -> Void
    private let cancel: () -> Void

    public init(text: String, copyAndOpen: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.text = text
        self.copyAndOpen = copyAndOpen
        self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("反馈问题").font(.title2.weight(.semibold))
                Text("下面是要拷的全部内容，里面没有名字、地址和账号。会先拷到剪贴板，再打开 GitHub 的提问页，由你自己粘贴、自己发出。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
            HStack {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("拷贝并打开", action: copyAndOpen).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
    }
}
