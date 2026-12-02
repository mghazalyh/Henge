import Foundation
import XCTest
@testable import RorkSign

final class FoundrySharedProfilePolicyTests: XCTestCase {
    private func profile(groups: [String] = ["TESTTEAM.*"], debug: Bool = true,
                         expiry: Date = Date().addingTimeInterval(3600),
                         identifier: String = "TESTTEAM.test.original",
                         team: String = "TESTTEAM") throws -> ProvisioningProfile {
        let entitlements: [String: Any] = [
            "application-identifier": identifier,
            "com.apple.developer.team-identifier": team,
            "keychain-access-groups": groups,
            "get-task-allow": debug,
            "unrelated-capability": true,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        return ProvisioningProfile(teamIdentifier: team,
            entitlementsXML: String(decoding: data, as: UTF8.self),
            applicationIdentifier: identifier, expirationDate: expiry,
            developerCertificatesDER: [])
    }

    func testDefaultRemainsStrictAndCompatibilityPreservesLiteralID() throws {
        XCTAssertFalse(AppSigningOptions(bundleIdentifier: "test.generated").foundrySharedProfileExperiment)
        let p = try profile()
        XCTAssertFalse(p.supportsBundleIdentifier("test.generated"))
        let xml = try FoundrySharedProfilePolicy.entitlements(profile: p, bundleIdentifier: "test.generated")
        let signed = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(xml.utf8), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(signed["application-identifier"] as? String, "TESTTEAM.test.original")
        XCTAssertEqual(signed["com.apple.developer.team-identifier"] as? String, "TESTTEAM")
        XCTAssertEqual(signed["keychain-access-groups"] as? [String], ["TESTTEAM.test.generated"])
        XCTAssertEqual(signed["get-task-allow"] as? Bool, true)
        XCTAssertEqual(signed.count, 4)
        XCTAssertTrue(try FoundrySharedProfilePolicy.equalEntitlements(xml, xml))
    }

    func testRejectExpiredDistributionWildcardAndUnauthorizedGroup() throws {
        for invalid in [
            try profile(expiry: Date().addingTimeInterval(-1)),
            try profile(debug: false),
            try profile(identifier: "TESTTEAM.*"),
            try profile(groups: ["TESTTEAM.test.original"]),
            try profile(groups: ["OTHERTEAM.*"]),
        ] {
            XCTAssertThrowsError(try FoundrySharedProfilePolicy.entitlements(profile: invalid, bundleIdentifier: "test.generated"))
        }
    }

    func testRejectReservedAndProfileOwnedIDs() throws {
        let p = try profile()
        for id in ["com.henge.app", "com.henge.app.JITHelper", "test.original", "bad"] {
            XCTAssertThrowsError(try FoundrySharedProfilePolicy.entitlements(profile: p, bundleIdentifier: id))
        }
    }

    func testRejectAdditionalEntitlements() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["arbitrary-capability": true], format: .xml, options: 0)
        XCTAssertThrowsError(try FoundrySharedProfilePolicy.validateOriginalEntitlements(String(decoding: data, as: UTF8.self)))
        XCTAssertNoThrow(try FoundrySharedProfilePolicy.validateOriginalEntitlements(""))
    }
}
