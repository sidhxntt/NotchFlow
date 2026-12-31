import XCTest
@testable import NotchCapabilities

final class AskStreamPolicyTests: XCTestCase {
    func testRecognisesServersThatRefuseTools() {
        XCTAssertTrue(AskStreamPolicy.isToolsUnsupported(
            #"{"error":{"message":"registry.ollama.ai/library/gemma3:4b does not support tools"}}"#))
        XCTAssertTrue(AskStreamPolicy.isToolsUnsupported(
            "tools param requires --jinja flag"))
        XCTAssertTrue(AskStreamPolicy.isToolsUnsupported(
            "Function calling with tools is not supported for this model"))
    }

    func testToolRefusalIgnoresReasoningEffortAndUnrelatedErrors() {
        // The gpt-5.6 refusal has its own recovery: reasoning off, tools kept.
        XCTAssertFalse(AskStreamPolicy.isToolsUnsupported(
            "Function tools with reasoning_effort are not supported for gpt-5.6-luna in /v1/chat/completions."))
        XCTAssertFalse(AskStreamPolicy.isToolsUnsupported("stream_options is not supported"))
        XCTAssertFalse(AskStreamPolicy.isToolsUnsupported("model 'phi' not found"))
        XCTAssertFalse(AskStreamPolicy.isToolsUnsupported(""))
    }

    func testRecognisesWebSearchRejection() {
        XCTAssertTrue(AskStreamPolicy.isWebSearchRejected(
            #"{"type":"error","error":{"type":"invalid_request_error","message":"Web search is not enabled for this organization."}}"#))
        XCTAssertTrue(AskStreamPolicy.isWebSearchRejected("tools.3: web_search_20260318 is not available"))
        XCTAssertFalse(AskStreamPolicy.isWebSearchRejected("max_tokens: must be at most 64000"))
    }

    func testRejectedKeyOffersSettingsAndTransientFailuresOfferRetry() {
        XCTAssertTrue(AskStreamPolicy.failureNeedsSetup(isConfigured: false, httpStatus: nil))
        XCTAssertTrue(AskStreamPolicy.failureNeedsSetup(isConfigured: true, httpStatus: 401))
        XCTAssertTrue(AskStreamPolicy.failureNeedsSetup(isConfigured: true, httpStatus: 403))
        XCTAssertFalse(AskStreamPolicy.failureNeedsSetup(isConfigured: true, httpStatus: 429))
        XCTAssertFalse(AskStreamPolicy.failureNeedsSetup(isConfigured: true, httpStatus: 500))
        XCTAssertFalse(AskStreamPolicy.failureNeedsSetup(isConfigured: true, httpStatus: nil))
    }

    func testFinishDeliversTheTailTheChildWroteBeforeExiting() throws {
        let pipe = Pipe()
        let reader = CLIPipeReader(pipe.fileHandleForReading)
        let writer = pipe.fileHandleForWriting
        // Never started: everything is still buffered when the child "exits",
        // the exact moment the readability handler used to lose.
        writer.write(Data("{\"type\":\"a\"}\n{\"type\":\"result\"}".utf8))
        try writer.close()

        var collected = Data()
        reader.finish { collected.append($0) }

        XCTAssertEqual(String(decoding: collected, as: UTF8.self),
                       "{\"type\":\"a\"}\n{\"type\":\"result\"}\n")
    }

    func testFinishDoesNotBlockWhileTheWriteEndStaysOpen() {
        let pipe = Pipe()
        let reader = CLIPipeReader(pipe.fileHandleForReading)
        // A grandchild still holding the pipe: no EOF ever arrives.
        pipe.fileHandleForWriting.write(Data("partial".utf8))

        var collected = Data()
        reader.finish { collected.append($0) }

        XCTAssertEqual(String(decoding: collected, as: UTF8.self), "partial\n")
        try? pipe.fileHandleForWriting.close()
    }

    func testFinishRunsOnce() throws {
        let pipe = Pipe()
        let reader = CLIPipeReader(pipe.fileHandleForReading)
        try pipe.fileHandleForWriting.close()
        var calls = 0
        reader.finish { _ in calls += 1 }
        reader.finish { _ in calls += 1 }
        XCTAssertEqual(calls, 1)
    }
}
