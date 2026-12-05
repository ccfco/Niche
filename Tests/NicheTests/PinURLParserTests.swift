import XCTest
@testable import Niche

final class PinURLParserTests: XCTestCase {
    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    func testParsesSinglePath() {
        let parsed = PinURLParser.paths(from: url("niche://pin?path=/Users/me/Notes"))
        XCTAssertEqual(parsed, ["/Users/me/Notes"])
    }

    func testParsesMultiplePathsInOrder() {
        let parsed = PinURLParser.paths(
            from: url("niche://pin?path=/Users/me/A&path=/Users/me/B&path=/Users/me/C")
        )
        XCTAssertEqual(parsed, ["/Users/me/A", "/Users/me/B", "/Users/me/C"])
    }

    func testRoundTripsSpacesHashAndChinese() {
        var components = URLComponents(string: "niche://pin")!
        components.queryItems = [URLQueryItem(name: "path", value: "/Users/me/我的 笔记#1")]
        let parsed = PinURLParser.paths(from: components.url!)
        XCTAssertEqual(parsed, ["/Users/me/我的 笔记#1"])
    }

    func testRejectsForeignSchemeOrHost() {
        XCTAssertEqual(PinURLParser.paths(from: url("https://pin?path=/tmp")), [])
        XCTAssertEqual(PinURLParser.paths(from: url("niche://other?path=/tmp")), [])
    }

    func testIgnoresEmptyAndUnrelatedQueryItems() {
        let parsed = PinURLParser.paths(
            from: url("niche://pin?path=&path=/tmp/a&other=b")
        )
        XCTAssertEqual(parsed, ["/tmp/a"])
    }
}