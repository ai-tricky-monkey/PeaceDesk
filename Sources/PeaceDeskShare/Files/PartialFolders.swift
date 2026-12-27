import PeaceDeskLink
import Foundation
import Synchronization

/// 哪些文件夹里留下过没传完的半截。
///
/// 半截是隐藏文件，人看不见，以后不再往那里传就没有机会清掉，所以要记着。
final class PartialFolders: Sendable {
    /// 每个都要打开来看，不能一直加下去。记满了就忘掉最早的。
    private static let maxCount = 100

    private let record: URL?
    private let folders: Mutex<[String]>

    /// - Parameter record: 记在哪个文件里，应用重新打开以后还认得。不给就只在内存里记着。
    init(record: URL?) {
        self.record = record
        let saved = record.flatMap { try? PrivateFile.read(from: $0) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        folders = Mutex(saved ?? [])
    }

    var all: [String] { folders.withLock { $0 } }

    func add(_ folder: String) {
        change { folders in
            if !folders.contains(folder) { folders = Array((folders + [folder]).suffix(Self.maxCount)) }
        }
    }

    func remove(_ folder: String) {
        change { folders in folders.removeAll { $0 == folder } }
    }

    private func change(_ body: (inout [String]) -> Void) {
        folders.withLock { folders in
            let before = folders
            body(&folders)
            // 存不下来不影响传文件，只是应用重新打开以后不记得了。
            if let record, folders != before { try? PrivateFile.write(JSONEncoder().encode(folders), to: record) }
        }
    }
}
