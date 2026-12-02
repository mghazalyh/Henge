import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum GoAPI {
    static let endpoint = URL(string: "https://opencode.ai/inference/go/openai/v1/chat/completions")!
    static let model = "deepseek-v4.1-flash"
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    // Also inspect JSON-encoded tool arguments, which can contain escaped strings.
    static func containsCredential(_ value: Any, key: String) -> Bool {
        guard !key.isEmpty else { return false }
        if let string = value as? String {
            if string.contains(key) { return true }
            if let data = string.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data),
               !(nested is String) {
                return containsCredential(nested, key: key)
            }
            return false
        }
        if let array = value as? [Any] { return array.contains { containsCredential($0, key: key) } }
        if let dictionary = value as? [String: Any] {
            return dictionary.contains { $0.key.contains(key) || containsCredential($0.value, key: key) }
        }
        return false
    }
    static func request(key: String, session: String, messages: [[String: Any]], tools: [[String: Any]]) throws -> URLRequest {
        guard !containsCredential(messages, key: key) else { throw Failure(message: "Credential detected in conversation; request stopped.") }
        var request = URLRequest(url: endpoint, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("FoundryGo/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(session, forHTTPHeaderField: "x-opencode-session")
        var body: [String: Any] = ["model": model, "messages": messages, "stream": false, "max_tokens": 8192]
        if !tools.isEmpty { body["tools"] = tools }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
    static func decode(_ data: Data, status: Int) throws -> [String: Any] {
        guard status == 200 else { throw Failure(message: "OpenCode Go HTTP \(status)") }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = payload["usage"] as? [String: Any],
              let billing = usage["opencode"] as? [String: Any],
              billing["billing_source"] as? String == "go",
              let cost = usage["cost"] as? NSNumber, cost.doubleValue == 0 else {
            throw Failure(message: "Stopped: server did not confirm Go billing at zero additional cost. Check your Console usage settings.")
        }
        guard payload["model"] as? String == model,
              let choices = payload["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw Failure(message: "Unexpected model or missing response message")
        }
        var result: [String: Any] = ["role": "assistant", "content": message["content"] ?? NSNull()]
        for name in ["tool_calls", "reasoning_content"] {
            if let value = message[name] { result[name] = value }
        }
        return result
    }
    static func schema(name: String, description: String, inputs: [(String, String, String)], required: [String] = []) -> [String: Any] {
        var properties: [String: Any] = [:]
        for (key, type, detail) in inputs {
            properties[key] = ["type": type, "description": detail]
        }
        return ["type": "function", "function": ["name": name, "description": description, "parameters": [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ]]]
    }
}

extension GoAPI {
    // A live two-round exchange using a real, locally generated challenge result.
    // Same request builder, billing validation and message format as the coding agent.
    @MainActor static func liveProbe(key: String, execute: @MainActor (String) async throws -> String) async throws -> String {
        let session = UUID().uuidString
        let challenge = UUID().uuidString
        let schema = schema(name: "verify_local", description: "Run the local verification and return its result.", inputs: [("challenge", "string", "Exact challenge from the user")], required: ["challenge"])
        var history: [[String: Any]] = [
            ["role":"system","content":"Call verify_local exactly once with the given challenge. After the tool returns, output its exact result alone, without formatting or additional tool calls."],
            ["role":"user","content":"Call verify_local with challenge " + challenge]
        ]
        func send(_ messages: [[String: Any]]) async throws -> [String: Any] {
            let req = try request(key: key, session: session, messages: messages, tools: [schema])
            let (data, response) = try await URLSession.shared.data(for: req)
            let message = try decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
            guard !containsCredential(message, key: key) else { throw Failure(message: "Credential in probe response") }
            return message
        }
        let first = try await send(history)
        guard let calls = first["tool_calls"] as? [[String: Any]], calls.count == 1,
              let call = calls.first, let id = call["id"] as? String, !id.isEmpty,
              let fn = call["function"] as? [String: Any], fn["name"] as? String == "verify_local",
              let raw = fn["arguments"] as? String,
              let args = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              args["challenge"] as? String == challenge else {
            throw Failure(message: "Live probe did not return the expected function call")
        }
        let result = try await execute(challenge)
        guard !result.isEmpty, !containsCredential(result, key: key) else { throw Failure(message: "Unsafe or empty probe result") }
        history.append(first)
        history.append(["role":"tool","tool_call_id":id,"content":result])
        let second = try await send(history)
        guard (second["tool_calls"] as? [[String: Any]] ?? []).isEmpty,
              let text = second["content"] as? String,
              text.trimmingCharacters(in: .whitespacesAndNewlines) == result else {
            throw Failure(message: "Live probe did not return the exact local tool result")
        }
        return "PASS: two live requests, matching model, Go billing, zero cost, function arguments and tool-result continuation"
    }
}
