import Foundation
import Testing
@testable import CratePrepCore

@Suite(.serialized) struct DeezerTests {
    @Test func stripsOnlyWholeVersionLabels() {
        #expect(DeezerDownloadClient.query(artist: "A & B", title: "Song (Radio Edit)") == "A B Song Radio")
        #expect(DeezerDownloadClient.query(artist: "X", title: "Song (Remastered)") == "X Song")
        #expect(DeezerDownloadClient.query(artist: "X", title: "Edith Mixtape") == "X Edith Mixtape")
    }

    @Test func readsServiceErrors() {
        func isRetryable(_ text: String) -> Bool { DeezerDownloadClient.apiError(text).isRetryable }
        #expect(isRetryable("Rate limit exceeded"))
        #expect(!isRetryable("Bitrate not available"))
        guard case .notAvailable = DeezerDownloadClient.apiError("FLAC not available") else { Issue.record("wrong error"); return }
    }

    /// An error page must never be saved as a track, and a dropped connection must be retried.
    @Test func refusesFailedDownloads() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let client = DeezerDownloadClient(session: URLSession(configuration: configuration))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for path in ["503", "offline"] {
            FileManager.default.createFile(atPath: file.path, contents: nil)
            do {
                try await client.download(URL(string: "https://stub.invalid/\(path)")!, to: file) { _, _ in }
                Issue.record("\(path) accepted")
            } catch { #expect((error as? DeezerDownloadError)?.isRetryable == true) }
            #expect(try Data(contentsOf: file).isEmpty)
        }
        try await client.download(URL(string: "https://stub.invalid/200")!, to: file) { _, _ in }
        #expect(try Data(contentsOf: file) == Data("body".utf8))
    }
}

private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let status = Int(url.lastPathComponent) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("body".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
