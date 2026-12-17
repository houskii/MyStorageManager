import Foundation
@testable import MSMCore
import Testing

struct AgentHTTPTests {
    private func config(_ api: AgentAPI) -> AIConfig {
        AIConfig(backend: .openAI, baseURL: api.defaultBaseURL + "//", model: "test-model",
                 apiKey: "fixture-key", apiKeyEnv: "MSM_TEST_DUMMY", timeoutSeconds: 37)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test(arguments: AgentAPI.allCases)
    func protocolRequest(_ api: AgentAPI) throws {
        var settings = config(api)
        settings.effort = "high"
        let prompt = "摘要\n\"A\""
        let request = try AgentHTTP.makeRequest(prompt, config: settings, api: api,
                                                environment: ["MSM_TEST_DUMMY": "ignored"])
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 37)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let expectedURL: String
        let auth: (String, String)
        let messages = [["role": "user", "content": prompt]]
        let expected: [String: Any]
        switch api {
        case .chatCompletions:
            expectedURL = "https://api.openai.com/v1/chat/completions"
            auth = ("Authorization", "Bearer fixture-key")
            expected = ["model": "test-model", "messages": messages, "reasoning_effort": "high"]
        case .responses:
            expectedURL = "https://api.openai.com/v1/responses"
            auth = ("Authorization", "Bearer fixture-key")
            expected = ["model": "test-model", "input": prompt, "store": false, "reasoning": ["effort": "high"]]
        case .anthropic:
            expectedURL = "https://api.anthropic.com/v1/messages"
            auth = ("x-api-key", "fixture-key")
            #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            expected = ["model": "test-model", "messages": messages, "max_tokens": 8192,
                        "output_config": ["effort": "high"]]
        case .gemini:
            expectedURL = "https://generativelanguage.googleapis.com/v1beta/models/test-model:generateContent"
            auth = ("x-goog-api-key", "fixture-key")
            expected = ["contents": [["role": "user", "parts": [["text": prompt]]]],
                        "generationConfig": ["thinkingConfig": ["thinkingLevel": "HIGH"]]]
        }
        #expect(request.url?.absoluteString == expectedURL)
        #expect(request.value(forHTTPHeaderField: auth.0) == auth.1)
        for field in ["Authorization", "x-api-key", "x-goog-api-key"] where field != auth.0 {
            #expect(request.value(forHTTPHeaderField: field) == nil)
        }
        let actual = try body(request)
        #expect(NSDictionary(dictionary: actual).isEqual(to: expected))
    }

    @Test(arguments: AgentAPI.allCases)
    func defaultEffortAndEnvironment(_ api: AgentAPI) throws {
        var settings = config(api)
        settings.apiKey = " "
        settings.apiKeyEnv = api.defaultKeyEnv
        settings.model = try #require(api.models.first)
        let request = try AgentHTTP.makeRequest("test", config: settings, api: api,
                                                environment: [api.defaultKeyEnv: "env-key\n"])
        let headers = try #require(request.allHTTPHeaderFields)
        #expect(headers.values.contains { $0 == "env-key" || $0 == "Bearer env-key" })
        let actual = try body(request)
        for field in ["reasoning_effort", "reasoning", "thinking", "output_config", "generationConfig"] {
            #expect(actual[field] == nil)
        }
        #expect(throws: MSMError.self) {
            try AgentHTTP.makeRequest("test", config: settings, api: api, environment: [:])
        }
    }

    @Test func localGatewayAndModelPaths() throws {
        var settings = config(.chatCompletions)
        settings.baseURL = "http://127.0.0.1:3425/custom/v1/"
        settings.apiKey = ""
        settings.model = "vendor/test-model"
        let request = try AgentHTTP.makeRequest("test", config: settings, api: .chatCompletions, environment: [:])
        #expect(request.url?.absoluteString == "http://127.0.0.1:3425/custom/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let actual = try body(request)
        #expect(actual["model"] as? String == "vendor/test-model")

        settings.model = "models/gemini-3.1-flash-lite"
        let gemini = try AgentHTTP.makeRequest("test", config: settings, api: .gemini, environment: [:])
        #expect(gemini.url?.path == "/custom/v1/models/gemini-3.1-flash-lite:generateContent")
    }

    @Test(arguments: [AgentAPI.chatCompletions, .responses, .anthropic])
    func deepSeekEfforts(_ api: AgentAPI) throws {
        var settings = config(api)
        settings.baseURL = api == .anthropic ? "https://api.deepseek.com/anthropic" : "https://api.deepseek.com"
        settings.model = "deepseek-v4-flash"
        let choices = api.efforts(baseURL: settings.baseURL)
        #expect(choices == ["low", "high", "max", "none"])
        #expect(api.efforts(baseURL: " https://API.DEEPSEEK.COM/v1/ ") == choices)
        #expect(api.efforts(baseURL: "https://api.deepseek.com.example.org") == api.efforts)
        #expect(api.efforts(baseURL: "https://gateway.example.org/api.deepseek.com") == api.efforts)
        settings.effort = "medium"
        #expect(throws: MSMError.self) {
            try AgentHTTP.makeRequest("test", config: settings, api: api, environment: [:])
        }
        for effort in choices + [""] {
            settings.effort = effort
            let request = try AgentHTTP.makeRequest("test", config: settings, api: api, environment: [:])
            let actual = try body(request)
            let thinking = actual["thinking"] as? [String: String]
            #expect(actual["model"] as? String == "deepseek-v4-flash")
            if api == .responses {
                #expect(thinking == nil)
                #expect(actual["store"] == nil)
                let reasoning = actual["reasoning"] as? [String: String]
                #expect(reasoning?["effort"] == (effort.isEmpty ? nil : effort))
            } else {
                let toggle = effort == "none" ? "disabled" : "enabled"
                #expect(thinking?["type"] == (effort.isEmpty ? nil : toggle))
                let level = effort.isEmpty || effort == "none" ? nil : effort
                if api == .anthropic {
                    #expect(request.url?.path == "/anthropic/v1/messages")
                    let output = actual["output_config"] as? [String: String]
                    #expect(output?["effort"] == level)
                } else {
                    #expect(actual["reasoning_effort"] as? String == level)
                }
            }
        }
    }

    @Test func invalidSettingsFailBeforeSending() throws {
        let base = config(.gemini)
        func rejects(_ modify: (inout AIConfig) -> Void) {
            var settings = base
            modify(&settings)
            do {
                _ = try AgentHTTP.makeRequest("test", config: settings, api: .gemini, environment: [:])
                Issue.record("Invalid settings were accepted")
            } catch {
                #expect(error is MSMError)
                #expect(!error.localizedDescription.contains("fixture-key"))
            }
        }
        for value in ["", "file:///tmp", "http://localhost.example.org", "https://fixture-key@example.org",
                      "https://example.org?key=fixture-key", "https://example.org#fixture-key", "https://a:70000"] {
            rejects { $0.baseURL = value }
        }
        for value in ["  ", "../fixture-key", "models/x/y", "x%2Fy", "x?key=fixture-key", "x:other"] {
            rejects { $0.model = value }
        }
        rejects { $0.apiKey = "fixture-key\r\nAnother: header" }
        rejects { $0.timeoutSeconds = 0 }
        rejects { $0.effort = "fixture-key" }
        rejects { $0.model = "gemini-2.5-flash"; $0.effort = "high" }
        rejects { $0.model = "gemini-3.1-pro-preview"; $0.effort = "minimal" }
    }

    private func reply(_ api: AgentAPI, _ json: String, status: Int = 200) async throws -> String {
        let request = try AgentHTTP.makeRequest("test", config: config(api), api: api, environment: [:])
        return try await AgentHTTP.execute(request, api: api) { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }
    }

    @Test func onlyFinalAnswerTextIsReturned() async throws {
        let chat = try await reply(.chatCompletions, """
        {"choices":[{"message":{"reasoning_content":"hidden","content":"ok"}},{"message":{"content":"other"}}]}
        """)
        let responses = try await reply(.responses, """
        {"status":"completed","error":null,"output":[
          {"type":"reasoning","content":[{"type":"output_text","text":"hidden"}]},
          {"type":"message","content":[{"type":"output_text","text":"o"},{"type":"refusal","text":"hidden"}]},
          {"type":"message","content":[{"type":"output_text","text":"k"}]}]}
        """)
        let claude = try await reply(.anthropic, """
        {"content":[{"type":"thinking","text":"hidden"},{"type":"text","text":"o"},{"type":"text","text":"k"}]}
        """)
        let gemini = try await reply(.gemini, """
        {"candidates":[{"content":{"parts":[{"thought":true,"text":"hidden"},{"text":"o"},{"text":"k"}]}},
                       {"content":{"parts":[{"text":"other"}]}}]}
        """)
        #expect([chat, responses, claude, gemini] == ["ok", "ok", "ok", "ok"])
    }

    @Test func rejectsMissingAnswersAndRedactsErrors() async throws {
        let fixtures: [(AgentAPI, String, Int)] = [
            (.chatCompletions, #"{"choices":[{"message":{"content":" "}}]}"#, 200),
            (.chatCompletions, #"{"choices":[{"finish_reason":"length","message":{"content":"cut"}}]}"#, 200),
            (.anthropic, #"{"stop_reason":"max_tokens","content":[{"type":"text","text":"cut"}]}"#, 200),
            (.gemini, #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"cut"}]}}]}"#, 200),
            (.responses, #"{"status":"incomplete","output_text":"fixture-key"}"#, 200),
            (.anthropic, #"{"content":[{"type":"thinking","text":"fixture-key"}]}"#, 200),
            (.gemini, #"{"candidates":[{"content":{"parts":[{"thought":true,"text":"fixture-key"}]}}]}"#, 200),
            (.responses, #"{"error":{"message":"fixture-key"},"output_text":"ignored"}"#, 200),
            (.chatCompletions, "invalid json fixture-key", 200),
            (.gemini, "fixture-key", 401),
            (.anthropic, "fixture-key", 307)
        ]
        for (api, json, status) in fixtures {
            do {
                _ = try await reply(api, json, status: status)
                Issue.record("Unexpected successful reply for \(api)")
            } catch let error as MSMError {
                #expect(!error.message.contains("fixture-key"))
                if status != 200 { #expect(error.message.contains(String(status))) }
            }
        }
    }

    @Test func networkErrorsDoNotExposeTransportDetails() async throws {
        let request = try AgentHTTP.makeRequest("test", config: config(.responses), api: .responses, environment: [:])
        do {
            _ = try await AgentHTTP.execute(request, api: .responses) { _ in
                throw URLError(.cannotConnectToHost, userInfo: [NSLocalizedDescriptionKey: "fixture-key"])
            }
            Issue.record("Unexpected success")
        } catch let error as MSMError {
            #expect(!error.message.contains("fixture-key"))
        }
        await #expect(throws: CancellationError.self) {
            try await AgentHTTP.execute(request, api: .responses) { _ in throw URLError(.cancelled) }
        }
    }
}
