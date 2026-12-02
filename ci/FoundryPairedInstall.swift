// MPL-2.0: extension built into the existing StikJIT framework by Foundry CI.
import Foundation
import Darwin
@_implementationOnly import idevice

extension StikJIT {
    /// Uses the authenticated connection to the user's own device, not a signing
    /// or installation service on another host. All calls are synchronous.
    public static func installFoundryIPA(at ipa: URL, pairingFile: URL,
        configuration: Configuration = .default, bundleID: String, version: String,
        allowUpdate: Bool) throws -> String {
        guard configuration.deviceAddress == "10.7.0.1",
              bundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              bundleID != "com.henge.app", !bundleID.hasPrefix("com.henge.app.") else {
            throw installError("Invalid destination or bundle identifier.")
        }
        guard let size = try ipa.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw installError("Signed IPA is empty.")
        }
        if let reason = EndpointProbe.failureReason(address: configuration.deviceAddress,
            port: configuration.rsdPort, timeout: configuration.connectionTimeout) {
            throw installError(reason)
        }

        var pairing: OpaquePointer?
        try IdeviceFFI.check("Cannot read the existing pairing file") {
            pairingFile.path.withCString { rp_pairing_file_read($0, &pairing) }
        }
        guard let pairing else { throw installError("No pairing handle.") }
        defer { rp_pairing_file_free(pairing) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = configuration.rsdPort.bigEndian
        guard configuration.deviceAddress.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            throw installError("Invalid paired device address.")
        }
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        defer {
            if let handshake { rsd_handshake_free(handshake) }
            if let adapter { adapter_free(adapter) }
        }
        try IdeviceFFI.check("Cannot create authenticated installation tunnel") {
            "StikJIT".withCString { hostname in
                withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        tunnel_create_rppairing(sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                            hostname, pairing, nil, nil, &adapter, &handshake)
                    }
                }
            }
        }
        guard let adapter, let handshake else { throw installError("Installation tunnel unavailable.") }

        func appVersion() throws -> String? {
            var client: OpaquePointer?
            try IdeviceFFI.check("Cannot connect to InstallationProxy") {
                installation_proxy_connect_rsd(adapter, handshake, &client)
            }
            guard let client else { throw installError("No InstallationProxy client.") }
            defer { installation_proxy_client_free(client) }
            var raw: UnsafeMutableRawPointer?
            var count = 0
            try IdeviceFFI.check("Cannot query installed app") {
                bundleID.withCString { id in
                    var filter: UnsafePointer<CChar>? = id
                    return installation_proxy_get_apps(client, nil, &filter, 1, &raw, &count)
                }
            }
            guard let raw else {
                if count == 0 { return nil }
                throw installError("Invalid installed-app reply.")
            }
            let apps = raw.assumingMemoryBound(to: plist_t?.self)
            defer { idevice_plist_array_free(apps, UInt(count)) }
            for i in 0..<count {
                guard let item = apps[i],
                      let idNode = plist_dict_get_item(item, "CFBundleIdentifier"),
                      let idValue = plist_get_string_ptr(idNode, nil) else {
                    throw installError("Unable to validate installed application identity.")
                }
                if String(cString: idValue) == bundleID {
                    guard let versionNode = plist_dict_get_item(item, "CFBundleVersion"),
                          let versionValue = plist_get_string_ptr(versionNode, nil) else {
                        throw installError("Installed application has no verifiable version.")
                    }
                    return String(cString: versionValue)
                }
            }
            return nil
        }

        let installed = try appVersion()
        guard installed == nil || allowUpdate else {
            throw installError("An app already uses this identifier. Foundry will not replace an app it did not previously install.")
        }
        guard installed != version else {
            throw installError("Choose a new build version for an update so installation can be independently verified.")
        }

        var afc: OpaquePointer?
        try IdeviceFFI.check("Cannot open paired file transfer service") {
            afc_client_connect_rsd(adapter, handshake, &afc)
        }
        guard let afc else { throw installError("No AFC client.") }
        defer { afc_client_free(afc) }
        let path = "/PublicStaging/Foundry-" + UUID().uuidString + ".ipa"
        var staged = false
        defer {
            if staged, let error = path.withCString({ afc_remove_path(afc, $0) }) {
                // InstallationProxy may already have removed the staging file.
                let failure = IdeviceFFI.consume(error, fallback: "Staging cleanup")
                NSLog("[FoundryInstall] Staging cleanup response: %@", failure.localizedDescription)
            }
        }
        var remote: OpaquePointer?
        try IdeviceFFI.check("Cannot open unique IPA staging file") {
            path.withCString { afc_file_open(afc, $0, AfcWrOnly, &remote) }
        }
        guard let remote else { throw installError("No AFC file handle.") }
        staged = true
        var remoteOpen = true
        defer {
            if remoteOpen, let error = afc_file_close(remote) {
                idevice_error_free(error)
            }
        }
        let input = try FileHandle(forReadingFrom: ipa)
        defer { try? input.close() }
        var sent = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try chunk.withUnsafeBytes { bytes in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else {
                    throw installError("Invalid IPA buffer.")
                }
                try IdeviceFFI.check("Paired IPA transfer failed") {
                    afc_file_write(remote, base, bytes.count)
                }
            }
            sent += chunk.count
        }
        guard sent == size else { throw installError("Transferred bytes do not match signed IPA.") }
        // The C close function consumes its handle even on error.
        remoteOpen = false
        try IdeviceFFI.check("Cannot finalize staged IPA") { afc_file_close(remote) }

        var proxy: OpaquePointer?
        try IdeviceFFI.check("Cannot connect for app installation") {
            installation_proxy_connect_rsd(adapter, handshake, &proxy)
        }
        guard let proxy else { throw installError("No installation client.") }
        defer { installation_proxy_client_free(proxy) }
        try IdeviceFFI.check("iOS rejected the signed IPA") {
            path.withCString { path in
                if installed != nil { return installation_proxy_upgrade(proxy, path, nil) }
                return installation_proxy_install(proxy, path, nil)
            }
        }
        guard let actual = try appVersion(), actual == version else {
            throw installError("Installation returned, but the expected app version was not observed.")
        }
        return "Installation verified by iOS: \(bundleID), build \(actual). Launch it from the Home Screen."
    }

    private static func installError(_ message: String) -> NSError {
        NSError(domain: "FoundryInstall", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
