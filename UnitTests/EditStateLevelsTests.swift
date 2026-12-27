import XCTest

/// `EditState.levels` is decoded from persisted JSON, so it can hold fewer than the three numbers the renderer expects.
final class EditStateLevelsTests: XCTestCase {
    private func state(_ json: String) throws -> EditState {
        try JSONDecoder().decode(EditState.self, from: Data(json.utf8))
    }

    /// Levels with fewer than three numbers must not crash `hasPro` and count as no change (the renderer ignores them too).
    func testHasProIgnoresShortLevels() throws {
        XCTAssertFalse(try state(#"{"levels":[]}"#).hasPro)
        XCTAssertFalse(try state(#"{"levels":[0.5]}"#).hasPro)
        XCTAssertFalse(try state(#"{"levels":[0.5,0.8]}"#).hasPro)
        XCTAssertFalse(try state(#"{"levels":[0,1,1]}"#).hasPro)
        XCTAssertTrue(try state(#"{"levels":[0.1,1,1]}"#).hasPro)
    }
}
