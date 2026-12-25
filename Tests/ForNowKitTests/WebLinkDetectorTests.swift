import XCTest
@testable import ForNowKit

final class WebLinkDetectorTests: XCTestCase {
    func testSingleWebURLIsDetectedAndTrimmed() {
        XCTAssertEqual(WebLinkDetector.webURLString(from: "  https://example.com/a?b=1#c\n"),
                       "https://example.com/a?b=1#c")
        XCTAssertEqual(WebLinkDetector.webURLString(from: "HTTP://Example.com"), "HTTP://Example.com")
    }

    func testTextStartingWithURLIsNotALink() {
        // macOS 14+ 的 URL(string:) 会把这些文本百分号编码后当成合法 URL。
        XCTAssertNil(WebLinkDetector.webURLString(from: "https://x.com/a b"))
        XCTAssertNil(WebLinkDetector.webURLString(from: "https://x.com/a\n第二行备注"))
        XCTAssertNil(WebLinkDetector.webURLString(from: "https://x.com/a\thttps://y.com/b"))
    }

    func testNonWebOrIncompleteInputIsNotALink() {
        XCTAssertNil(WebLinkDetector.webURLString(from: ""))
        XCTAssertNil(WebLinkDetector.webURLString(from: "   "))
        XCTAssertNil(WebLinkDetector.webURLString(from: "httpx://foo"))
        XCTAssertNil(WebLinkDetector.webURLString(from: "ftp://example.com/file"))
        XCTAssertNil(WebLinkDetector.webURLString(from: "https://"))
        XCTAssertNil(WebLinkDetector.webURLString(from: "just some words"))
    }
}
