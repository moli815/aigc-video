import XCTest
@testable import BossAI

final class ImagePriceWarningAcceptanceTests: XCTestCase {
    func testWarningsAreBoundedAndConsumedByRequest() {
        let group = UUID().uuidString
        let ids = (0..<12).map { "\(group)-\($0)" }
        defer {
            for id in ids { _ = ImageService.takePriceWarning(id) }
        }
        ImageService.recordPriceWarning("", "unattributed")
        for (index, id) in ids.enumerated() {
            ImageService.recordPriceWarning(id, "field \(index)")
        }
        XCTAssertNil(ImageService.takePriceWarning(""))
        XCTAssertNil(ImageService.takePriceWarning(ids[3]))
        XCTAssertEqual(ImageService.takePriceWarning(ids[11]), "field 11")
        XCTAssertEqual(ImageService.takePriceWarning(ids[4]), "field 4")
        XCTAssertNil(ImageService.takePriceWarning(ids[11]))
        ImageService.recordPriceWarning(ids[10], nil)
        XCTAssertNil(ImageService.takePriceWarning(ids[10]))
    }
}
