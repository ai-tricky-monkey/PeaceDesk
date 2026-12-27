import Foundation

extension PublishedRelease {
    /// 问 GitHub 最新的是哪一版。
    ///
    /// 发出去的只有这一个请求。系统默认会在里面写上应用的版本、系统的版本和这台 Mac 的语言，都换掉；Cookie 和缓存也不留。
    static func latest(from address: URL = queryAddress, using configuration: URLSessionConfiguration = .leavingNoTrace) async -> Result<Self, UpdateProblem> {
        var request = URLRequest(url: address)
        for (name, value) in ["User-Agent": applicationName, "Accept": "application/vnd.github+json", "Accept-Language": "*"] { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: configuration)
        // 回答太大时不等它发完。
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: StaysOnSameHost())
            if let problem = UpdateProblem(status: (response as? HTTPURLResponse)?.statusCode ?? 0) { return .failure(problem) }
            var reply = Data()
            for try await byte in bytes {
                guard reply.count < maximumReplyBytes else { return .failure(.unreadable) }
                reply.append(byte)
            }
            return .success(try Self(reply: reply))
        } catch {
            return .failure(error as? UpdateProblem ?? UpdateProblem(error))
        }
    }
}

extension URLSessionConfiguration {
    static var leavingNoTrace: URLSessionConfiguration {
        let configuration = ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        // 前一个是多久没动静，后一个是总共多久。
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        return configuration
    }
}

/// 仓库改名以后，GitHub 会让人转到 api.github.com 上的新地址，要跟过去。叫人去别处的一律不跟：说好了只问 GitHub。
final class StaysOnSameHost: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        let asked = task.originalRequest?.url, next = request.url
        return next?.scheme == asked?.scheme && next?.host() == asked?.host() ? request : nil
    }
}
