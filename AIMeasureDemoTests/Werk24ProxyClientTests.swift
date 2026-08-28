import UIKit
import XCTest
@testable import AIMeasureDemo

final class Werk24ProxyClientTests: XCTestCase {
    override func tearDown() {
        Werk24URLProtocolStub.handler = nil
        super.tearDown()
    }

    func testSubmitThenPollReturnsNormalizedAnalysis() async throws {
        let lock = NSLock()
        var requestCount = 0
        Werk24URLProtocolStub.handler = { request in
            lock.lock()
            requestCount += 1
            let currentCount = requestCount
            lock.unlock()

            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer proxy-user-token")
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.path, "/api/v1/drawing-analyses")
                return Self.response(
                    request,
                    status: 202,
                    json: #"{"job_id":"job-1","status":"queued"}"#
                )
            }
            XCTAssertEqual(request.url?.path, "/api/v1/drawing-analyses/job-1")
            XCTAssertEqual(currentCount, 2)
            return Self.response(
                request,
                status: 200,
                json: """
                {
                  "status":"succeeded",
                  "error":null,
                  "result":{
                    "provider":"werk24-v2",
                    "request_id":"vendor-1",
                    "duration_seconds":1.2,
                    "features":[{"category":"dimension","reference_id":"7","label":"10 ±0.1","confidence":0.9}],
                    "metadata":[],
                    "warnings":[]
                  }
                }
                """
            )
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Werk24URLProtocolStub.self]
        let session = URLSession(configuration: configuration)
        let client = Werk24ProxyClient(
            configuration: .init(
                baseURL: try XCTUnwrap(URL(string: "https://proxy.example/api")),
                accessToken: "proxy-user-token"
            ),
            session: session
        )

        let result = try await client.analyze(
            Self.makePage(size: CGSize(width: 600, height: 900)),
            paperSizeMM: CGSize(width: 25.4, height: 38.1)
        )

        XCTAssertEqual(result.requestID, "vendor-1")
        XCTAssertEqual(result.features.first?.label, "10 ±0.1")
        XCTAssertEqual(requestCount, 2)
    }

    func testRejectsNonHTTPSProxyBeforeNetworkRequest() async {
        let client = Werk24ProxyClient(
            configuration: .init(
                baseURL: URL(string: "http://proxy.example")!,
                accessToken: nil
            )
        )

        do {
            _ = try await client.analyze(
                Self.makePage(size: CGSize(width: 600, height: 900)),
                paperSizeMM: CGSize(width: 25.4, height: 38.1)
            )
            XCTFail("Expected invalid proxy configuration")
        } catch let error as Werk24ProxyClient.ClientError {
            XCTAssertEqual(error, .invalidConfiguration)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRejectsA1PaperAndLowResolutionA2Locally() async {
        let client = Werk24ProxyClient(
            configuration: .init(baseURL: URL(string: "https://proxy.example")!, accessToken: nil)
        )
        let page = Self.makePage(size: CGSize(width: 600, height: 900))

        do {
            _ = try await client.analyze(
                page,
                paperSizeMM: CGSize(width: 594, height: 841)
            )
            XCTFail("Expected A1 to be rejected")
        } catch let error as Werk24ProxyClient.ClientError {
            XCTAssertEqual(error, .unsupportedPaperSize)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await client.analyze(
                page,
                paperSizeMM: CGSize(width: 420, height: 594)
            )
            XCTFail("Expected low-resolution A2 to be rejected")
        } catch let error as Werk24ProxyClient.ClientError {
            guard case let .resolutionTooLow(actualDPI) = error else {
                return XCTFail("Unexpected client error: \(error)")
            }
            XCTAssertLessThan(actualDPI, 200)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private static func makePage(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setStroke()
            context.stroke(CGRect(x: 10, y: 10, width: size.width - 20, height: size.height - 20))
        }
    }

    private static func response(
        _ request: URLRequest,
        status: Int,
        json: String
    ) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!,
            Data(json.utf8)
        )
    }
}

private final class Werk24URLProtocolStub: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
