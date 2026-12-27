import AppKit

/// 窗口内容的最外层：装着画面和文件面板，拖到哪里都算拖进窗口。
final class DropAreaController: NSViewController {
    let area = DropArea()
    let split = NSSplitViewController()

    override func loadView() {
        view = area
        addChild(split)
        split.view.frame = area.bounds
        split.view.autoresizingMask = [.width, .height]
        area.addSubview(split.view)
    }
}

final class DropArea: NSView {
    var canReceive: () -> Bool = { false }
    /// 拖着能收的文件停在窗口的哪里，用窗口的坐标。不在上面了是 nil。
    var hover: (NSPoint?) -> Void = { _ in }
    var receive: (_ files: [URL], _ point: NSPoint) -> Void = { _, _ in }
    /// 从别的应用里拖来的。要当场去要，见 `DraggedPictures`。
    var receivePictures: (_ pictures: DraggedPictures, _ point: NSPoint) -> Void = { _, _ in }
    private let filesOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 1120, height: 700))
        registerForDraggedTypes([.fileURL] + DraggedPictures.types)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { welcome(sender) }
    /// 拖到一半可能断线，也可能又连上。
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { welcome(sender) }

    /// 拖着的时候一秒要问几十次，所以只看里面有没有文件，松手时才全读出来。
    private func welcome(_ drag: any NSDraggingInfo) -> NSDragOperation {
        let pasteboard = drag.draggingPasteboard
        // 从画面和文件面板里拖出来的，本来就在那台 Mac 上，不能又送回去。别的应用拖来的没有来源。
        let isWelcome = canReceive() && drag.draggingSource == nil && (pasteboard.canReadObject(forClasses: [NSURL.self], options: filesOnly) || DraggedPictures.areOn(pasteboard))
        hover(isWelcome ? drag.draggingLocation : nil)
        return isWelcome ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { hover(nil) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { hover(nil) }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canReceive() else { return false }
        let pasteboard = sender.draggingPasteboard
        // 访达拖来的也带着图片，先认文件。
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: filesOnly) as? [URL], !files.isEmpty {
            receive(files, sender.draggingLocation)
        } else if let pictures = DraggedPictures(on: pasteboard) {
            receivePictures(pictures, sender.draggingLocation)
        } else {
            return false
        }
        return true
    }
}
