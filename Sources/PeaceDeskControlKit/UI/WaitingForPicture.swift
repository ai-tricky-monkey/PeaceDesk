import AppKit
import SwiftUI

/// 多开的窗口等第一张画面等久了，在正中说一声等的是哪块屏。
///
/// 用到才放上去，画面一到就整个拿掉：画面上多盖一层，系统就不能把它直接送上屏幕，会多出延迟。
@MainActor final class WaitingForPicture {
    private let screen: ExtraScreen
    private var follower: ModelFollower?
    private var appearing: Task<Void, Never>?
    private var view: NSView?

    init(for screen: ExtraScreen) {
        self.screen = screen
        follower = ModelFollower { [weak self] in self?.follow() }
    }

    private func follow() {
        guard screen.picture == .waiting else {
            appearing?.cancel()
            view?.removeFromSuperview()
            return view = nil
        }
        guard appearing == nil else { return }
        appearing = Task { [weak self] in
            // 多半马上就到，闪一下反而乱。
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.appear() }
        }
    }

    private func appear() {
        let stage = screen.screen, view = NSHostingView(rootView: WaitingContent(screen: screen))
        view.safeAreaRegions = []
        view.sizingOptions = []
        // 底下是黑的，不跟着这台 Mac 的深浅外观变。
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = stage.bounds
        view.autoresizingMask = [.width, .height]
        stage.addSubview(view)
        self.view = view
    }
}

private struct WaitingContent: View {
    /// 这一层就挂在它的画面上，拿着不放的话，还没等到就关掉的窗口会一直留着。
    weak var screen: ExtraScreen?
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在等「\(screen?.name.asLabel ?? "")」的画面…").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(isShown ? 1 : 0)
        .onAppear { withAnimation(RemoteTips.rules.fades && !reducesMotion ? .easeOut(duration: 0.2) : nil) { isShown = true } }
    }
}
