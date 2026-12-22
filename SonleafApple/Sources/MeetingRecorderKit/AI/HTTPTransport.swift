import MeetingRecorderCore
import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> (Data, HTTPURLResponse)
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    public let session: URLSession

    private static let privateSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public convenience init() { self.init(session: Self.privateSession) }

    public init(session: URLSession) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw AppStoreError.providerBadResponse(
                    provider: request.url?.host ?? "HTTP",
                    message: uiText("伺服器未回傳有效的 HTTP 回應。")
                )
            }
            return (data, httpResponse)
        } catch let error as AppStoreError {
            throw error
        } catch {
            throw AppStoreError.providerUnavailable(
                provider: request.url?.host ?? "HTTP",
                message: uiText("無法連線，請檢查網絡及服務網址。")
            )
        }
    }

    public func uploadFile(_ request: URLRequest, fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.upload(for: request, fromFile: fileURL)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw AppStoreError.providerBadResponse(
                    provider: request.url?.host ?? "HTTP",
                    message: uiText("伺服器未回傳有效的 HTTP 上傳回應。")
                )
            }
            return (data, httpResponse)
        } catch let error as AppStoreError {
            throw error
        } catch {
            throw AppStoreError.providerUnavailable(
                provider: request.url?.host ?? "HTTP",
                message: uiText("無法連線，請檢查網絡及服務網址。")
            )
        }
    }
}

public enum HTTPUtilities {
    public static func extractRetryAfterSeconds(response: HTTPURLResponse, bodyData: Data) -> Int? {
        for (key, value) in response.allHeaderFields {
            if let keyString = key as? String,
               keyString.caseInsensitiveCompare("Retry-After") == .orderedSame,
               let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let seconds = Int(raw),
               seconds >= 0 {
                return seconds
            }
        }
        if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            if let errorDict = json["error"] as? [String: Any],
               let details = errorDict["details"] as? [[String: Any]] {
                for detail in details {
                    if let retryDelay = detail["retryDelay"] as? String {
                        let cleaned = retryDelay.trimmingCharacters(in: CharacterSet(charactersIn: "sS "))
                        if let seconds = Double(cleaned) {
                            return max(1, Int(ceil(seconds)))
                        }
                    }
                }
            }
        }
        return nil
    }

    public static func extractErrorMessage(from data: Data, statusCode: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorDict = json["error"] as? [String: Any],
               let msg = errorDict["message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let msg = json["message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return String(text.prefix(400))
        }
        return "HTTP \(statusCode)"
    }

    public static func extractJSONObjectString(from rawText: String) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: .newlines)

        var candidate = trimmed
        if let openIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) {
            let afterOpen = lines[(openIndex + 1)...]
            if let closeOffset = afterOpen.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) {
                candidate = lines[(openIndex + 1)..<closeOffset]
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                candidate = afterOpen
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if candidate.hasPrefix("{") || candidate.hasPrefix("[") {
                if candidate.hasPrefix("[") {
                    return candidate
                }
                if let firstBrace = candidate.firstIndex(of: "{"),
                   let lastBrace = candidate.lastIndex(of: "}"),
                   firstBrace <= lastBrace {
                    return String(candidate[firstBrace...lastBrace])
                }
                return candidate
            }
        }

        if let firstBrace = candidate.firstIndex(of: "{"),
           let lastBrace = candidate.lastIndex(of: "}"),
           firstBrace <= lastBrace {
            return String(candidate[firstBrace...lastBrace])
        }
        return candidate
    }

    public static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if let keyStr = key as? String,
               keyStr.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
        }
        return nil
    }
}
