import Foundation

/// One HTTP exchange with a server, without any received value in its errors.
public struct ServerHTTPResponse: Sendable {
    public var data: Data
    public var status: Int
    public var retryAfter: String?
    public init(data: Data, status: Int, retryAfter: String? = nil) {
        self.data = data; self.status = status; self.retryAfter = retryAfter
    }
}

/// The injectable transport of server accounts. The dedicated client never touches the
/// sessions of the existing providers.
public protocol ServerFetching: Sendable {
    func fetch(_ request: URLRequest) async throws -> ServerHTTPResponse
}

/// Refuses redirections and every challenge except standard server-trust validation: an untrusted
/// certificate fails the task, and no authentication is ever offered.
final class ServerNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(Self.disposition(for: challenge.protectionSpace.authenticationMethod), nil)
    }

    static func disposition(for method: String) -> URLSession.AuthChallengeDisposition {
        method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(Self.disposition(for: challenge.protectionSpace.authenticationMethod), nil)
    }
}

/// Dedicated ephemeral URLSession: no credentials, no cookies, no cache, direct loopback connections, 15 s per request, a resource timeout, and a streaming read capped at
/// 4 MiB decompressed per response. Only HTTP 200 carries a body; other statuses return it empty.
public struct ServerHTTPClient: ServerFetching {
    public static let maxResponseBytes = 4 * 1024 * 1024
    public static let requestTimeout: TimeInterval = 15
    public static let resourceTimeout: TimeInterval = 15
    private let local: URLSession
    private let remote: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? .ephemeral
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = Self.requestTimeout
        config.timeoutIntervalForResource = Self.resourceTimeout
        config.waitsForConnectivity = false
        remote = URLSession(configuration: config, delegate: ServerNoRedirect(), delegateQueue: nil)
        config.connectionProxyDictionary = [:]
        local = URLSession(configuration: config, delegate: ServerNoRedirect(), delegateQueue: nil)
    }

    public func fetch(_ request: URLRequest) async throws -> ServerHTTPResponse {
        guard let url = request.url, let host = url.host else { throw ErrorKind.invalidConfig }
        let direct = ServerURLValidator.isLiteralLoopback(ServerURLValidator.unbracketed(host))
        guard url.scheme?.lowercased() == "https" || (direct && url.scheme?.lowercased() == "http") else {
            throw ErrorKind.invalidConfig
        }
        let session = direct ? local : remote
        var request = request
        request.timeoutInterval = Self.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw ErrorKind.malformed }
            guard http.statusCode == 200 else {
                // The body of a failure is never read: drain nothing, keep only the status.
                return ServerHTTPResponse(data: Data(), status: http.statusCode,
                                          retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            guard http.mimeType != "application/openmetrics-text" else { throw ErrorKind.malformed }
            var data = Data()
            data.reserveCapacity(min(Self.maxResponseBytes, 64 * 1024))
            for try await byte in bytes {
                data.append(byte)
                guard data.count <= Self.maxResponseBytes else { throw ErrorKind.malformed }
            }
            return ServerHTTPResponse(data: data, status: http.statusCode)
        } catch let error as ErrorKind {
            throw error
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw ErrorKind.timeout
            case .cancelled: throw ErrorKind.cancelled
            default: throw Self.networkFailure(error)
            }
        } catch {
            throw Task.isCancelled ? ErrorKind.cancelled : ErrorKind.network
        }
    }

    /// A local-network permission refusal is identifiable and distinct from a general failure.
    static func networkFailure(_ error: URLError) -> ErrorKind {
        if let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EPERM) {
            return .permissionRequired
        }
        return .network
    }
}
