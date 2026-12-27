import AppKit
import PeaceDeskShare
import UniformTypeIdentifiers

/// 还在那台 Mac 上的一个文件或文件夹，可以先拖着走：放下以后系统来要，才去取。
final class RemoteFilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private let name: String
    private let deliver: @Sendable (_ destination: URL) async throws -> Void
    private let queue = OperationQueue()

    private init(name: String, deliver: @escaping @Sendable (URL) async throws -> Void) { (self.name, self.deliver) = (name, deliver) }

    /// 名字不能原样用在本机的不给拖，是 nil。
    /// - Parameter deliver: 取来放到正好这个位置，取好了才返回。不在主线程上叫。
    @MainActor static func provider(name: String, isFolder: Bool, deliver: @escaping @Sendable (_ destination: URL) async throws -> Void) -> NSFilePromiseProvider? {
        guard RemoteFolder.isSafeName(name) else { return nil }
        let promise = RemoteFilePromise(name: name, deliver: deliver)
        let provider = NSFilePromiseProvider(fileType: type(of: name, isFolder: isFolder).identifier, delegate: promise)
        // 系统只弱引用 delegate。它来要文件时拖动早就结束了，面板也可能关了，所以让承诺自己留住。
        provider.userInfo = promise
        return provider
    }

    /// 只能是「数据」或「文件夹」一类的，给别的类型系统直接抛异常。
    static func type(of name: String, isFolder: Bool) -> UTType {
        isFolder ? .folder : UTType(filenameExtension: (name as NSString).pathExtension, conformingTo: .data) ?? .data
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    /// 不给的话系统用主队列，取文件时整个应用都停住。
    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        Task { [deliver] in
            do {
                try await deliver(url)
                completionHandler(nil)
            } catch is CancellationError {
                // 人自己取消的，访达不用再弹一次提示。
                completionHandler(CocoaError(.userCancelled))
            } catch { completionHandler(error) }
        }
    }

    /// 先取到同一个磁盘上的临时文件夹，好了再改名过去：访达看不到半截的，没取成也什么都不留下。
    /// - Parameter fetch: 把那一个取到这个文件夹里。
    static func deliver(to destination: URL, _ fetch: @Sendable (_ folder: URL) async throws -> TransferResult) async throws -> TransferResult {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await fetch(folder)
        guard let saved = result.saved.first else { throw result.skipped.first?.reason ?? FileProblem(.notFound) }
        try FileManager.default.moveItem(at: URL(fileURLWithPath: saved), to: destination)
        return result
    }
}
