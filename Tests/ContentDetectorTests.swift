import XCTest
@testable import ClipShelf

final class ContentDetectorTests: XCTestCase {

    func testLooksLikeCodeDetectsSwift() {
        XCTAssertTrue(ContentDetector.looksLikeCode("func hello() {\n    return 1\n}"))
    }

    func testLooksLikeCodeDetectsPython() {
        XCTAssertTrue(ContentDetector.looksLikeCode("def hello():\n    return 1"))
    }

    func testCodeDetectionCountsOnlyNonemptyLinesAcrossSeparators() {
        XCTAssertFalse(ContentDetector.looksLikeCode("\r\nfunc test() {}\r\n \t\n"))
        XCTAssertTrue(ContentDetector.looksLikeCode("func f() {\u{2028}\treturn 3\r}"))
        XCTAssertTrue(ContentDetector.looksLikeCode("func main() {\r\n" + String(repeating: "  \n", count: 10000) + "}"))
    }

    func testCodeDetectionCountsDistinctTokensInMixedLanguageText() {
        XCTAssertTrue(ContentDetector.looksLikeCode("项目\nPUBLIC FUNC Run() {}"))
        XCTAssertTrue(ContentDetector.looksLikeCode("输入 -> 输出\na => b };"))
        XCTAssertFalse(ContentDetector.looksLikeCode("输入 -> 输出\na -> b -> c"))
    }

    func testLooksLikeCodeRejectsPlainText() {
        XCTAssertFalse(ContentDetector.looksLikeCode("hello world"))
    }

    func testHex6Digit() {
        let result = ContentDetector.analyze("#FF0000")
        XCTAssertNotNil(result.color)
        XCTAssertEqual(result.colorString(format: .hex), "#FF0000")
    }

    func testHex3Digit() {
        let result = ContentDetector.analyze("#FFF")
        XCTAssertNotNil(result.color)
        XCTAssertEqual(result.colorString(format: .hex), "#FFFFFF")
    }

    func testHex8DigitWithAlpha() {
        let result = ContentDetector.analyze("#FF000080")
        XCTAssertNotNil(result.color)
    }

    func testHexInvalid() {
        XCTAssertNil(ContentDetector.analyze("#GGG").color)
        XCTAssertNil(ContentDetector.analyze("#12").color)
        XCTAssertNil(ContentDetector.analyze("not a color").color)
    }

    func testRGB() {
        let result = ContentDetector.analyze("rgb(255, 0, 0)")
        XCTAssertNotNil(result.color)
        XCTAssertEqual(result.colorString(format: .hex), "#FF0000")
    }

    func testRGBA() {
        let result = ContentDetector.analyze("rgba(0, 0, 0, 0.5)")
        XCTAssertNotNil(result.color)
        XCTAssertEqual(result.colorString(format: .hex), "#000000")
    }

    func testRGBClampedValues() {
        let result = ContentDetector.analyze("rgb(300, 300, 300)")
        XCTAssertNotNil(result.color)
        XCTAssertEqual(result.colorString(format: .hex), "#FFFFFF")
    }

    func testHSLOutputForPureRed() {
        let result = ContentDetector.analyze("#FF0000")
        let hsl = result.colorString(format: .hsl)
        XCTAssertNotNil(hsl)
        XCTAssertTrue(hsl!.hasPrefix("hsl(0°"))
        XCTAssertTrue(hsl!.contains("100%"))
    }

    func testHSLOutputForGray() {
        let result = ContentDetector.analyze("#808080")
        let hsl = result.colorString(format: .hsl)
        XCTAssertNotNil(hsl)
        XCTAssertTrue(hsl!.hasPrefix("hsl(0°"))
        XCTAssertTrue(hsl!.contains("0%"))
    }

    func testHTTPSURL() {
        let result = ContentDetector.analyze("https://example.com")
        XCTAssertTrue(result.isURL)
        XCTAssertEqual(result.url?.host, "example.com")
    }

    func testHTTPURL() {
        let result = ContentDetector.analyze("http://example.com/path?q=1")
        XCTAssertTrue(result.isURL)
    }

    func testNonURL() {
        XCTAssertFalse(ContentDetector.analyze("just some text").isURL)
        XCTAssertFalse(ContentDetector.analyze("ftp://example.com").isURL)
        XCTAssertFalse(ContentDetector.analyze("example.com").isURL)
    }

    func testURLWithWhitespace() {
        let result = ContentDetector.analyze("  https://example.com  ")
        XCTAssertTrue(result.isURL)
    }

    func testAbsolutePathExists() {
        let result = ContentDetector.analyze("/tmp")
        XCTAssertTrue(result.isFilePath)
        XCTAssertEqual(result.filePath, "/tmp")
    }

    func testTildePathExists() {
        let result = ContentDetector.analyze("~/Desktop")
        XCTAssertTrue(result.isFilePath)
    }

    func testNonExistentPath() {
        let result = ContentDetector.analyze("/this/path/does/not/exist/at/all")
        XCTAssertFalse(result.isFilePath)
    }

    func testFileURLScheme() {
        let result = ContentDetector.analyze("file:///tmp")
        XCTAssertTrue(result.isFilePath)
    }

    func testNonPathText() {
        XCTAssertFalse(ContentDetector.analyze("hello world").isFilePath)
    }

    func testAnalyzeCacheReturnsSameResult() {
        let text = "https://cached-test.example.com"
        let first = ContentDetector.analyze(text)
        let second = ContentDetector.analyze(text)
        XCTAssertEqual(first.url, second.url)
        XCTAssertEqual(first.trimmedText, second.trimmedText)
    }

    func testEmptyStringReturnsEmpty() {
        let result = ContentDetector.analyze("")
        XCTAssertNil(result.color)
        XCTAssertNil(result.url)
        XCTAssertNil(result.filePath)
    }

    func testStaticEmptyConstant() {
        let empty = ContentDetectionResult.empty
        XCTAssertFalse(empty.isURL)
        XCTAssertFalse(empty.isFilePath)
        XCTAssertNil(empty.color)
    }
}
