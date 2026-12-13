import Foundation
import Testing
import AISDKProvider
import AISDKProviderUtils
@testable import SwiftAISDK

@Suite("Raw tool input propagation")
struct RawToolInputPropagationTests {
    private let schema = FlexibleSchema(jsonSchema(.object(["type": .string("object")])))
    private let samples = [
        "{\"n\":9007199254740991}", "{\"n\":9007199254740992}",
        "{\"n\":9007199254740993}", "{\"n\":9223372036854775807}",
        "{\"n\":-9223372036854775808}", "{\"n\":1.0}", "{\"n\":1e0}",
        "{\"a\":[{\"n\":9007199254740993},1.0,1e0],\"s\":\"123\"}"
    ]

    private actor Recorder {
        var values: [ToolCallRawInput?] = []
        func append(_ value: ToolCallRawInput?) { values.append(value) }
    }

    private actor ValidationGate {
        var armed = false
        var held: CheckedContinuation<Void, Never>?
        var observer: CheckedContinuation<Void, Never>?
        func arm() { armed = true }
        func holdIfArmed() async {
            guard armed else { return }
            await withCheckedContinuation { held = $0; observer?.resume(); observer = nil }
        }
        func waitUntilHeld() async {
            if held != nil { return }
            await withCheckedContinuation { observer = $0 }
        }
        func release() { armed = false; held?.resume(); held = nil }
    }

    private func tools(_ recorder: Recorder, dynamic: Bool = false, approval: Bool = false) -> ToolSet {
        ["echo": Tool(
            inputSchema: schema,
            needsApproval: approval ? .always : nil,
            execute: { _, options in
                await recorder.append(options.rawInput)
                return .value(.string("ok"))
            },
            type: dynamic ? .dynamic : .function
        )]
    }

    private func parse(_ json: String, tools: ToolSet, id: String = "c1", repair: ToolCallRepairFunction? = nil) async throws -> TypedToolCall {
        try await parseToolCall(
            toolCall: LanguageModelV4ToolCall(toolCallId: id, toolName: "echo", input: json),
            tools: tools, repairToolCall: repair, instructions: nil, messages: []
        )
    }

    private func execute(_ call: TypedToolCall, tools: ToolSet, abort: (@Sendable () -> Bool)? = nil) async throws -> ExecutedToolOutput? {
        try await executeToolCall(toolCall: call, tools: tools, toolsContext: [:], callId: "test",
                                  messages: [], abortSignal: abort, timeout: nil,
                                  telemetry: TelemetryDispatcher(telemetry: nil),
                                  onToolExecutionStart: nil, onToolExecutionEnd: nil)
    }

    private func approvalMessages(_ call: TypedToolCall, approved: Bool = true) async throws -> [ModelMessage] {
        let content: [ContentPart] = [
            .toolCall(call, providerMetadata: nil),
            .toolApprovalRequest(ToolApprovalRequestOutput(approvalId: "a1", toolCall: call))
        ]
        var messages = try await toResponseMessages(content: content, tools: nil).map { $0.modelMessage }
        messages.append(.tool(ToolModelMessage(content: [
            .toolApprovalResponse(ToolApprovalResponse(approvalId: "a1", approved: approved))
        ])))
        return try JSONDecoder().decode([ModelMessage].self, from: JSONEncoder().encode(messages))
    }

    private func finishModel() -> MockLanguageModelV4 {
        MockLanguageModelV4(doGenerate: .singleValue(LanguageModelV4GenerateResult(
            content: [.text(LanguageModelV4Text(text: "done"))],
            finishReason: .init(unified: .stop),
            usage: LanguageModelV4Usage(inputTokens: .init(total: 1), outputTokens: .init(total: 1))
        )))
    }

    private func acceptedCall(_ json: String, tools: ToolSet, id: String = "c1", repaired: Bool) async throws -> TypedToolCall {
        if repaired {
            return try await parse("invalid", tools: tools, id: id, repair: { options in
                LanguageModelV4ToolCall(toolCallId: options.toolCall.toolCallId, toolName: "echo", input: json)
            })
        }
        return try await parse(json, tools: tools, id: id)
    }

    /// Exercise response conversion and actual persisted message decoding before resume.
    private func resumeMessages(calls: [TypedToolCall], requests: [(id: String, call: TypedToolCall)],
                                responses: [ToolApprovalResponse]) async throws -> [ModelMessage] {
        var content: [ContentPart] = calls.map { .toolCall($0, providerMetadata: nil) }
        content += requests.map { .toolApprovalRequest(ToolApprovalRequestOutput(approvalId: $0.id, toolCall: $0.call)) }
        var messages = try await toResponseMessages(content: content, tools: nil).map { $0.modelMessage }
        messages.append(.tool(ToolModelMessage(content: responses.map { .toolApprovalResponse($0) })))
        return try JSONDecoder().decode([ModelMessage].self, from: JSONEncoder().encode(messages))
    }

    /// Uses the real public entry point in each mode, not the collector/executor alone.
    private func resume(_ messages: [ModelMessage], tools: ToolSet, streaming: Bool) async throws {
        if streaming {
            let parts: [LanguageModelV4StreamPart] = [
                .streamStart(warnings: []),
                .finish(finishReason: .init(unified: .stop),
                        usage: LanguageModelV4Usage(inputTokens: .init(total: 1), outputTokens: .init(total: 1)),
                        providerMetadata: nil)
            ]
            let stream = AsyncThrowingStream<LanguageModelV4StreamPart, Error> { continuation in
                parts.forEach { continuation.yield($0) }; continuation.finish()
            }
            let model = MockLanguageModelV4(doStream: .singleValue(LanguageModelV4StreamResult(stream: stream)))
            let result: DefaultStreamTextResult<String, String> = try streamText(
                model: model, tools: tools, instructions: nil, messages: messages
            )
            _ = try await convertReadableStreamToArray(result.fullStream)
        } else {
            let _: DefaultGenerateTextResult<String> = try await generateText(
                model: finishModel(), tools: tools, messages: messages
            )
        }
    }

    @Test("distinct approval IDs for the same call fail closed in generateText and stream resume")
    func multipleRequestsForOneCallNeverExecute() async throws {
        for streaming in [false, true] {
            for dynamic in [false, true] {
                for repaired in [false, true] {
                    // Two approvals; both mixed decision orders; or only one answered request.
                    for decisions in [[true, true], [true, false], [false, true], [true]] {
                        let recorder = Recorder()
                        let tools = tools(recorder, dynamic: dynamic, approval: true)
                        let json = samples.last!
                        let call = try await acceptedCall(json, tools: tools, repaired: repaired)
                        #expect(call.invalid != true && call.isDynamic == dynamic && call.rawInput?.json == json)
                        let responses = decisions.enumerated().map {
                            ToolApprovalResponse(approvalId: "a\($0.offset + 1)", approved: $0.element)
                        }
                        let messages = try await resumeMessages(calls: [call], requests: [("a1", call), ("a2", call)], responses: responses)
                        let collected = try collectToolApprovals(messages: messages)
                        #expect(collected.approvedToolApprovals.isEmpty && collected.deniedToolApprovals.isEmpty)
                        try await resume(messages, tools: tools, streaming: streaming)
                        #expect(await recorder.values.isEmpty)
                    }
                }
            }
        }
    }

    @Test("one matching approval executes once with accepted or repaired static/dynamic raw input")
    func singleRequestResumesExactlyOnce() async throws {
        for streaming in [false, true] {
            for dynamic in [false, true] {
                for repaired in [false, true] {
                    let recorder = Recorder()
                    let tools = tools(recorder, dynamic: dynamic, approval: true)
                    let json = samples.last!
                    let call = try await acceptedCall(json, tools: tools, repaired: repaired)
                    let messages = try await resumeMessages(calls: [call], requests: [("a1", call)], responses: [
                        ToolApprovalResponse(approvalId: "a1", approved: true)
                    ])
                    let collected = try collectToolApprovals(messages: messages)
                    #expect(collected.approvedToolApprovals.count == 1)
                    #expect(collected.approvedToolApprovals.first?.toolCall.isDynamic == dynamic)
                    let validated = try await validateApprovedToolApprovals(
                        collected.approvedToolApprovals, tools: tools, toolApproval: nil, messages: messages,
                        toolsContext: [:], runtimeContext: [:], refineToolInput: nil)
                    if let invalid = validated.invalid.first { throw invalid.error }
                    let accepted = try #require(validated.approved.first)
                    let confirmed = try await validatedToolCallRawInput(accepted.toolCall, tool: #require(tools["echo"]))
                    #expect(confirmed?.json == json)
                    try await resume(messages, tools: tools, streaming: streaming)
                    let recordedValues = await recorder.values
                    #expect(recordedValues == [ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: json)])
                }
            }
        }
    }

    @Test("independent calls retain their own single approvals when another call is ambiguous")
    func independentCallApprovalsStayIndependent() async throws {
        for streaming in [false, true] {
            for dynamic in [false, true] {
                for repaired in [false, true] {
                    for ambiguousFirst in [false, true] {
                        let recorder = Recorder()
                        let tools = tools(recorder, dynamic: dynamic, approval: true)
                        let json = samples.last!
                        let first = try await acceptedCall(json, tools: tools, id: "c1", repaired: repaired)
                        let second = try await acceptedCall(json, tools: tools, id: "c2", repaired: repaired)
                        var requests = [(id: "a1", call: first), (id: "b1", call: second)]
                        var responses = [ToolApprovalResponse(approvalId: "a1", approved: true),
                                         ToolApprovalResponse(approvalId: "b1", approved: true)]
                        if ambiguousFirst {
                            requests.append(("a2", first))
                            responses.append(ToolApprovalResponse(approvalId: "a2", approved: false))
                        }
                        let messages = try await resumeMessages(calls: [first, second], requests: requests, responses: responses)
                        try await resume(messages, tools: tools, streaming: streaming)
                        let values = await recorder.values
                        let expectedIDs = ambiguousFirst ? ["c2"] : ["c1", "c2"]
                        #expect(values.count == expectedIDs.count)
                        let recorded = values.compactMap { $0 }.sorted { $0.toolCallId < $1.toolCallId }
                        let expected = expectedIDs.map {
                            ToolCallRawInput(toolCallId: $0, toolName: "echo", json: json)
                        }
                        #expect(recorded == expected)
                    }
                }
            }
        }
    }

    @Test("real parse and execute preserve final JSON for static and dynamic tools")
    func immediate() async throws {
        for dynamic in [false, true] {
            for json in samples {
                let recorder = Recorder()
                let tools = tools(recorder, dynamic: dynamic)
                let call = try await parse(json, tools: tools)
                #expect(call.invalid != true)
                #expect(call.isDynamic == dynamic)
                #expect(call.rawInput?.json == json)
                let output = try await execute(call, tools: tools)
                guard case .result = output?.output else { Issue.record("Expected execution result"); continue }
                let recordedValues = await recorder.values
                #expect(recordedValues == [ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: json)])
            }
        }
    }

    @Test("accepted repair bytes replace failed bytes and survive actual approval resume")
    func repairedApprovalResume() async throws {
        for dynamic in [false, true] {
            for json in samples {
                let recorder = Recorder()
                let tools = tools(recorder, dynamic: dynamic, approval: true)
                let call = try await parse("invalid", tools: tools, repair: { options in
                    LanguageModelV4ToolCall(toolCallId: options.toolCall.toolCallId, toolName: "echo", input: json)
                })
                #expect(call.rawInput?.json == json)
                let messages = try await approvalMessages(call)
                let collected = try collectToolApprovals(messages: messages)
                #expect(collected.approvedToolApprovals.first?.toolCall.isDynamic == dynamic)
                let validated = try await validateApprovedToolApprovals(
                    collected.approvedToolApprovals, tools: tools, toolApproval: nil, messages: messages,
                    toolsContext: [:], runtimeContext: [:], refineToolInput: nil)
                if let invalid = validated.invalid.first { throw invalid.error }
                let accepted = try #require(validated.approved.first)
                let confirmed = try await validatedToolCallRawInput(accepted.toolCall, tool: #require(tools["echo"]))
                #expect(confirmed?.json == json)
                let _: DefaultGenerateTextResult<String> = try await generateText(
                    model: finishModel(), tools: tools, messages: messages
                )
                let recordedValues = await recorder.values
                #expect(recordedValues == [ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: json)])
            }
        }
    }

    @Test("stream immediate and resolver approval pass original final bytes")
    func streamedExecution() async throws {
        for dynamic in [false, true] {
            for approval in [false, true] {
                let json = samples.last!
                let recorder = Recorder()
                let tools = tools(recorder, dynamic: dynamic, approval: approval)
                let parts: [LanguageModelV4StreamPart] = [
                    .streamStart(warnings: []),
                    .toolCall(LanguageModelV4ToolCall(toolCallId: "c1", toolName: "echo", input: json)),
                    .finish(finishReason: .init(unified: .toolCalls),
                            usage: LanguageModelV4Usage(inputTokens: .init(total: 1), outputTokens: .init(total: 1)),
                            providerMetadata: nil)
                ]
                let stream = AsyncThrowingStream<LanguageModelV4StreamPart, Error> { continuation in
                    parts.forEach { continuation.yield($0) }; continuation.finish()
                }
                let model = MockLanguageModelV4(doStream: .singleValue(LanguageModelV4StreamResult(stream: stream)))
                let result: DefaultStreamTextResult<String, String> = try streamText(
                    model: model, tools: tools, prompt: "test",
                    toolApproval: .generic { _ in .approved() }
                )
                _ = try await convertReadableStreamToArray(result.fullStream)
                let recordedValues = await recorder.values
                #expect(recordedValues == [ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: json)])
            }
        }
    }

    @Test("invalid, oversized, schema denied, and changed repair ID never execute")
    func rejectedParse() async throws {
        let recorder = Recorder()
        let tools = tools(recorder)
        for json in ["{", "[]", String(repeating: " ", count: ToolCallRawInput.maximumUTF8Bytes + 1)] {
            let call = try await parse(json, tools: tools)
            #expect(call.invalid == true)
            #expect(call.rawInput == nil)
            _ = try await execute(call, tools: tools)
        }
        let call = try await parse("invalid", tools: tools, repair: { _ in
            LanguageModelV4ToolCall(toolCallId: "different-call", toolName: "echo", input: "{}")
        })
        #expect(call.invalid == true)
        _ = try await execute(call, tools: tools)
        #expect(await recorder.values.isEmpty)
    }

    @Test("persisted raw input must match call, tool, value, dynamic type and current schema")
    func forgedOrStaleProvenance() async throws {
        let recorder = Recorder()
        let tools = tools(recorder)
        let valid = try await parse("{\"n\":1}", tools: tools)
        for raw in [
            ToolCallRawInput(toolCallId: "other", toolName: "echo", json: "{\"n\":1}"),
            ToolCallRawInput(toolCallId: "c1", toolName: "other", json: "{\"n\":1}"),
            ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: "{"),
            ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: "{\"n\":2}"),
            ToolCallRawInput(toolCallId: "c1", toolName: "echo", json: String(repeating: " ", count: ToolCallRawInput.maximumUTF8Bytes + 1))
        ] {
            let call = TypedToolCall.static(StaticToolCall(toolCallId: "c1", toolName: "echo", input: valid.input, rawInput: raw))
            _ = try await execute(call, tools: tools)
            let _: DefaultGenerateTextResult<String> = try await generateText(
                model: finishModel(), tools: tools, messages: await approvalMessages(call)
            )
        }
        _ = try await execute(valid, tools: self.tools(recorder, dynamic: true))
        let staleTools: ToolSet = ["echo": Tool(
            inputSchema: FlexibleSchema(jsonSchema(.object(["type": .string("object"), "required": .array([.string("missing")])]))),
            execute: { _, options in await recorder.append(options.rawInput); return .value(.null) }
        )]
        _ = try await execute(valid, tools: staleTools)
        let _: DefaultGenerateTextResult<String> = try await generateText(
            model: finishModel(), tools: staleTools, messages: await approvalMessages(valid)
        )
        _ = try await execute(valid, tools: tools, abort: { true })
        #expect(await recorder.values.isEmpty)
    }

    @Test("cancellation during live schema validation prevents executor entry")
    func cancellationDuringValidation() async throws {
        let recorder = Recorder()
        let gate = ValidationGate()
        let schema = Schema<JSONValue>(jsonSchemaResolver: { .object([:]) }, validator: { value in
            let converted = try jsonValue(from: value)
            await gate.holdIfArmed()
            return .success(value: converted)
        })
        let tools: ToolSet = ["echo": Tool(inputSchema: FlexibleSchema(schema), execute: { _, options in
            await recorder.append(options.rawInput); return .value(.null)
        })]
        let call = try await parse(samples[0], tools: tools)
        await gate.arm()
        let task = Task { try await execute(call, tools: tools) }
        await gate.waitUntilHeld()
        task.cancel()
        await gate.release()
        _ = try await task.value
        #expect(await recorder.values.isEmpty)
    }

    @Test("denial, unknown approval and ambiguous correlation do not resume execution")
    func deniedOrAmbiguousResume() async throws {
        let recorder = Recorder()
        let tools = tools(recorder, approval: true)
        let call = try await parse(samples[0], tools: tools)
        let denied = try await approvalMessages(call, approved: false)
        let _: DefaultGenerateTextResult<String> = try await generateText(model: finishModel(), tools: tools, messages: denied)
        var ambiguous = try await approvalMessages(call)
        ambiguous.append(.tool(ToolModelMessage(content: [
            .toolApprovalResponse(ToolApprovalResponse(approvalId: "a1", approved: true)),
            .toolApprovalResponse(ToolApprovalResponse(approvalId: "a1", approved: true))
        ])))
        #expect(try collectToolApprovals(messages: ambiguous).approvedToolApprovals.isEmpty)
        let _: DefaultGenerateTextResult<String> = try await generateText(model: finishModel(), tools: tools, messages: ambiguous)
        var unknown = try await approvalMessages(call)
        unknown[unknown.count - 1] = .tool(ToolModelMessage(content: [
            .toolApprovalResponse(ToolApprovalResponse(approvalId: "unknown", approved: true))
        ]))
        await #expect(throws: InvalidToolApprovalError.self) {
            let _: DefaultGenerateTextResult<String> = try await generateText(model: finishModel(), tools: tools, messages: unknown)
        }
        #expect(await recorder.values.isEmpty)
    }

    @Test("legacy missing provenance remains nil; no normalized JSON is called raw")
    func legacy() async throws {
        let recorder = Recorder()
        let tools = tools(recorder)
        let call = TypedToolCall.static(StaticToolCall(toolCallId: "c1", toolName: "echo", input: .object([:])))
        let collected = try collectToolApprovals(messages: try await approvalMessages(call))
        #expect(collected.approvedToolApprovals.first?.toolCall.rawInput == nil)
        _ = try await execute(call, tools: tools)
        #expect(await recorder.values.count == 1)
        #expect(await recorder.values.first! == nil)
        let empty = try await parse("", tools: tools)
        #expect(empty.invalid != true && empty.rawInput == nil)
    }
}
