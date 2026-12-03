import Foundation

/// Binary-safe HTTPS requests through URLSession (hosting APIs such as Netlify, Vercel, Neocities, cPanel).
public enum HTTPClient {
    static let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE"]

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: configuration)
    }()

    /// Validates the request; throws PROTOCOL_ERROR for anything but an absolute https:// URL and a known method.
    static func makeRequest(_ options: HTTPRequestOptions) throws -> URLRequest {
        guard let url = URL(string: options.url), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            throw TransferError(.protocolError, "Only https:// URLs are allowed.")
        }
        let method = options.method.uppercased()
        guard allowedMethods.contains(method) else {
            throw TransferError(.protocolError, "Unsupported HTTP method \(TransferError.serverText(method, limit: 16)).")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: options.timeout)
        request.httpMethod = method
        for (name, value) in options.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = options.body
        return request
    }

    public static func send(_ options: HTTPRequestOptions) async throws -> HTTPResponseData {
        let request = try makeRequest(options)
        let host = request.url?.host ?? ""
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request, delegate: HTTPSRedirectGuard())
        } catch {
            throw TransferError.fromNetwork(error, host: host, port: request.url?.port ?? 443)
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else {
            throw TransferError(.protocolError, "The server did not send an HTTP response.")
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            guard let name = key as? String else { continue }
            headers[name.lowercased()] = (value as? String) ?? "\(value)"
        }
        return HTTPResponseData(status: http.statusCode, headers: headers, body: data, url: http.url?.absoluteString ?? options.url)
    }
}

/// Follows redirects only to other https:// URLs; otherwise the redirect response itself is returned.
private final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
    }
}
