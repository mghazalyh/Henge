import Foundation
import SwiftUI
import Security
import UniformTypeIdentifiers
import RorkSign

private struct SigningCredentials: Codable, Sendable {
    let p12: Data
    let profile: Data
    let password: String
}

private enum SigningVault {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.henge.foundry.signing",
         kSecAttrAccount as String: "local-signing-identity"]
    }
    static func load() throws -> SigningCredentials? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SigningFailure("Cannot read signing Keychain (\(status)).")
        }
        return try JSONDecoder().decode(SigningCredentials.self, from: data)
    }
    static func save(_ value: SigningCredentials) throws {
        let data = try JSONEncoder().encode(value)
        let attributes = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            attributes.forEach { q[$0.key] = $0.value }
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SigningFailure("Cannot save signing Keychain (\(status)).") }
    }
    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SigningFailure("Cannot clear signing Keychain (\(status)).")
        }
    }
}
struct SigningFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct FoundrySignedArtifact: Sendable {
    let url: URL
    let bundleID: String
    let title: String
    let version: String
}

private enum FoundrySigner {
    static func sign(input: URL, credentials: SigningCredentials, bundleID: String,
                     title: String, version: String) throws -> FoundrySignedArtifact {
        guard bundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              bundleID != Bundle.main.bundleIdentifier,
              !bundleID.hasPrefix("com.henge.app.") else {
            throw SigningFailure("Enter a valid application identifier other than Foundry's own identifier.")
        }
        guard version.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil,
              !title.isEmpty else {
            throw SigningFailure("Enter a display name and numeric version.")
        }
        let profile = try RorkSigner.decodeProvisioningProfile(credentials.profile)
        guard let expiry = profile.expirationDate, expiry > Date(),
              let allowed = profile.authorizedBundleIdentifier else {
            throw SigningFailure("The provisioning profile is expired or has no application identifier.")
        }
        let matches = allowed == "*" ||
            (allowed.hasSuffix(".*") && bundleID.hasPrefix(String(allowed.dropLast()))) ||
            allowed == bundleID
        guard matches else { throw SigningFailure("The provisioning profile does not authorize this bundle identifier.") }
        _ = try RorkSigner.validatedTeamIdentifier(provisioningProfileData: credentials.profile,
                                                    credentialData: credentials.p12,
                                                    password: credentials.password)
        let identity = try SigningIdentity(pkcs12Data: credentials.p12, password: credentials.password)
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("Signed-\(UUID().uuidString).ipa")
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: output) } }
        let report = try RorkSigner.signIPA(at: input, outputURL: output, identity: identity,
            options: AppSigningOptions(bundleIdentifier: bundleID,
                rootProvisioningProfile: credentials.profile,
                entitlementsResourceName: "Entitlements.plist",
                displayName: title, bundleVersion: version))
        guard !report.signedCodePaths.isEmpty,
              report.embeddedProvisioningProfilePaths.contains(report.appBundlePath + "/embedded.mobileprovision"),
              let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw SigningFailure("The signer did not report signed code and an embedded root profile.")
        }
        success = true
        return FoundrySignedArtifact(url: output, bundleID: bundleID, title: title, version: version)
    }
}

struct FoundrySigningView: View {
    private enum ImportKind { case ipa, certificate, profile, tls }
    let initialIPA: URL?
    @State private var ipa: URL?
    @State private var p12: Data?
    @State private var profile: Data?
    @State private var password = ""
    @State private var bundleID = ""
    @State private var title = ""
    @State private var version = "1.0"
    @State private var saveIdentity = false
    @State private var busy = false
    @State private var notice = ""
    @State private var output: FoundrySignedArtifact?
    @State private var importKind: ImportKind = .ipa
    @State private var importing = false
    @State private var showConfirm = false
    @State private var showInstallConfirm = false
    @State private var installingPaired = false
    @State private var pairedStatus = ""
    @AppStorage("foundry.nativeSigning.installedIDs") private var installedIDs = ""
    @State private var tlsData: Data?
    @State private var tlsPassword = ""
    @StateObject private var installer = FoundryLocalInstaller()

    init(initialIPA: URL?) {
        self.initialIPA = initialIPA
        _ipa = State(initialValue: initialIPA)
    }
    private func choose(_ kind: ImportKind) {
        importKind = kind
        importing = true
    }
    private var importTypes: [UTType] {
        let ext: String
        switch importKind {
        case .ipa: ext = "ipa"
        case .certificate, .tls: ext = "p12"
        case .profile: ext = "mobileprovision"
        }
        return [UTType(filenameExtension: ext) ?? .data, .data]
    }
    var body: some View {
        Form {
            Section("Input") {
                Text(ipa?.lastPathComponent ?? "No IPA selected")
                Button("Choose IPA") { choose(.ipa) }
                TextField("Authorized bundle identifier", text: $bundleID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Display name", text: $title)
                TextField("Version", text: $version)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Use a unique identifier authorized by your profile. Reusing an installed app's identifier may replace that app.")
                    .font(.caption)
            }.disabled(busy || installingPaired || installer.running)
            Section("Local signing identity") {
                Button(p12 == nil ? "Import signing P12" : "Replace signing P12") { choose(.certificate) }
                Button(profile == nil ? "Import mobileprovision" : "Replace mobileprovision") { choose(.profile) }
                SecureField("P12 password", text: $password)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Remember in device-only Keychain", isOn: $saveIdentity)
                Button("Forget signing identity", role: .destructive) {
                    do {
                        try SigningVault.clear()
                        p12 = nil; profile = nil; password = ""; saveIdentity = false
                        notice = "Signing identity cleared."
                    } catch { notice = error.localizedDescription }
                }
                Text("Signing credentials are never sent to OpenCode Go or an external signing server.")
                    .font(.caption)
            }.disabled(busy || installingPaired || installer.running)
            Section("Sign") {
                Button(busy ? "Signing…" : "Sign IPA") { showConfirm = true }
                    .disabled(busy || installingPaired || installer.running || ipa == nil || p12 == nil || profile == nil || bundleID.isEmpty || title.isEmpty)
                if let output {
                    ShareLink(item: output.url) { Label("Share signed IPA", systemImage: "square.and.arrow.up") }
                    Text("Signed for \(output.bundleID). Installation is a separate system operation.").font(.caption)
                }
                if !notice.isEmpty { Text(notice).font(.caption) }
            }
            Section("Install through paired iPhone") {
                Text("Uses the existing Foundry pairing file and LocalDevVPN. No extra signing application or HTTPS identity is needed. Keep Foundry open while the system installs.")
                    .font(.caption)
                Button(installingPaired ? "Installing…" : "Install signed IPA on this iPhone") { showInstallConfirm = true }
                    .disabled(output == nil || busy || installingPaired || installer.running || !HengeBuiltInJIT.isAvailable || !JITPairingFileStore.exists)
                if !pairedStatus.isEmpty { Text(pairedStatus).font(.caption) }
            }
            Section("Install via HTTPS (experimental fallback)") {
                Text("Requires a separate HTTPS server identity trusted by iOS, with an IP subject alternative name for 127.0.0.1. The installation service listens only on this phone. No certificate trust checks are disabled.")
                    .font(.caption)
                Button(tlsData == nil ? "Import HTTPS server P12" : "Replace HTTPS server P12") { choose(.tls) }
                    .disabled(installer.running || installingPaired || busy)
                SecureField("HTTPS P12 password", text: $tlsPassword)
                    .disabled(installer.running || installingPaired || busy)
                Button("Install signed IPA") {
                    guard let output, let tlsData else { return }
                    installer.start(artifact: output, tlsData: tlsData, password: tlsPassword)
                }.disabled(output == nil || tlsData == nil || busy || installingPaired || installer.running)
                if installer.running {
                    Button("Stop local installer", role: .destructive) { installer.stop() }
                }
                if !installer.status.isEmpty { Text(installer.status).font(.caption) }
            }
        }
        .navigationTitle("Sign & Install")
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes) { result in
            do {
                let url = try result.get()
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                switch importKind {
                case .ipa:
                    guard url.pathExtension.lowercased() == "ipa" else { throw SigningFailure("Select an IPA file.") }
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FoundrySigningInputs", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let dest = folder.appendingPathComponent(UUID().uuidString + ".ipa")
                    try FileManager.default.copyItem(at: url, to: dest)
                    ipa = dest; output = nil
                case .certificate, .tls, .profile:
                    let maxSize = 4 * 1024 * 1024
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxSize else {
                        throw SigningFailure("Credential file exceeds the import limit.")
                    }
                    let data = try Data(contentsOf: url)
                    guard !data.isEmpty, data.count <= maxSize else { throw SigningFailure("Invalid credential file size.") }
                    switch importKind {
                    case .certificate: p12 = data; output = nil
                    case .profile:
                        let parsed = try RorkSigner.decodeProvisioningProfile(data)
                        profile = data; output = nil
                        if let allowed = parsed.authorizedBundleIdentifier, !allowed.contains("*") { bundleID = allowed }
                    case .tls: tlsData = data
                    case .ipa: break
                    }
                }
            } catch { notice = error.localizedDescription }
        }
        .confirmationDialog("Sign this application?", isPresented: $showConfirm, titleVisibility: .visible) {
            Button("Sign \(bundleID)") { sign() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only sign code you own or trust. The original unsigned IPA will be preserved.") }
        .confirmationDialog("Install this signed app?", isPresented: $showInstallConfirm, titleVisibility: .visible) {
            Button("Install") { installPaired() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The paired installer refuses to replace an existing app unless its identifier was previously installed by this signing workspace. Updates still require your confirmation.")
        }
        .task {
            if p12 == nil {
                do {
                    if let stored = try SigningVault.load() {
                        p12 = stored.p12; profile = stored.profile; password = stored.password; saveIdentity = true
                        let parsed = try RorkSigner.decodeProvisioningProfile(stored.profile)
                        if let allowed = parsed.authorizedBundleIdentifier, !allowed.contains("*") { bundleID = allowed }
                    }
                } catch { notice = "Unable to load saved identity. Import it again." }
            }
        }
        .onDisappear { installer.stop() }
    }
    private func installPaired() {
        guard let output, !installingPaired, !busy, !installer.running else { return }
        do {
            let pairing = try JITPairingFileStore.data()
            let previous = Set(installedIDs.split(separator: "\n").map(String.init))
            let request = HengeJITRequest.install(pairingData: pairing, bundleID: output.bundleID,
                                                  version: output.version, allowUpdate: previous.contains(output.bundleID))
            installingPaired = true
            pairedStatus = "Sending signed IPA to the paired installation service…"
            HengeBuiltInJIT.send(request, file: output.url) { result in
                installingPaired = false
                switch result {
                case .success(let response):
                    pairedStatus = response.message
                    if response.success {
                        var ids = Set(installedIDs.split(separator: "\n").map(String.init))
                        ids.insert(output.bundleID)
                        installedIDs = ids.sorted().joined(separator: "\n")
                    }
                case .failure(let error):
                    pairedStatus = error.localizedDescription
                }
            }
        } catch { pairedStatus = error.localizedDescription }
    }

    private func sign() {
        guard let ipa, let p12, let profile, !busy else { return }
        let credentials = SigningCredentials(p12: p12, profile: profile, password: password)
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ver = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let remember = saveIdentity
        busy = true; output = nil; notice = "Signing locally…"
        Task {
            defer { busy = false }
            do {
                let signed = try await Task.detached(priority: .userInitiated) {
                    try FoundrySigner.sign(input: ipa, credentials: credentials, bundleID: id, title: name, version: ver)
                }.value
                output = signed
                notice = "Signing completed. iOS installation has not been verified."
                if remember { try SigningVault.save(credentials) }
                else { try SigningVault.clear() }
            } catch {
                let message = error.localizedDescription
                notice = credentials.password.isEmpty ? message : message.replacingOccurrences(of: credentials.password, with: "[redacted]")
            }
        }
    }
}
