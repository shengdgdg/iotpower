import Foundation

struct CloudScreenshotTests {
    private static let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNQbPjwHwAE6AKRJn14OAAAAABJRU5ErkJggg==")!
    private static let sampleID = "LOOP+测试:23365"

    static func run(_ root: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = CloudScreenshotClient(endpoint: CloudScreenshotClient.endpoint, session: session)
        let id = CloudScreenshotID("[\(sampleID)]")!
        precondition(id.value == sampleID)
        precondition(CloudScreenshotID("[]") == nil && CloudScreenshotID("COM1\r\nCOM2") == nil)

        try await client.upload(image, for: id, capturedAt: Date(timeIntervalSince1970: 1_700_000_000.75))
        let list = try await client.list(for: id)
        precondition(list.count == 3 && list[0].filename == "拍照.png")
        precondition(list[0].capturedAt == Date(timeIntervalSince1970: 1_700_000_000))
        precondition(list[1].time == "2026-11-28 02:30:00" && list[1].capturedAt == nil)

        let downloaded = root.appendingPathComponent("cloud-截图.png")
        try await client.download(list[0], to: downloaded)
        let saved = try Data(contentsOf: downloaded)
        precondition(saved == image)
        try await expect(.invalidImage) { try await client.download(list[1], to: downloaded) }
        try await expect(.invalidDownload) { try await client.download(list[2], to: downloaded) }
        let retained = try Data(contentsOf: downloaded)
        precondition(retained == saved)

        let empty = try await client.list(for: CloudScreenshotID("empty")!)
        precondition(empty.isEmpty)
        try await expect(.invalidResponse) { _ = try await client.list(for: CloudScreenshotID("malformed")!) }
        try await expect(.http(502)) { _ = try await client.list(for: CloudScreenshotID("offline")!) }
        print("PASS: cloud screenshot multipart upload, encoded connection name, list, PNG download, and service failures")
    }

    private static func expect(_ expected: CloudScreenshotError, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            preconditionFailure("expected \(expected)")
        } catch let error as CloudScreenshotError {
            precondition(error == expected)
        }
    }

    private final class FixtureProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { preconditionFailure("missing fixture URL") }
            var data = Data()
            var status = 200
            if url.host == "images.example.test", url.scheme == "https" {
                data = url.path == "/good" ? image : Data("not a PNG".utf8)
            } else {
                precondition(url.host == CloudScreenshotClient.endpoint.host && url.path == CloudScreenshotClient.endpoint.path)
                if request.httpMethod == "POST" {
                    verifyUpload()
                    status = 204
                } else {
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    switch query?.queryItems?.first?.value {
                    case sampleID:
                        precondition(query?.queryItems?.first?.name == "device_id" && query?.percentEncodedQuery?.contains("%2B") == true)
                        data = Data(#"{"data":{"total_count":3,"data":[{"name":"../拍照.2026.png","gen_time":1700000000,"url":"https://images.example.test/good"},{"name":"other.png","gen_time":"2026-11-28 02:30:00","url":"https://images.example.test/bad"},{"name":"insecure.png","gen_time":"0","url":"http://images.example.test/bad"}]}}"#.utf8)
                    case "empty": data = Data(#"{"data":{"total_count":0,"data":null}}"#.utf8)
                    case "malformed": data = Data(#"{"data":{"total_count":1,"data":[]}}"#.utf8)
                    case "offline": status = 502
                    default: preconditionFailure("unexpected cloud request")
                    }
                }
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        }

        private func verifyUpload() {
            let contentType = "multipart/form-data; boundary="
            guard let header = request.value(forHTTPHeaderField: "Content-Type"), header.hasPrefix(contentType) else {
                preconditionFailure("missing multipart header")
            }
            let boundary = header.dropFirst(contentType.count)
            let body = request.httpBody ?? readBodyStream()
            guard let pngOffset = body.range(of: image) else { preconditionFailure("missing multipart PNG") }
            let fields = String(decoding: body.prefix(upTo: pngOffset.lowerBound), as: UTF8.self)
            precondition(fields.hasPrefix("--\(boundary)\r\n"))
            precondition(fields.contains("name=\"device_id\"\r\n\r\n\(sampleID)\r\n"))
            precondition(fields.contains("name=\"gen_time\"\r\n\r\n1700000000\r\n"))
            precondition(fields.contains("name=\"image\"; filename=\"LOOP____23365-"))
            precondition(fields.hasSuffix(".png\"\r\nContent-Type: image/png\r\n\r\n"))
            precondition(body.suffix(from: pngOffset.upperBound) == Data("\r\n--\(boundary)--\r\n".utf8))
        }

        private func readBodyStream() -> Data {
            guard let stream = request.httpBodyStream else { preconditionFailure("missing multipart body") }
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            var data = Data()
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                precondition(count >= 0)
                guard count > 0 else { return data }
                data.append(contentsOf: buffer.prefix(count))
            }
        }

        override func stopLoading() {}
    }
}
