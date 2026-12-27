import XCTest
@testable import Fotos

final class MemoryCenterTests: XCTestCase {
    private func asset(_ id: String) -> Asset {
        Asset(id: id, isImage: true, isFavorite: false, date: Date(timeIntervalSince1970: 1_700_000_000), ratio: 1.0,
              durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil)
    }

    /// Removing a photo must keep the place and the person, so later "Show Less" filters still find the memory.
    func testWithoutKeepsPlaceAndPerson() {
        let assets = (1...5).map { asset("a\($0)") }
        let memory = Memory(id: "birthday-p1", title: "Geburtstag", subtitle: "2020–2024", assets: assets, key: assets[0],
                            date: assets[4].date, custom: false, place: "Berlin", personID: "p1", personName: "Anna")

        let result = MemoryCenter.without(["a5"], [memory])

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.assets.map(\.id), ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(result.first?.place, "Berlin")
        XCTAssertEqual(result.first?.personID, "p1")
        XCTAssertEqual(result.first?.personName, "Anna")
    }
}
