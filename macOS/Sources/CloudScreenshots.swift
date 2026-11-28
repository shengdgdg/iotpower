import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CloudScreenshotID: Equatable {
    let value: String

    init?(_ connectionName: String) {
        let value = connectionName.replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.value = value
    }
}

struct CloudScreenshot: Decodable {
    let name: String
    let time: String
    let url: URL

    private enum CodingKeys: String, CodingKey { case name, time = "gen_time", url }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        if let seconds = try? fields.decode(Int64.self, forKey: .time) {
            time = String(seconds)
        } else {
            time = try fields.decode(String.self, forKey: .time)
        }
        url = try fields.decode(URL.self, forKey: .url)
    }

    var filename: String {
        let path = name.replacingOccurrences(of: "\\", with: "/") as NSString
        let stem = path.lastPathComponent.components(separatedBy: ".").first ?? ""
        let printable = stem.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(printable)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? "IOTPower" : String(trimmed.prefix(120))) + ".png"
    }

    var capturedAt: Date? {
        guard let seconds = Int64(time), (0...253_402_300_799).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: Double(seconds))
    }
}

enum CloudScreenshotError: LocalizedError, Equatable {
    case invalidResponse, http(Int), tooLarge, invalidImage, invalidDownload

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return tr("云截图服务返回了无法识别的数据。")
        case .http(let code): return tr("云截图服务返回 HTTP \(code)。")
        case .tooLarge: return tr("云截图或列表超过大小限制。")
        case .invalidImage: return tr("截图文件不是完整的 PNG。")
        case .invalidDownload: return tr("云截图链接无效或未使用 HTTPS。")
        }
    }
}

struct CloudScreenshotClient {
    static let endpoint = URL(string: "https://iot.openluat.com/api/site/v2/air9000_file")!
    private static let imageLimit = 32 * 1024 * 1024
    private static let privateSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    private let session: URLSession
    private let endpoint: URL

    init() { self.init(endpoint: Self.endpoint, session: Self.privateSession) }

    init(endpoint: URL, session: URLSession) {
        self.endpoint = endpoint
        self.session = session
    }

    func list(for id: CloudScreenshotID) async throws -> [CloudScreenshot] {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw CloudScreenshotError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "device_id", value: id.value)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw CloudScreenshotError.invalidResponse }
        let data = try await request(URLRequest(url: url, timeoutInterval: 30), limit: 4 * 1024 * 1024)
        guard let result = try? JSONDecoder().decode(ScreenshotList.self, from: data),
              result.data.totalCount == (result.data.entries?.count ?? 0) else { throw CloudScreenshotError.invalidResponse }
        return result.data.entries ?? []
    }

    func upload(_ png: Data, for id: CloudScreenshotID, capturedAt: Date) async throws {
        guard png.count <= Self.imageLimit else { throw CloudScreenshotError.tooLarge }
        guard Self.isPNG(png) else { throw CloudScreenshotError.invalidImage }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHHmmssSSS"
        let prefix = id.value.unicodeScalars.map { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
                ? String(scalar) : "_"
        }.joined()
        let filename = "\(prefix)-\(formatter.string(from: capturedAt)).png"
        let boundary = UUID().uuidString
        func field(_ name: String, _ value: String) -> String {
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        var body = Data()
        body.append(contentsOf: field("device_id", id.value).utf8)
        body.append(contentsOf: field("gen_time", String(Int64(floor(capturedAt.timeIntervalSince1970)))).utf8)
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"\(filename)\"\r\nContent-Type: image/png\r\n\r\n".utf8)
        body.append(png)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var upload = URLRequest(url: endpoint, timeoutInterval: 30)
        upload.httpMethod = "POST"
        upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        upload.httpBody = body
        _ = try await request(upload, limit: 64 * 1024)
    }

    func download(_ screenshot: CloudScreenshot, to destination: URL) async throws {
        guard Self.isDownloadURL(screenshot.url) else { throw CloudScreenshotError.invalidDownload }
        let png = try await request(URLRequest(url: screenshot.url, timeoutInterval: 30),
                                    limit: Self.imageLimit, followsDownloadRedirects: true)
        guard Self.isPNG(png) else { throw CloudScreenshotError.invalidImage }
        try Task.checkCancellation()
        try png.write(to: destination, options: .atomic)
    }

    private func request(_ request: URLRequest, limit: Int, followsDownloadRedirects: Bool = false) async throws -> Data {
        let redirects = Redirects(followsDownloadRedirects: followsDownloadRedirects)
        let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
        guard let http = response as? HTTPURLResponse else { throw CloudScreenshotError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw CloudScreenshotError.http(http.statusCode) }
        guard http.expectedContentLength <= Int64(limit) else { throw CloudScreenshotError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw CloudScreenshotError.tooLarge }
            data.append(byte)
        }
        return data
    }

    private static func isPNG(_ data: Data) -> Bool {
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(image) as String? == UTType.png.identifier else { return false }
        return CGImageSourceGetStatus(image) == .statusComplete
    }

    private static func isDownloadURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        let followsDownloadRedirects: Bool

        init(followsDownloadRedirects: Bool) { self.followsDownloadRedirects = followsDownloadRedirects }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard followsDownloadRedirects, let url = request.url, CloudScreenshotClient.isDownloadURL(url) else { return nil }
            return request
        }
    }

    private struct ScreenshotList: Decodable {
        let data: Contents

        struct Contents: Decodable {
            let totalCount: Int
            let entries: [CloudScreenshot]?

            enum CodingKeys: String, CodingKey { case totalCount = "total_count", entries = "data" }
        }
    }
}
