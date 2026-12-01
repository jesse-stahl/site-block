import XCTest
@testable import SiteBlockCore

final class FirestoreValueTests: XCTestCase {

    private func roundTrip(_ value: FirestoreValue) -> FirestoreValue? {
        guard let data = try? JSONSerialization.data(withJSONObject: value.json),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return FirestoreValue(json: object)
    }

    func testEveryKindRoundTrips() {
        let value: FirestoreValue = .map([
            "s": .string("x"), "i": .integer(1_796_126_400_000), "d": .double(1.5), "b": .bool(true), "n": .null,
            "a": .array([.string("mac"), .integer(2)]),
        ])
        XCTAssertEqual(roundTrip(value), value)
    }

    func testIntegersTravelAsStringsAndWholeDoublesCount() {
        XCTAssertEqual(FirestoreValue(json: ["integerValue": "42"])?.int64Value, 42)
        XCTAssertEqual(FirestoreValue(json: ["doubleValue": 7.0])?.int64Value, 7)
        XCTAssertNil(FirestoreValue(json: ["doubleValue": 7.5])?.int64Value)
        XCTAssertNil(FirestoreValue(json: ["geoPointValue": ["latitude": 1]]))
        XCTAssertEqual(FirestoreValue.integer(5).json["integerValue"] as? String, "5")
    }

    func testDocumentFieldsSkipUnknownKinds() {
        let raw: [String: Any] = ["type": ["stringValue": "blocking_on"], "where": ["geoPointValue": [String: Any]()]]
        let fields = FirestoreFields.parse(raw)
        XCTAssertEqual(fields, ["type": .string("blocking_on")])
        XCTAssertEqual(FirestoreFields.parse(nil), [:])
    }
}
