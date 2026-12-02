import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@main
struct GoAPITest {
    static func main() throws {
        let req = try GoAPI.request(key: "dummy", session: "test", messages: [["role":"user","content":"hello"]], tools: [GoAPI.schema(name:"build", description:"build", inputs:[])])
        precondition(req.url == GoAPI.endpoint && req.value(forHTTPHeaderField:"Authorization") == "Bearer dummy")
        let body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        precondition(body["model"] as? String == "deepseek-v4.1-flash")
        let success = Data(#"{"model":"deepseek-v4.1-flash","usage":{"cost":0,"opencode":{"billing_source":"go"}},"choices":[{"message":{"content":null,"reasoning_content":"thinking","tool_calls":[{"id":"1","function":{"name":"build","arguments":"{}"},"type":"function"}]}}]}"#.utf8)
        let message = try GoAPI.decode(success, status: 200)
        precondition(message["tool_calls"] != nil && message["reasoning_content"] != nil)
        let raw = String(decoding: success, as: UTF8.self)
        for bad in [raw.replacingOccurrences(of: #""go""#, with: #""balance""#),raw.replacingOccurrences(of: #""cost":0"#, with: #""cost":1"#),raw.replacingOccurrences(of: "deepseek-v4.1-flash", with:"another-model")] {
            do { _ = try GoAPI.decode(Data(bad.utf8), status: 200); fatalError("Unexpected billing/model accepted") }
            catch { }
        }
        precondition(GoAPI.containsCredential(["reasoning_content":"secret-token"], key: "secret-token"))
        precondition(GoAPI.containsCredential(["arguments": #"{"content":"secret\u002dtoken"}"#], key: "secret-token"))
        precondition(!GoAPI.containsCredential(["content":"normal project data"], key: "secret-token"))
        do {
            _ = try GoAPI.request(key: "secret-token", session: "test", messages: [["role":"user","content":"secret-token"]], tools: [])
            fatalError("Credential leaked into request body")
        } catch { }
        print("PASS Go endpoint, model, tool calls, reasoning, credential and billing safeguards")
    }
}
