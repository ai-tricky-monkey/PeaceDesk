import PeaceDeskCore
import Foundation

/// 传之前先清点：一共有哪些文件，哪些不传。
enum FileTree {
    /// 第一项是它自己，之后是文件夹里的文件和空文件夹。
    ///
    /// 符号链接不跟进去也不传：它可能指到所选文件夹之外，把用户没想发的东西带出去。
    static func survey(_ top: OpenedFile, limit: Int) throws -> [SurveyedItem] {
        let status = try top.status
        guard status.isFolder else {
            guard status.isRegularFile else { throw FileProblem(.specialFile) }
            return [SurveyedItem(path: [], version: FileVersion(status))]
        }
        var items = [SurveyedItem(path: [])], waiting: [[String]] = [[]]
        while let path = waiting.popLast() {
            try Task.checkCancellation()
            do {
                let folder = path.isEmpty ? top : try OpenedFile(String(localized: "打开文件夹")) {
                    openat(top.descriptor, path.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                }
                let names = try folder.names().sorted()
                if names.isEmpty, !path.isEmpty { items.append(SurveyedItem(path: path)) }
                var inner: [[String]] = []
                for name in names {
                    let path = path + [name]
                    do {
                        try FileName.check(path)
                        guard let status = try folder.status(of: name) else { continue }
                        if status.isFolder {
                            inner.append(path)
                        } else if status.isRegularFile {
                            items.append(SurveyedItem(path: path, version: FileVersion(status)))
                        } else {
                            throw FileProblem(status.isSymbolicLink ? .symbolicLink : .specialFile)
                        }
                    } catch let problem as FileProblem {
                        items.append(SurveyedItem(path: path, problem: problem))
                    }
                }
                waiting += inner.reversed()
            } catch let problem as FileProblem {
                // 顶层读不了就没得传；里面某个文件夹读不了，其余的照传。
                guard !path.isEmpty else { throw problem }
                items.append(SurveyedItem(path: path, problem: problem))
            }
            guard items.count <= limit else { throw FileProblem(.tooManyItems, String(localized: "超过 \(limit) 个，请分开传")) }
        }
        return items
    }
}
