import Foundation
import Network
import Security
import SwiftUI
import UIKit

// Standard OTA installation over an explicitly trusted, loopback-only TLS endpoint.
// The OS remains responsible for validating the signed app and its provisioning.
@MainActor final class FoundryLocalInstaller: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = ""
    private var server: FoundryOTAServer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func start(artifact: FoundrySignedArtifact, tlsData: Data, password: String) {
        guard !running else { return }
        do {
            let newServer = try FoundryOTAServer(artifact: artifact, tlsData: tlsData, password: password)
            server = newServer
            running = true; status = "Starting local HTTPS server…"
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Foundry OTA") { [weak self] in
                Task { @MainActor in self?.stop(message: "iOS ended the background installation window.") }
            }
            newServer.start { [weak self, weak newServer] result in
                Task { @MainActor in
                    guard let self, let newServer, self.server === newServer else { return }
                    switch result {
                    case .success(let manifest):
                        var components = URLComponents()
                        components.scheme = "itms-services"
                        components.queryItems = [URLQueryItem(name: "action", value: "download-manifest"),
                                                 URLQueryItem(name: "url", value: manifest.absoluteString)]
                        // itms-services uses an empty authority: itms-services://?...
                        guard let query = components.percentEncodedQuery,
                              let url = URL(string: "itms-services://?" + query) else {
                            self.stop(message: "Invalid installation URL."); return
                        }
                        self.status = "Waiting for iOS installation confirmation. Keep Foundry available."
                        UIApplication.shared.open(url, options: [:]) { [weak self] accepted in
                            Task { @MainActor in
                                if !accepted { self?.stop(message: "iOS rejected the installation handoff.") }
                            }
                        }
                    case .failure(let error):
                        self.stop(message: "Local HTTPS server failed: \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            status = "Unable to start local HTTPS installer. Check the server identity and password."
        }
    }

    func stop(message: String = "Local installer stopped. Check the Home Screen for installation status.") {
        server?.stop(); server = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid
        }
        if running { status = message }
        running = false
    }
}

private final class FoundryOTAServer {
    private let queue = DispatchQueue(label: "com.henge.foundry.ota")
    private let listener: NWListener
    private let artifact: FoundrySignedArtifact
    private let token = UUID().uuidString
    private let fileSize: UInt64
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var manifest = Data()

    init(artifact: FoundrySignedArtifact, tlsData: Data, password: String) throws {
        self.artifact = artifact
        guard let size = try artifact.url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw SigningFailure("Signed IPA is missing.")
        }
        fileSize = UInt64(size)
        var imported: CFArray?
        let options = [kSecImportExportPassphrase as String: password]
        let result = SecPKCS12Import(tlsData as CFData, options as CFDictionary, &imported)
        guard result == errSecSuccess, let items = imported as? [[String: Any]],
              let item = items.first, let identityValue = item[kSecImportItemIdentity as String],
              CFGetTypeID(identityValue as CFTypeRef) == SecIdentityGetTypeID() else {
            throw SigningFailure("Cannot import HTTPS server identity.")
        }
        let identity = identityValue as! SecIdentity
        guard let localIdentity = sec_identity_create(identity) else {
            throw SigningFailure("Cannot create TLS identity.")
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(completion: @escaping (Result<URL, Error>) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let port = self.listener.port else { completion(.failure(SigningFailure("No HTTPS port."))); return }
                let base = "https://127.0.0.1:\(port.rawValue)/\(self.token)"
                let info: [String: Any] = ["items": [[
                    "assets": [["kind": "software-package", "url": base + "/application.ipa"]],
                    "metadata": ["bundle-identifier": self.artifact.bundleID,
                                 "bundle-version": self.artifact.version, "kind": "software",
                                 "title": self.artifact.title]
                ]]]
                do {
                    self.manifest = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    guard let url = URL(string: base + "/manifest.plist") else { throw SigningFailure("Invalid manifest URL.") }
                    completion(.success(url))
                } catch { completion(.failure(error)) }
            case .failed(let error): completion(.failure(error))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            guard self.connections.count < 8 else { connection.cancel(); return }
            let id = ObjectIdentifier(connection)
            self.connections[id] = connection
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.connections.removeValue(forKey: id)
                default: break
                }
            }
            connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 120) { [weak connection] in connection?.cancel() }
            self.receive(connection, data: Data())
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        queue.async { [self] in
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = data
            if let bytes { buffer.append(bytes) }
            guard buffer.count <= 16384 else { self.reply(connection, status: "431 Request Header Fields Too Large"); return }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)),
               let text = String(data: buffer[..<end.lowerBound], encoding: .utf8) {
                self.handle(connection, text: text)
            } else if complete { connection.cancel() }
            else { self.receive(connection, data: buffer) }
        }
    }

    private func handle(_ connection: NWConnection, text: String) {
        let lines = text.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ")
        guard request.count == 3, request[0] == "GET" || request[0] == "HEAD" else {
            reply(connection, status: "405 Method Not Allowed"); return
        }
        let head = request[0] == "HEAD"
        let path = String(request[1])
        if path == "/\(token)/manifest.plist" {
            reply(connection, status: "200 OK", type: "application/xml", body: manifest, head: head)
            return
        }
        guard path == "/\(token)/application.ipa" else {
            reply(connection, status: "404 Not Found"); return
        }
        var start: UInt64 = 0, end = fileSize - 1
        var partial = false
        if let line = lines.dropFirst().first(where: { $0.lowercased().hasPrefix("range:") }) {
            let value = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("bytes=") else { invalidRange(connection); return }
            let fields = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard fields.count == 2 else { invalidRange(connection); return }
            if fields[0].isEmpty {
                guard let suffix = UInt64(fields[1]), suffix > 0 else { invalidRange(connection); return }
                start = fileSize - min(suffix, fileSize)
            } else {
                guard let offset = UInt64(fields[0]), offset < fileSize else { invalidRange(connection); return }
                start = offset
                if !fields[1].isEmpty {
                    guard let last = UInt64(fields[1]), last >= start else { invalidRange(connection); return }
                    end = min(last, end)
                }
            }
            partial = true
        }
        let length = end - start + 1
        var headers = "Accept-Ranges: bytes\r\n"
        if partial { headers += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n" }
        let response = header(status: partial ? "206 Partial Content" : "200 OK",
                              type: "application/octet-stream", length: length, extra: headers)
        if head { sendAndClose(connection, response); return }
        do {
            let file = try FileHandle(forReadingFrom: artifact.url)
            try file.seek(toOffset: start)
            connection.send(content: response, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { try? file.close(); connection.cancel(); return }
                self.stream(connection, file: file, remaining: length)
            })
        } catch { reply(connection, status: "500 Internal Server Error") }
    }
    private func invalidRange(_ connection: NWConnection) {
        sendAndClose(connection, header(status: "416 Range Not Satisfiable", type: "text/plain",
                                       length: 0, extra: "Content-Range: bytes */\(fileSize)\r\n"))
    }
    private func stream(_ connection: NWConnection, file: FileHandle, remaining: UInt64) {
        guard remaining > 0 else { try? file.close(); connection.cancel(); return }
        do {
            guard let chunk = try file.read(upToCount: Int(min(remaining, 262144))), !chunk.isEmpty else {
                try? file.close(); connection.cancel(); return
            }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { try? file.close(); connection.cancel(); return }
                self.stream(connection, file: file, remaining: remaining - UInt64(chunk.count))
            })
        } catch { try? file.close(); connection.cancel() }
    }
    private func header(status: String, type: String, length: UInt64, extra: String = "") -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nConnection: close\r\nCache-Control: no-store\r\n\(extra)\r\n".utf8)
    }
    private func reply(_ connection: NWConnection, status: String, type: String = "text/plain", body: Data = Data(), head: Bool = false) {
        var response = header(status: status, type: type, length: UInt64(body.count))
        if !head { response.append(body) }
        sendAndClose(connection, response)
    }
    private func sendAndClose(_ connection: NWConnection, _ response: Data) {
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}
