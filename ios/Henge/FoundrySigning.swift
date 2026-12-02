import Foundation
import SwiftUI
import Security
import UniformTypeIdentifiers
import RorkSign
import UIKit
import OSLog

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

private struct FoundrySigningStageError: LocalizedError {
    let stage: String
    let underlying: Error
    var errorDescription: String? { "\(stage): \(underlying.localizedDescription)" }
}

private enum FoundrySigner {
    static func profileAllowsDebug(_ profile: ProvisioningProfile) throws -> Bool {
        guard let entitlements = try PropertyListSerialization.propertyList(
            from: Data(profile.entitlementsXML.utf8), options: [], format: nil) as? [String: Any] else {
            throw SigningFailure("The profile has no readable entitlement dictionary.")
        }
        return entitlements["get-task-allow"] as? Bool == true
    }

    static func profileSummary(_ data: Data) throws -> String {
        let profile = try RorkSigner.decodeProvisioningProfile(data)
        let debug = try profileAllowsDebug(profile)
        return debug ? "Development profile (debugging allowed)" : "Non-development profile (debugging not allowed)"
    }

    static func sign(input: URL, credentials: SigningCredentials, bundleID: String,
                     title: String, version: String, sharedProfileExperiment: Bool) throws -> FoundrySignedArtifact {
        var stage = "input_validation"
        do {
        guard bundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              bundleID != "com.henge.app", bundleID != Bundle.main.bundleIdentifier,
              !bundleID.hasPrefix("com.henge.app.") else {
            throw SigningFailure("Enter a valid application identifier other than Foundry's own identifier.")
        }
        guard version.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil,
              !title.isEmpty else {
            throw SigningFailure("Enter a display name and numeric version.")
        }
        stage = "profile_decode"
        let profile = try RorkSigner.decodeProvisioningProfile(credentials.profile)
        stage = "profile_expiration"
        guard let expiry = profile.expirationDate, expiry > Date(),
              profile.authorizedBundleIdentifier != nil else {
            throw SigningFailure("The provisioning profile is expired or has no application identifier.")
        }
        stage = "profile_authorization"
        let matches = profile.supportsBundleIdentifier(bundleID)
        guard matches || sharedProfileExperiment else {
            throw SigningFailure("The profile does not authorize this bundle identifier. The explicit shared-profile experiment is separate from normal signing.")
        }
        if !matches && sharedProfileExperiment {
            guard try profileAllowsDebug(profile) else {
                throw SigningFailure("The selected profile does not allow debugging. The shared-profile development mode requires the existing development mobileprovision and its matching development P12. No provisioning changes are needed.")
            }
        }
        stage = "p12_decode"
        let imported = try SigningIdentity(pkcs12Data: credentials.p12, password: credentials.password)
        stage = "certificate_membership"
        guard profile.developerCertificatesDER.contains(imported.certificateDER) else {
            throw SigningFailure("The P12 certificate is not in the selected provisioning profile. Import the matching certificate and profile pair.")
        }
        stage = "identity_validation"
        let identity = try imported.withTeamIdentifier(profile.teamIdentifier)
        guard identity.certificateExpirationDate > Date() else {
            throw SigningFailure("The signing certificate has expired.")
        }
        stage = "output_preparation"
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("Signed-\(UUID().uuidString).ipa")
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: output) } }
        var options = AppSigningOptions(bundleIdentifier: bundleID,
            rootProvisioningProfile: credentials.profile,
            entitlementsResourceName: "Entitlements.plist",
            displayName: title, bundleVersion: version)
        options.foundrySharedProfileExperiment = !matches && sharedProfileExperiment
        stage = "ipa_signing"
        let report = try RorkSigner.signIPA(at: input, outputURL: output, identity: identity,
            options: options)
        stage = "signed_output_verification"
        guard !report.signedCodePaths.isEmpty,
              report.embeddedProvisioningProfilePaths.contains(report.appBundlePath + "/embedded.mobileprovision"),
              let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw SigningFailure("The signer did not report signed code and an embedded root profile.")
        }
        success = true
        return FoundrySignedArtifact(url: output, bundleID: bundleID, title: title, version: version)
        } catch {
            throw FoundrySigningStageError(stage: stage, underlying: error)
        }
    }
}

// Local, bounded, metadata-only trace. Never record URLs, filenames, contents,
// passwords, profile identifiers, or NSError.userInfo/localizedDescription.
@MainActor
private enum FoundryPickerTrace {
    private static let logger = Logger(subsystem: "com.henge.app", category: "SigningPicker")
    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shared", isDirectory: true)
            .appendingPathComponent("SigningPickerDiagnostics.txt")
    }
    static func errorCode(_ error: Error) -> String {
        let e = error as NSError
        let domain = String(e.domain.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }.prefix(100))
        return "\(domain):\(e.code)"
    }
    @discardableResult
    static func record(_ message: String) -> Bool {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        logger.info("\(message, privacy: .public)")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var previous = Data()
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let length = try handle.seekToEnd()
                try handle.seek(toOffset: length > 48 * 1024 ? length - 48 * 1024 : 0)
                previous = try handle.readToEnd() ?? Data()
                if length > 48 * 1024, let newline = previous.firstIndex(of: 10) {
                    previous.removeSubrange(previous.startIndex...newline)
                }
            }
            previous.append(Data(line.utf8))
            try previous.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            logger.error("trace persistence failed: \(errorCode(error), privacy: .public)")
            return false
        }
    }
}

struct FoundrySigningView: View {
    private enum ImportKind: String { case ipa, certificate, profile
        var extensions: [String] {
            switch self {
            case .ipa: return ["ipa"]
            case .certificate: return ["p12", "pfx"]
            case .profile: return ["mobileprovision"]
            }
        }
    }
    private struct ImportRequest: Identifiable {
        let id = UUID()
        let kind: ImportKind
        let asCopy: Bool
        var tag: String { "request=\(id.uuidString) kind=\(kind.rawValue)" }
        var types: [UTType] {
            var result: [UTType] = [.item, .data, .content]
            for ext in kind.extensions {
                if let type = UTType(filenameExtension: ext), !result.contains(type) {
                    result.append(type)
                }
            }
            return result
        }
    }
    private struct SigningDocumentPicker: UIViewControllerRepresentable {
        let request: ImportRequest
        let completion: ([URL]?) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(request: request, completion: completion) }
        func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: request.types, asCopy: request.asCopy)
            picker.allowsMultipleSelection = false
            picker.delegate = context.coordinator
            FoundryPickerTrace.record("\(request.tag) controller_created copy=\(request.asCopy) types=\(request.types.map(\.identifier).joined(separator: ","))")
            return picker
        }
        func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

        @MainActor
        final class Coordinator: NSObject, UIDocumentPickerDelegate {
            let request: ImportRequest
            let completion: ([URL]?) -> Void
            private var finished = false
            init(request: ImportRequest, completion: @escaping ([URL]?) -> Void) {
                self.request = request
                self.completion = completion
            }
            func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
                guard !finished else { return }
                finished = true
                FoundryPickerTrace.record("\(request.tag) delegate_selected count=\(urls.count)")
                completion(urls)
            }
            func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
                guard !finished else { return }
                finished = true
                FoundryPickerTrace.record("\(request.tag) delegate_cancelled")
                completion(nil)
            }
        }
    }
    let initialIPA: URL?
    @State private var ipa: URL?
    @State private var p12: Data?
    @State private var profile: Data?
    @State private var password = ""
    @State private var bundleID = ""
    @State private var title = ""
    @State private var version = "1.0"
    @State private var saveIdentity = false
    @State private var sharedProfileExperiment = false
    @State private var busy = false
    @State private var notice = ""
    @State private var output: FoundrySignedArtifact?
    @State private var pickerRequest: ImportRequest?
    @State private var activePicker: ImportRequest?
    @State private var pickerLifecycle = FoundryPickerLifecycle()
    @State private var openInPlace = false
    @State private var traceStatus = ""
    @State private var traceAvailable = false
    @State private var showConfirm = false
    @State private var profileSummary = "No profile loaded"
    @State private var showInstallConfirm = false
    @State private var installingPaired = false
    @State private var pairedStatus = ""
    @AppStorage("foundry.nativeSigning.installedIDs") private var installedIDs = ""

    init(initialIPA: URL?) {
        self.initialIPA = initialIPA
        _ipa = State(initialValue: initialIPA)
    }
    private func trace(_ message: String) {
        let saved = FoundryPickerTrace.record(message)
        traceAvailable = FileManager.default.fileExists(atPath: FoundryPickerTrace.url.path)
        traceStatus = saved ? message : message + " (local trace write failed; see system log)"
    }
    private func choose(_ kind: ImportKind) {
        guard pickerLifecycle.canStart else {
            trace("presentation_rejected another_request_active")
            return
        }
        let request = ImportRequest(kind: kind, asCopy: !openInPlace)
        guard pickerLifecycle.begin(request.id) else { return }
        activePicker = request
        notice = ""
        trace("\(request.tag) button_tapped copy=\(request.asCopy)")
        pickerRequest = request
    }
    private func finishImport(_ request: ImportRequest, urls: [URL]?) {
        guard pickerLifecycle.acceptCallback(request.id) else {
            trace("\(request.tag) stale_or_duplicate_callback")
            return
        }
        trace("\(request.tag) callback_accepted after_dismiss=\(pickerLifecycle.dismissed)")
        defer { if !pickerLifecycle.dismissed { pickerRequest = nil } }
        guard let urls else {
            notice = "File selection cancelled."
            trace("\(request.tag) cancelled")
            return
        }
        guard urls.count == 1, let url = urls.first else {
            notice = "The picker did not return exactly one file."
            trace("\(request.tag) invalid_selection_count=\(urls.count)")
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        // UIKit copy mode creates an app-local temporary copy. Remove only
        // credential copies known to be inside our own temporary directory.
        defer {
            if request.asCopy, request.kind != .ipa, url.isFileURL {
                let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
                let candidate = url.resolvingSymlinksInPath().standardizedFileURL.path
                if candidate.hasPrefix(temp.hasSuffix("/") ? temp : temp + "/") {
                    do {
                        try FileManager.default.removeItem(at: url)
                        trace("\(request.tag) temporary_credential_copy_removed")
                    } catch {
                        trace("\(request.tag) temporary_copy_cleanup_failed error=\(FoundryPickerTrace.errorCode(error))")
                    }
                }
            }
        }
        var stage = "selection_validation"
        do {
            let ext = url.pathExtension.lowercased()
            let extensionMatches = request.kind.extensions.contains(ext)
            trace("\(request.tag) selected file_url=\(url.isFileURL) expected_extension=\(extensionMatches) scope=\(accessing)")
            guard url.isFileURL, extensionMatches else {
                throw SigningFailure("Select a \(request.kind.extensions.map { "." + $0 }.joined(separator: " or ")) file.")
            }
            stage = "resource_metadata"
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey, .isUbiquitousItemKey])
                let type = values.contentType
                // Only disclose standardized type relationships, not provider identifiers.
                trace("\(request.tag) metadata regular=\(String(describing: values.isRegularFile)) size=\(values.fileSize.map(String.init) ?? "unknown") data_type=\(type?.conforms(to: .data) ?? false) item_type=\(type?.conforms(to: .item) ?? false) cloud=\(values.isUbiquitousItem ?? false)")
                guard values.isRegularFile != false else { throw SigningFailure("Select a regular file, not a directory.") }
                if request.kind != .ipa, let size = values.fileSize, size > 4 * 1024 * 1024 {
                    throw SigningFailure("Credential file exceeds the import limit.")
                }
            } catch let failure as SigningFailure {
                throw failure
            } catch {
                // Some document providers omit metadata. The actual coordinated
                // read below still enforces the credential size limit.
                trace("\(request.tag) metadata_unavailable error=\(FoundryPickerTrace.errorCode(error))")
            }
            stage = "coordinated_read"
            trace("\(request.tag) read_begin")
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordinationError: NSError?
            var readResult: Result<(URL?, Data?), Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                readResult = Result {
                    switch request.kind {
                    case .ipa:
                        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FoundrySigningInputs", isDirectory: true)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let dest = folder.appendingPathComponent(UUID().uuidString + ".ipa")
                        try FileManager.default.copyItem(at: source, to: dest)
                        return (dest, nil)
                    case .certificate, .profile:
                        let maxSize = 4 * 1024 * 1024
                        let handle = try FileHandle(forReadingFrom: source)
                        defer { try? handle.close() }
                        var data = Data()
                        while data.count <= maxSize {
                            guard let chunk = try handle.read(upToCount: min(64 * 1024, maxSize + 1 - data.count)), !chunk.isEmpty else { break }
                            data.append(chunk)
                        }
                        guard !data.isEmpty, data.count <= maxSize else {
                            throw SigningFailure("Invalid credential file size.")
                        }
                        return (nil, data)
                    }
                }
            }
            if let coordinationError { throw coordinationError }
            guard let readResult else { throw SigningFailure("File provider did not supply readable data.") }
            let (destination, data) = try readResult.get()
            stage = "validate_import"
            switch request.kind {
            case .ipa:
                guard let destination else { throw SigningFailure("IPA copy missing.") }
                ipa = destination; output = nil
                notice = "IPA loaded."
            case .certificate:
                guard let data else { throw SigningFailure("Certificate data missing.") }
                p12 = data; output = nil
                notice = "Certificate file loaded: \(url.lastPathComponent)."
            case .profile:
                guard let data else { throw SigningFailure("Profile data missing.") }
                let parsed = try RorkSigner.decodeProvisioningProfile(data)
                profileSummary = try FoundrySigner.profileSummary(data)
                profile = data; output = nil
                trace("profile_import debug_allowed=\(try FoundrySigner.profileAllowsDebug(parsed))")
                notice = "Profile loaded: \(parsed.authorizedBundleIdentifier ?? "unknown identifier"). Application identifier unchanged."
            }
            trace("\(request.tag) import_success bytes=\(data?.count.description ?? "copied")")
        } catch {
            notice = error.localizedDescription
            trace("\(request.tag) import_failed stage=\(stage) error=\(FoundryPickerTrace.errorCode(error))")
        }
    }
    var body: some View {
        Form {
            Section("Input") {
                Text(ipa?.lastPathComponent ?? "No IPA selected")
                Button("Choose IPA") { choose(.ipa) }
                TextField("Application bundle identifier", text: $bundleID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Display name", text: $title)
                TextField("Version", text: $version)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Use a unique identifier. Never reuse the identifier of an unrelated installed app.")
                    .font(.caption)
                Toggle("Experimental shared-profile signing", isOn: $sharedProfileExperiment)
                if sharedProfileExperiment {
                    Text("Standalone apps only. Retains the original app bundle identifier and the existing profile's application-identifier entitlement. The profile does not authorize the different bundle ID; iOS may refuse installation. No profile or certificate is changed.")
                        .font(.caption)
                }
            }.disabled(busy || installingPaired)
            Section("Local signing identity") {
                Button(p12 == nil ? "Import signing P12" : "Replace signing P12") { choose(.certificate) }
                Button(profile == nil ? "Import mobileprovision" : "Replace mobileprovision") { choose(.profile) }
                Text(profileSummary).font(.caption)
                SecureField("P12 password", text: $password)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Remember in device-only Keychain", isOn: $saveIdentity)
                Button("Forget signing identity", role: .destructive) {
                    do {
                        try SigningVault.clear()
                        p12 = nil; profile = nil; password = ""; saveIdentity = false
                        profileSummary = "No profile loaded"
                        notice = "Signing identity cleared."
                    } catch { notice = error.localizedDescription }
                }
                Text("Signing credentials are never sent to OpenCode Go or an external signing server.")
                    .font(.caption)
            }.disabled(busy || installingPaired)
            Section("Sign") {
                Button(busy ? "Signing…" : "Sign IPA") { requestSigning() }
                    .disabled(busy || installingPaired || !pickerLifecycle.canStart)
                Text("IPA: \(ipa == nil ? "missing" : "loaded") · P12: \(p12 == nil ? "missing" : "loaded") · Profile: \(profile == nil ? "missing" : "loaded")")
                    .font(.caption)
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
                    .disabled(output == nil || busy || installingPaired || !HengeBuiltInJIT.isAvailable || !JITPairingFileStore.exists)
                if !pairedStatus.isEmpty { Text(pairedStatus).font(.caption) }
            }
            Section("File picker diagnostics") {
                Toggle("Alternate picker mode: open in place", isOn: $openInPlace)
                    .disabled(!pickerLifecycle.canStart || busy || installingPaired)
                Text("Default: import a copy. Use the alternate mode if a Files provider refuses selection. The trace stays on this device and excludes names, paths, passwords and file contents.")
                    .font(.caption)
                if !traceStatus.isEmpty {
                    Text(traceStatus).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if traceAvailable {
                    ShareLink(item: FoundryPickerTrace.url) { Label("Share picker diagnostics", systemImage: "square.and.arrow.up") }
                }
            }
            Section("Installation safety") {
                Text("Installation uses the paired service to check existing application identifiers. The experimental HTTPS route is unavailable until it can enforce the same ownership checks.")
                    .font(.caption)
            }
        }
        .navigationTitle("Sign & Install")
        .sheet(item: $pickerRequest, onDismiss: {
            if let request = activePicker, pickerLifecycle.dismiss(request.id) {
                trace("\(request.tag) sheet_dismissed callback=\(pickerLifecycle.completed)")
                // UIKit may deliver the selection after SwiftUI's onDismiss.
                // Keep the request valid until its callback or an explicit new request.
                if !pickerLifecycle.completed {
                    trace("\(request.tag) awaiting_delegate_after_dismiss")
                }
            }
        }) { request in
            SigningDocumentPicker(request: request) { urls in
                finishImport(request, urls: urls)
            }
            .onAppear { FoundryPickerTrace.record("\(request.tag) sheet_appeared") }
        }
        .confirmationDialog("Sign this application?", isPresented: $showConfirm, titleVisibility: .visible) {
            Button("Sign \(bundleID)") { trace("sign_confirmed"); sign() }
            Button("Cancel", role: .cancel) { trace("sign_cancelled") }
        } message: {
            Text(sharedProfileExperiment
                ? "Experimental signing: the app's bundle identifier may differ from the profile's application identifier. iOS may reject it. Only sign code you own or trust. The original IPA and profile will be preserved."
                : "Only sign code you own or trust. The original unsigned IPA will be preserved.")
        }
        .confirmationDialog("Install this signed app?", isPresented: $showInstallConfirm, titleVisibility: .visible) {
            Button("Install") { installPaired() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The paired installer refuses to replace an existing app unless its identifier was previously installed by this signing workspace. Updates still require your confirmation.")
        }
        .task {
            trace("workspace_open build=\(Bundle.main.object(forInfoDictionaryKey: "HengeBuildCommit") as? String ?? "unknown") ios=\(ProcessInfo.processInfo.operatingSystemVersionString)")
            if p12 == nil {
                do {
                    if let stored = try SigningVault.load() {
                        p12 = stored.p12; profile = stored.profile; password = stored.password; saveIdentity = true
                        profileSummary = try FoundrySigner.profileSummary(stored.profile)
                        let parsed = try RorkSigner.decodeProvisioningProfile(stored.profile)
                        notice = "Profile loaded: \(parsed.authorizedBundleIdentifier ?? "unknown identifier"). Application identifier unchanged."
                    }
                } catch { notice = "Unable to load saved identity. Import it again." }
            }
        }
    }
    private func installPaired() {
        guard let output, !installingPaired, !busy else { return }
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

    private func requestSigning() {
        trace("sign_requested ipa=\(ipa != nil) p12=\(p12 != nil) profile=\(profile != nil) bundle_id_present=\(!bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) title_present=\(!title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) experiment=\(sharedProfileExperiment)")
        let missing = [
            ipa == nil ? "IPA" : nil,
            p12 == nil ? "P12 certificate" : nil,
            profile == nil ? "provisioning profile" : nil,
            bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "application bundle identifier" : nil,
            title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "display name" : nil
        ].compactMap { $0 }
        guard missing.isEmpty else {
            notice = "Required: " + missing.joined(separator: ", ")
            trace("sign_readiness_failed missing_count=\(missing.count)")
            return
        }
        do {
            guard let profile else { return }
            let parsed = try RorkSigner.decodeProvisioningProfile(profile)
            let debug = try FoundrySigner.profileAllowsDebug(parsed)
            let matches = parsed.supportsBundleIdentifier(bundleID.trimmingCharacters(in: .whitespacesAndNewlines))
            trace("sign_profile_check matches=\(matches) debug_allowed=\(debug)")
            if !matches && !sharedProfileExperiment {
                notice = "The selected profile does not authorize this bundle identifier. Use a profile that authorizes this app."
                return
            }
            if !matches && sharedProfileExperiment && !debug {
                notice = "Selected profile does not allow debugging. Import your matching development P12 and development mobileprovision."
                return
            }
            trace("sign_confirmation_presented")
            showConfirm = true
        } catch {
            notice = "Cannot validate the selected profile: " + error.localizedDescription
            trace("sign_profile_check_failed error=\(FoundryPickerTrace.errorCode(error))")
        }
    }

    private func sign() {
        guard let ipa, let p12, let profile, !busy else { trace("sign_guard_rejected"); return }
        let credentials = SigningCredentials(p12: p12, profile: profile, password: password)
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let ver = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let remember = saveIdentity
        let experiment = sharedProfileExperiment
        busy = true; output = nil; notice = "Signing locally…"
        trace("sign_started experiment=\(experiment)")
        Task {
            defer { busy = false }
            do {
                let signed = try await Task.detached(priority: .userInitiated) {
                    try FoundrySigner.sign(input: ipa, credentials: credentials, bundleID: id, title: name, version: ver, sharedProfileExperiment: experiment)
                }.value
                output = signed
                notice = "Signing completed. iOS installation has not been verified."
                trace("sign_success")
                do {
                    if remember { try SigningVault.save(credentials) }
                    else { try SigningVault.clear() }
                } catch {
                    notice = "IPA signed, but updating the saved identity failed."
                    trace("sign_vault_failed error=\(FoundryPickerTrace.errorCode(error))")
                }
            } catch {
                if let failure = error as? FoundrySigningStageError {
                    trace("sign_failed stage=\(failure.stage) error=\(FoundryPickerTrace.errorCode(failure.underlying))")
                } else {
                    trace("sign_failed error=\(FoundryPickerTrace.errorCode(error))")
                }
                let message = error.localizedDescription
                notice = credentials.password.isEmpty ? message : message.replacingOccurrences(of: credentials.password, with: "[redacted]")
            }
        }
    }
}
