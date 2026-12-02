import Foundation
@main
struct GoLiveTest {
    static func main() async throws {
        guard let key = ProcessInfo.processInfo.environment["OPENCODE_GO_API_KEY"], !key.isEmpty else {
            throw GoAPI.Failure(message: "OPENCODE_GO_API_KEY repository Actions secret is required")
        }
        let result = try await GoAPI.liveProbe(key: key) { challenge in
            // A real local operation with a result the server cannot predict.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let proof = challenge + "-" + UUID().uuidString
            try Data(proof.utf8).write(to: url, options: .atomic)
            return try String(contentsOf: url, encoding: .utf8)
        }
        print(result)
    }
}
