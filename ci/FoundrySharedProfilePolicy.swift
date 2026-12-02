import Foundation

/// Experimental policy for a standalone app using the original, explicit
/// application-identifier entitlement from an existing development profile.
/// This does not establish iOS installation authorization.
enum FoundrySharedProfilePolicy {
    private static let applicationID = "application-identifier"
    private static let teamID = "com.apple.developer.team-identifier"
    private static let keychain = "keychain-access-groups"
    private static let debug = "get-task-allow"

    static func entitlements(profile: ProvisioningProfile, bundleIdentifier: String) throws -> String {
        let team = profile.teamIdentifier
        guard let expiry = profile.expirationDate, expiry > Date(),
              !team.isEmpty,
              bundleIdentifier.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              bundleIdentifier != "com.henge.app", !bundleIdentifier.hasPrefix("com.henge.app."),
              let authorized = profile.explicitAuthorizedBundleIdentifier,
              !authorized.contains("*"), !authorized.isEmpty,
              let literalID = profile.applicationIdentifier,
              literalID == team + "." + authorized,
              !profile.supportsBundleIdentifier(bundleIdentifier) else {
            throw RorkSignError.invalidProvisioningProfile("Shared-profile experiment requires a current, fixed-ID profile and a different valid application identifier.")
        }
        let profileEntitlements = try dictionary(profile.entitlementsXML)
        let group = team + "." + bundleIdentifier
        guard profileEntitlements[applicationID] as? String == literalID,
              profileEntitlements[teamID] as? String == team,
              profileEntitlements[debug] as? Bool == true,
              let groups = profileEntitlements[keychain] as? [String],
              groups.contains(where: { pattern in
                  if pattern == group { return true }
                  guard pattern.hasPrefix(team + "."), pattern.hasSuffix(".*"),
                        !pattern.dropLast().contains("*") else { return false }
                  return group.hasPrefix(String(pattern.dropLast()))
              }) else {
            throw RorkSignError.invalidProvisioningProfile("Shared-profile development entitlement or unique Keychain group is not permitted by the imported profile.")
        }
        let signed: [String: Any] = [
            applicationID: literalID,
            teamID: team,
            keychain: [group],
            debug: true,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: signed, format: .xml, options: 0)
        guard let xml = String(data: data, encoding: .utf8) else {
            throw RorkSignError.invalidEntitlements("Cannot serialize shared-profile entitlements.")
        }
        return xml
    }

    static func validateOriginalEntitlements(_ xml: String) throws {
        if xml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        let requested = try dictionary(xml)
        let allowed = Set([applicationID, teamID, keychain, debug])
        guard Set(requested.keys).isSubset(of: allowed) else {
            throw RorkSignError.invalidEntitlements("Shared-profile experiment refuses apps requesting additional capabilities.")
        }
    }

    static func equalEntitlements(_ lhs: String, _ rhs: String) throws -> Bool {
        let left = try dictionary(lhs) as NSDictionary
        let right = try dictionary(rhs) as NSDictionary
        return left.isEqual(right)
    }

    private static func dictionary(_ xml: String) throws -> [String: Any] {
        guard let result = try PropertyListSerialization.propertyList(
            from: Data(xml.utf8), options: [], format: nil) as? [String: Any] else {
            throw RorkSignError.invalidEntitlements("Expected an entitlement dictionary.")
        }
        return result
    }
}
