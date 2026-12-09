import XCTest
@testable import Agenda

/// An unsigned simulator build has no iCloud entitlement, and creating a
/// CKContainer there traps, so CloudKit must stay off unless the
/// entitlements list it.
final class CloudKitAvailabilityTests: XCTestCase {
    private func plist(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    func testNoEntitlementsMeansNoCloudKit() {
        XCTAssertFalse(AgendaCloudKit.entitlementsAllowCloudKit(nil))
        XCTAssertFalse(AgendaCloudKit.entitlementsAllowCloudKit(Data()))
    }

    func testEntitlementsWithoutCloudKit() throws {
        XCTAssertFalse(AgendaCloudKit.entitlementsAllowCloudKit(try plist([
            "application-identifier": "TEAM.example.app",
        ])))
        XCTAssertFalse(AgendaCloudKit.entitlementsAllowCloudKit(try plist([
            "com.apple.developer.icloud-services": ["CloudDocuments"],
        ])))
    }

    func testEntitlementsWithCloudKit() throws {
        XCTAssertTrue(AgendaCloudKit.entitlementsAllowCloudKit(try plist([
            "com.apple.developer.icloud-container-identifiers": ["iCloud.example"],
            "com.apple.developer.icloud-services": ["CloudKit"],
        ])))
    }

    func testDisableSwitchWins() {
        // The test scheme sets AGENDA_DISABLE_CLOUDKIT=1.
        if ProcessInfo.processInfo.environment["AGENDA_DISABLE_CLOUDKIT"] == "1" {
            XCTAssertFalse(AgendaCloudKit.isAvailable)
        }
    }
}
