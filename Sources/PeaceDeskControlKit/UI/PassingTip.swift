import AppKit
import SwiftUI

/// 说一句就走的短提示，和主窗口顶上的那种一个样子。
///
/// 用到才放上去，说完整个拿掉：画面上多盖一层，系统就不能把它直接送上屏幕，会多出延迟。
@MainActor final class PassingTip {
    @MainActor @Observable fileprivate final class Words { var text: String? }

    private weak var stage: NSView?
    private let alignment: Alignment
    private let symbol: String
    /// 说完这句以后留多久。
    private let lifetime: (String) -> Duration
    private let words = Words()
    private var view: NSView?
    private var leaving: Task<Void, Never>?

    init(on stage: NSView, at alignment: Alignment = .top, symbol: String = "info.circle", lifetime: @escaping (String) -> Duration = { RemoteTips.rules.reading($0) }) {
        (self.stage, self.alignment, self.symbol, self.lifetime) = (stage, alignment, symbol, lifetime)
    }

    func say(_ text: String) {
        if view == nil, let stage {
            let view = PassingTipView(rootView: PassingTipContent(words: words, alignment: alignment, symbol: symbol))
            view.frame = stage.bounds
            view.autoresizingMask = [.width, .height]
            stage.addSubview(view)
            // 先空着画一次，后面写上的字才会淡入。
            view.layoutSubtreeIfNeeded()
            self.view = view
        }
        words.text = text
        leaving?.cancel()
        leaving = Task { [weak self, lifetime] in
            try? await Task.sleep(for: lifetime(text))
            if !Task.isCancelled { self?.words.text = nil }
            try? await Task.sleep(for: .seconds(RemoteOverlayView.fadeOut))
            if !Task.isCancelled { self?.remove() }
        }
    }

    private func remove() {
        view?.removeFromSuperview()
        view = nil
    }
}

private struct PassingTipContent: View {
    let words: PassingTip.Words
    let alignment: Alignment
    let symbol: String
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack(alignment: alignment) {
            Color.clear
            if let text = words.text {
                StatusTip(tip: RemoteTip(id: .notice(text), symbol: symbol, title: text, stay: .whileReading), areas: ClickableAreas()) {}
                    // 数字一直在变，宽窄不要跟着抖。
                    .monospacedDigit()
                    // 它自己会占满一行、写在正中。放在角上的只能有字那么宽。
                    .fixedSize(horizontal: alignment != .top, vertical: false)
                    // 顶上让出那台 Mac 的菜单栏。
                    .padding(.horizontal, 12).padding(.top, RemoteOverlay.menuBar).padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .animation(RemoteTips.rules.fades && !reducesMotion ? .easeOut(duration: words.text == nil ? RemoteOverlayView.fadeOut : 0.2) : nil, value: words.text == nil)
    }
}

private final class PassingTipView: NSHostingView<PassingTipContent> {
    required init(rootView: PassingTipContent) {
        super.init(rootView: rootView)
        safeAreaRegions = []
        sizingOptions = []
        // 底下是画面，字一直是白的，不跟着这台 Mac 的深浅外观变。
        appearance = NSAppearance(named: .darkAqua)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 点击照样归画面。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
