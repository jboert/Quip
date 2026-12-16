import XCTest
@testable import Quip

/// Unit tests for MessageProtocol encoding/decoding.
/// Verifies that all message types produce the expected JSON structure
/// and can be round-tripped through encode/decode, ensuring cross-platform
/// compatibility with the Android Protocol.kt.
final class MessageProtocolTests: XCTestCase {

    // MARK: - Outgoing messages (iPhone → Mac)

    func testSelectWindowMessageEncoding() throws {
        let msg = SelectWindowMessage(windowId: "win-123")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "select_window")
        XCTAssertEqual(dict["windowId"] as? String, "win-123")
    }

    func testSendTextMessageEncoding() throws {
        let msg = SendTextMessage(windowId: "win-1", text: "hello world")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "send_text")
        XCTAssertEqual(dict["windowId"] as? String, "win-1")
        XCTAssertEqual(dict["text"] as? String, "hello world")
        XCTAssertEqual(dict["pressReturn"] as? Bool, true)
    }

    func testSendTextMessagePressReturnFalse() throws {
        let msg = SendTextMessage(windowId: "win-1", text: "hi", pressReturn: false)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["pressReturn"] as? Bool, false)
    }

    func testQuickActionMessageEncoding() throws {
        let msg = QuickActionMessage(windowId: "win-2", action: "press_ctrl_c")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "quick_action")
        XCTAssertEqual(dict["windowId"] as? String, "win-2")
        XCTAssertEqual(dict["action"] as? String, "press_ctrl_c")
    }

    func testSTTStateMessageStarted() throws {
        let msg = STTStateMessage.started(windowId: "win-5")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "stt_started")
        XCTAssertEqual(dict["windowId"] as? String, "win-5")
    }

    func testSTTStateMessageEnded() throws {
        let msg = STTStateMessage.ended(windowId: "win-5")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "stt_ended")
        XCTAssertEqual(dict["windowId"] as? String, "win-5")
    }

    func testRequestContentMessageEncoding() throws {
        let msg = RequestContentMessage(windowId: "win-3")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "request_content")
        XCTAssertEqual(dict["windowId"] as? String, "win-3")
    }

    func testArrangeWindowsMessageHorizontalEncoding() throws {
        let msg = ArrangeWindowsMessage(layout: .horizontal)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "arrange_windows")
        XCTAssertEqual(dict["layout"] as? String, "horizontal")
    }

    func testArrangeWindowsMessageVerticalEncoding() throws {
        let msg = ArrangeWindowsMessage(layout: .vertical)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["layout"] as? String, "vertical")
    }

    func testArrangeWindowsRoundTrip() throws {
        let original = ArrangeWindowsMessage(layout: .horizontal)
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let decoded = try XCTUnwrap(MessageCoder.decode(ArrangeWindowsMessage.self, from: data))

        XCTAssertEqual(decoded.type, "arrange_windows")
        XCTAssertEqual(decoded.layout, .horizontal)
    }

    /// GH #20 — unknown wire values must fail Codable decode loudly so
    /// the Mac handler can log + reject instead of silently dropping.
    func testArrangeWindowsRejectsUnknownLayout() throws {
        let json = #"{"type":"arrange_windows","layout":"diagonal"}"#
        let data = try XCTUnwrap(json.data(using: .utf8))
        XCTAssertNil(MessageCoder.decode(ArrangeWindowsMessage.self, from: data),
                     "Unknown layout values must fail decode — silent fallthrough was the bug")
    }

    /// GH #20 — phone's local "grid" mode does NOT travel over the
    /// wire, so the wire enum stays restricted. If a Mac-side grid
    /// arranger is ever added, this test gets updated in lockstep with
    /// the enum extension.
    func testArrangeWindowsWireEnumStillRejectsGrid() throws {
        let json = #"{"type":"arrange_windows","layout":"grid"}"#
        let data = try XCTUnwrap(json.data(using: .utf8))
        XCTAssertNil(MessageCoder.decode(ArrangeWindowsMessage.self, from: data),
                     "Phone-side grid arrangement is local; the wire enum stays {horizontal, vertical}")
    }

    // MARK: - Authentication messages

    func testAuthMessageEncoding() throws {
        let msg = AuthMessage(pin: "123456")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "auth")
        XCTAssertEqual(dict["pin"] as? String, "123456")
    }

    func testAuthMessageRoundTrip() throws {
        let original = AuthMessage(pin: "987654")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(AuthMessage.self, from: data))
        XCTAssertEqual(original.pin, restored.pin)
        XCTAssertEqual(original.type, restored.type)
    }

    func testAuthResultSuccessEncoding() throws {
        let msg = AuthResultMessage(success: true)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "auth_result")
        XCTAssertEqual(dict["success"] as? Bool, true)
    }

    func testAuthResultFailureEncoding() throws {
        let msg = AuthResultMessage(success: false, error: "Invalid PIN")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "auth_result")
        XCTAssertEqual(dict["success"] as? Bool, false)
        XCTAssertEqual(dict["error"] as? String, "Invalid PIN")
    }

    func testAuthResultDecoding() throws {
        let json = """
        {"type":"auth_result","success":true,"error":null}
        """.data(using: .utf8)!

        let msg = try XCTUnwrap(MessageCoder.decode(AuthResultMessage.self, from: json))
        XCTAssertEqual(msg.type, "auth_result")
        XCTAssertTrue(msg.success)
        XCTAssertNil(msg.error)
    }

    func testAuthResultFailureDecoding() throws {
        let json = """
        {"type":"auth_result","success":false,"error":"Invalid PIN"}
        """.data(using: .utf8)!

        let msg = try XCTUnwrap(MessageCoder.decode(AuthResultMessage.self, from: json))
        XCTAssertFalse(msg.success)
        XCTAssertEqual(msg.error, "Invalid PIN")
    }

    // MARK: - Incoming messages (Mac → iPhone)

    func testLayoutUpdateDecoding() throws {
        let json = """
        {
            "type": "layout_update",
            "monitor": "Built-in Display",
            "windows": [
                {
                    "id": "w1",
                    "name": "Terminal",
                    "app": "Terminal",
                    "enabled": true,
                    "frame": { "x": 0.0, "y": 0.0, "width": 0.5, "height": 1.0 },
                    "state": "waiting_for_input",
                    "color": "#FF6B6B"
                },
                {
                    "id": "w2",
                    "name": "iTerm2",
                    "app": "iTerm2",
                    "enabled": false,
                    "frame": { "x": 0.5, "y": 0.0, "width": 0.5, "height": 1.0 },
                    "state": "neutral",
                    "color": "#4ECDC4"
                }
            ]
        }
        """.data(using: .utf8)!

        let update = try XCTUnwrap(MessageCoder.decode(LayoutUpdate.self, from: json))

        XCTAssertEqual(update.type, "layout_update")
        XCTAssertEqual(update.monitor, "Built-in Display")
        XCTAssertEqual(update.windows.count, 2)

        let w1 = update.windows[0]
        XCTAssertEqual(w1.id, "w1")
        XCTAssertEqual(w1.name, "Terminal")
        XCTAssertTrue(w1.enabled)
        XCTAssertEqual(w1.frame.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(w1.frame.width, 0.5, accuracy: 0.001)
        XCTAssertEqual(w1.state, "waiting_for_input")
        XCTAssertEqual(w1.color, "#FF6B6B")

        let w2 = update.windows[1]
        XCTAssertEqual(w2.id, "w2")
        XCTAssertFalse(w2.enabled)
        XCTAssertEqual(w2.frame.x, 0.5, accuracy: 0.001)
    }

    func testStateChangeMessageDecoding() throws {
        let json = """
        {"type":"state_change","windowId":"w1","state":"busy"}
        """.data(using: .utf8)!

        let msg = try XCTUnwrap(MessageCoder.decode(StateChangeMessage.self, from: json))
        XCTAssertEqual(msg.type, "state_change")
        XCTAssertEqual(msg.windowId, "w1")
        XCTAssertEqual(msg.state, "busy")
    }

    func testTerminalContentMessageDecoding() throws {
        let json = """
        {"type":"terminal_content","windowId":"w1","content":"$ ls\\nfoo bar\\n"}
        """.data(using: .utf8)!

        let msg = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: json))
        XCTAssertEqual(msg.type, "terminal_content")
        XCTAssertEqual(msg.windowId, "w1")
        XCTAssertEqual(msg.content, "$ ls\nfoo bar\n")
    }

    // MARK: - MessageCoder.messageType

    func testMessageTypeExtraction() throws {
        let cases: [(String, String)] = [
            (#"{"type":"layout_update","monitor":"M","windows":[]}"#, "layout_update"),
            (#"{"type":"state_change","windowId":"w1","state":"busy"}"#, "state_change"),
            (#"{"type":"terminal_content","windowId":"w1","content":"x"}"#, "terminal_content"),
            (#"{"type":"select_window","windowId":"w1"}"#, "select_window"),
            (#"{"type":"send_text","windowId":"w1","text":"hi","pressReturn":true}"#, "send_text"),
            (#"{"type":"quick_action","windowId":"w1","action":"press_return"}"#, "quick_action"),
            (#"{"type":"stt_started","windowId":"w1"}"#, "stt_started"),
            (#"{"type":"stt_ended","windowId":"w1"}"#, "stt_ended"),
            (#"{"type":"request_content","windowId":"w1"}"#, "request_content"),
            (#"{"type":"auth","pin":"123456"}"#, "auth"),
            (#"{"type":"auth_result","success":true,"error":null}"#, "auth_result"),
            (#"{"type":"duplicate_window","sourceWindowId":"s1"}"#, "duplicate_window"),
            (#"{"type":"close_window","windowId":"w1"}"#, "close_window"),
            (#"{"type":"output_delta","windowId":"w1","windowName":"n","text":"x","isFinal":true}"#, "output_delta"),
            (#"{"type":"tts_audio","windowId":"w1","windowName":"n","sessionId":"s","sequence":0,"isFinal":true,"audioBase64":"","format":"wav"}"#, "tts_audio"),
        ]

        for (json, expectedType) in cases {
            let data = json.data(using: .utf8)!
            let msgType = MessageCoder.messageType(from: data)
            XCTAssertEqual(msgType, expectedType, "Failed for: \(json)")
        }
    }

    func testUnknownMessageTypeDoesNotCrash() {
        let json = #"{"type":"future_message","data":123}"#.data(using: .utf8)!
        let msgType = MessageCoder.messageType(from: json)
        XCTAssertEqual(msgType, "future_message")
    }

    // MARK: - Round-trip tests

    func testSelectWindowRoundTrip() throws {
        let original = SelectWindowMessage(windowId: "round-trip-1")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(SelectWindowMessage.self, from: data))
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.type, restored.type)
    }

    func testSendTextRoundTrip() throws {
        let original = SendTextMessage(windowId: "rt-2", text: "Hello, Quip!")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: data))
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.text, restored.text)
        XCTAssertEqual(original.pressReturn, restored.pressReturn)
    }

    func testQuickActionRoundTrip() throws {
        let original = QuickActionMessage(windowId: "rt-3", action: "clear_terminal")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(QuickActionMessage.self, from: data))
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.action, restored.action)
    }

    func testQuickActionFingerprintRoundTrip() throws {
        let original = QuickActionMessage(windowId: "rt-4", action: "select_2",
                                          promptFingerprint: "abc123")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(QuickActionMessage.self, from: data))
        XCTAssertEqual(restored.promptFingerprint, "abc123")
    }

    func testQuickActionFingerprintAbsentDecodesNil() throws {
        // Old phones omit the field entirely — must decode to nil, not throw.
        let legacyJSON = #"{"type":"quick_action","windowId":"w","action":"press_y"}"#
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let restored = try XCTUnwrap(MessageCoder.decode(QuickActionMessage.self, from: data))
        XCTAssertNil(restored.promptFingerprint)
        XCTAssertEqual(restored.action, "press_y")
    }

    // §6.1 — prompt metadata (optional, back-compat)

    func testPromptEntryMetadataRoundTrip() throws {
        let e = PromptEntry(id: "p1", label: "Ship", body: "ship it",
                            tags: ["release", "swift"], targetAgent: "claude", description: "one-liner")
        let data = try XCTUnwrap(MessageCoder.encode(e))
        let r = try XCTUnwrap(MessageCoder.decode(PromptEntry.self, from: data))
        XCTAssertEqual(r.tags, ["release", "swift"])
        XCTAssertEqual(r.targetAgent, "claude")
        XCTAssertEqual(r.description, "one-liner")
    }

    func testPromptEntryLegacyDecodesNilMetadata() throws {
        // Old Mac broadcasts only id/label/body — must decode with nil metadata.
        let legacy = #"{"id":"p","label":"L","body":"B"}"#
        let data = try XCTUnwrap(legacy.data(using: .utf8))
        let r = try XCTUnwrap(MessageCoder.decode(PromptEntry.self, from: data))
        XCTAssertNil(r.tags)
        XCTAssertNil(r.targetAgent)
        XCTAssertNil(r.description)
        XCTAssertEqual(r.body, "B")
    }

    func testPutPromptMetadataRoundTrip() throws {
        let mid = UUID()
        let m = PutPromptMessage(id: "p", label: "L", body: "B", messageId: mid,
                                 tags: ["x"], targetAgent: "cursor", description: "d")
        let data = try XCTUnwrap(MessageCoder.encode(m))
        let r = try XCTUnwrap(MessageCoder.decode(PutPromptMessage.self, from: data))
        XCTAssertEqual(r.messageId, mid)
        XCTAssertEqual(r.tags, ["x"])
        XCTAssertEqual(r.targetAgent, "cursor")
        XCTAssertEqual(r.description, "d")
    }

    func testPutPromptLegacyDecodesWithoutMessageID() throws {
        let legacy = #"{"type":"put_prompt","id":"p","label":"L","body":"B"}"#
        let data = try XCTUnwrap(legacy.data(using: .utf8))
        let r = try XCTUnwrap(MessageCoder.decode(PutPromptMessage.self, from: data))
        XCTAssertNil(r.messageId)
        XCTAssertEqual(r.id, "p")
        XCTAssertEqual(r.body, "B")
    }

    func testPromptMutationAcksRoundTrip() throws {
        let putId = UUID()
        let put = PutPromptAckMessage(messageId: putId, id: "ship", success: true)
        let putData = try XCTUnwrap(MessageCoder.encode(put))
        let putRestored = try XCTUnwrap(MessageCoder.decode(PutPromptAckMessage.self, from: putData))
        XCTAssertEqual(putRestored.type, "put_prompt_ack")
        XCTAssertEqual(putRestored.messageId, putId)
        XCTAssertEqual(putRestored.id, "ship")
        XCTAssertTrue(putRestored.success)
        XCTAssertNil(putRestored.error)

        let deleteId = UUID()
        let delete = DeletePromptAckMessage(messageId: deleteId, id: "ship", success: false, error: "not found")
        let deleteData = try XCTUnwrap(MessageCoder.encode(delete))
        let deleteRestored = try XCTUnwrap(MessageCoder.decode(DeletePromptAckMessage.self, from: deleteData))
        XCTAssertEqual(deleteRestored.type, "delete_prompt_ack")
        XCTAssertEqual(deleteRestored.messageId, deleteId)
        XCTAssertEqual(deleteRestored.id, "ship")
        XCTAssertFalse(deleteRestored.success)
        XCTAssertEqual(deleteRestored.error, "not found")
    }

    func testDeletePromptMessageRoundTripAndLegacyDecode() throws {
        let mid = UUID()
        let msg = DeletePromptMessage(id: "ship", messageId: mid)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let restored = try XCTUnwrap(MessageCoder.decode(DeletePromptMessage.self, from: data))
        XCTAssertEqual(restored.messageId, mid)
        XCTAssertEqual(restored.id, "ship")

        let legacy = #"{"type":"delete_prompt","id":"ship"}"#
        let legacyData = try XCTUnwrap(legacy.data(using: .utf8))
        let legacyRestored = try XCTUnwrap(MessageCoder.decode(DeletePromptMessage.self, from: legacyData))
        XCTAssertNil(legacyRestored.messageId)
        XCTAssertEqual(legacyRestored.id, "ship")
    }

    func testDuplicateWindowMessageEncoding() throws {
        let msg = DuplicateWindowMessage(sourceWindowId: "src-1", agent: .codex)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "duplicate_window")
        XCTAssertEqual(dict["sourceWindowId"] as? String, "src-1")
        XCTAssertEqual(dict["agent"] as? String, "codex")
    }

    func testDuplicateWindowRoundTrip() throws {
        let original = DuplicateWindowMessage(sourceWindowId: "src-rt", agent: .terminal)
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(DuplicateWindowMessage.self, from: data))
        XCTAssertEqual(original.sourceWindowId, restored.sourceWindowId)
        XCTAssertEqual(original.agent, restored.agent)
        XCTAssertEqual(original.type, restored.type)
    }

    func testDuplicateWindowAgentDefaultsToNilForOldClients() throws {
        let json = #"{"type":"duplicate_window","sourceWindowId":"src-old"}"#
        let data = try XCTUnwrap(json.data(using: .utf8))
        let restored = try XCTUnwrap(MessageCoder.decode(DuplicateWindowMessage.self, from: data))
        XCTAssertNil(restored.agent)
        XCTAssertEqual(restored.sourceWindowId, "src-old")
    }

    func testSpawnWindowMessageEncoding() throws {
        let msg = SpawnWindowMessage(directory: "/Users/dev/project", agent: .terminal)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "spawn_window")
        XCTAssertEqual(dict["directory"] as? String, "/Users/dev/project")
        XCTAssertEqual(dict["agent"] as? String, "terminal")
    }

    func testSpawnWindowAgentDefaultsToNilForOldClients() throws {
        let json = #"{"type":"spawn_window","directory":"/tmp"}"#
        let data = try XCTUnwrap(json.data(using: .utf8))
        let restored = try XCTUnwrap(MessageCoder.decode(SpawnWindowMessage.self, from: data))
        XCTAssertNil(restored.agent)
        XCTAssertEqual(restored.directory, "/tmp")
    }

    func testCloseWindowMessageEncoding() throws {
        let msg = CloseWindowMessage(windowId: "w-kill")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "close_window")
        XCTAssertEqual(dict["windowId"] as? String, "w-kill")
    }

    func testCloseWindowRoundTrip() throws {
        let original = CloseWindowMessage(windowId: "w-rt")
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(CloseWindowMessage.self, from: data))
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.type, restored.type)
    }

    func testOutputDeltaMessageRoundTrip() throws {
        let original = OutputDeltaMessage(
            windowId: "w-od-1",
            windowName: "claude",
            text: "Hello from Claude\n",
            isFinal: true
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(OutputDeltaMessage.self, from: data))
        XCTAssertEqual(original.type, restored.type)
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.windowName, restored.windowName)
        XCTAssertEqual(original.text, restored.text)
        XCTAssertEqual(original.isFinal, restored.isFinal)
    }

    func testOutputDeltaMessageDefaultIsFinal() throws {
        let msg = OutputDeltaMessage(windowId: "w1", windowName: "n", text: "t")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["isFinal"] as? Bool, true)
    }

    func testTTSAudioMessageRoundTrip() throws {
        let original = TTSAudioMessage(
            windowId: "w-tts-1",
            windowName: "claude",
            sessionId: "sess-abc",
            sequence: 3,
            isFinal: false,
            audioBase64: "AAAAAA==",
            format: "wav"
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(TTSAudioMessage.self, from: data))
        XCTAssertEqual(original.type, restored.type)
        XCTAssertEqual(original.windowId, restored.windowId)
        XCTAssertEqual(original.windowName, restored.windowName)
        XCTAssertEqual(original.sessionId, restored.sessionId)
        XCTAssertEqual(original.sequence, restored.sequence)
        XCTAssertEqual(original.isFinal, restored.isFinal)
        XCTAssertEqual(original.audioBase64, restored.audioBase64)
        XCTAssertEqual(original.format, restored.format)
    }

    func testTTSAudioMessageFormatDefaultsToWav() throws {
        let msg = TTSAudioMessage(
            windowId: "w1", windowName: "n", sessionId: "s", sequence: 0,
            isFinal: true, audioBase64: ""
        )
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["format"] as? String, "wav")
    }

    func testLayoutUpdateRoundTrip() throws {
        let original = LayoutUpdate(
            monitor: "Test Monitor",
            windows: [
                WindowState(
                    id: "w1", name: "zsh", app: "Terminal",
                    enabled: true,
                    frame: WindowFrame(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
                    state: "neutral", color: "#AABBCC"
                )
            ]
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(LayoutUpdate.self, from: data))
        XCTAssertEqual(original.monitor, restored.monitor)
        XCTAssertEqual(original.windows.count, restored.windows.count)
        XCTAssertEqual(original.windows[0].id, restored.windows[0].id)
        XCTAssertEqual(original.windows[0].frame.x, restored.windows[0].frame.x, accuracy: 0.001)
    }

    // MARK: - Edge cases

    func testSendTextEmptyText() throws {
        let msg = SendTextMessage(windowId: "w1", text: "")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let restored = try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: data))
        XCTAssertEqual(restored.text, "")
    }

    func testSendTextSpecialCharacters() throws {
        let text = #"echo "hello" && ls -la | grep 'foo'"#
        let msg = SendTextMessage(windowId: "w1", text: text)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let restored = try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: data))
        XCTAssertEqual(restored.text, text)
    }

    func testTerminalContentMultiline() throws {
        let content = "line1\nline2\nline3\n\ttabbed"
        let msg = TerminalContentMessage(windowId: "w1", content: content)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let restored = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: data))
        XCTAssertEqual(restored.content, content)
    }

    func testLayoutUpdateEmptyWindows() throws {
        let json = #"{"type":"layout_update","monitor":"M","windows":[]}"#.data(using: .utf8)!
        let update = try XCTUnwrap(MessageCoder.decode(LayoutUpdate.self, from: json))
        XCTAssertEqual(update.windows.count, 0)
    }

    func testWindowFramePrecision() throws {
        let frame = WindowFrame(x: 0.123456, y: 0.654321, width: 0.5, height: 0.5)
        let data = try JSONEncoder().encode(frame)
        let restored = try JSONDecoder().decode(WindowFrame.self, from: data)
        XCTAssertEqual(frame.x, restored.x, accuracy: 1e-10)
        XCTAssertEqual(frame.y, restored.y, accuracy: 1e-10)
    }

    func testWindowStateBackwardCompatWithoutIsThinking() throws {
        // Old Mac builds don't populate `isThinking` or `folder` — verify the
        // custom init(from decoder:) defaults them correctly.
        let json = """
        {
          "id": "w1",
          "name": "Terminal",
          "app": "Terminal",
          "enabled": true,
          "frame": { "x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0 },
          "state": "neutral",
          "color": "#FFFFFF"
        }
        """.data(using: .utf8)!

        let state = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: json))
        XCTAssertFalse(state.isThinking, "isThinking should default to false when absent from JSON")
        XCTAssertNil(state.folder, "folder should default to nil when absent from JSON")
    }

    func testWindowStateRoundTripWithFolderAndIsThinking() throws {
        let original = WindowState(
            id: "w2", name: "zsh", app: "iTerm2", folder: "Quip",
            enabled: true,
            frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
            state: "busy", color: "#FF0000", isThinking: true
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: data))
        XCTAssertEqual(restored.folder, "Quip")
        XCTAssertTrue(restored.isThinking)
        XCTAssertEqual(original, restored)
    }

    func testWindowStateBackwardCompatWithoutClaudeMode() throws {
        // Old Mac builds don't populate `claudeMode` — verify the decoder
        // defaults it to nil and all other fields survive.
        let json = """
        {
          "id": "w1",
          "name": "Terminal",
          "app": "Terminal",
          "enabled": true,
          "frame": { "x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0 },
          "state": "neutral",
          "color": "#FFFFFF",
          "isThinking": false
        }
        """.data(using: .utf8)!

        let state = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: json))
        XCTAssertNil(state.claudeMode, "claudeMode should default to nil when absent")
    }

    func testWindowStateRoundTripWithClaudeMode() throws {
        let original = WindowState(
            id: "w3", name: "claude", app: "iTerm2", folder: "Quip",
            enabled: true,
            frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
            state: "neutral", color: "#00FF00", isThinking: true,
            claudeMode: "plan"
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: data))
        XCTAssertEqual(restored.claudeMode, "plan")
        XCTAssertEqual(original, restored)
    }

    func testClaudeModeRawValues() {
        // Cross-platform JSON key stability — iOS, Mac, and Android all match
        // on these raw strings, so changing them is a protocol break.
        XCTAssertEqual(ClaudeMode.normal.rawValue, "normal")
        XCTAssertEqual(ClaudeMode.plan.rawValue, "plan")
        XCTAssertEqual(ClaudeMode.autoAccept.rawValue, "autoAccept")
    }

    // MARK: - Claude Mode Cycle Math (#6)

    func testShiftTabPressesNoMovementWhenAlreadyOnTarget() {
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .normal, to: .normal), 0)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .plan, to: .plan), 0)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .autoAccept, to: .autoAccept), 0)
    }

    func testShiftTabPressesForwardThroughCycle() {
        // Cycle order: normal → autoAccept → plan → normal
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .normal, to: .autoAccept), 1)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .autoAccept, to: .plan), 1)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .plan, to: .normal), 1)
    }

    func testShiftTabPressesWrapsAround() {
        // Two presses needed when target is one step "behind" current
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .normal, to: .plan), 2)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .autoAccept, to: .normal), 2)
        XCTAssertEqual(ClaudeMode.shiftTabPresses(from: .plan, to: .autoAccept), 2)
    }

    func testShiftTabPressesAlwaysInRange() {
        // Cycle length is 3 — no path can ever require >2 presses.
        for from in ClaudeMode.cycle {
            for to in ClaudeMode.cycle {
                let presses = ClaudeMode.shiftTabPresses(from: from, to: to)
                XCTAssertGreaterThanOrEqual(presses, 0)
                XCTAssertLessThanOrEqual(presses, 2, "Cycle of length 3 should never need >2 presses, got \(presses) for \(from) → \(to)")
            }
        }
    }

    func testLayoutUpdateRoundTripWithScreenAspect() throws {
        let original = LayoutUpdate(
            monitor: "Built-in",
            screenAspect: 1.777,
            windows: []
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(LayoutUpdate.self, from: data))
        let restoredAspect = try XCTUnwrap(restored.screenAspect)
        XCTAssertEqual(restoredAspect, 1.777, accuracy: 0.001)
    }

    func testTerminalContentMessageRoundTripWithScreenshot() throws {
        let original = TerminalContentMessage(
            windowId: "w1",
            content: "$ ls\n",
            screenshot: "iVBORw0KGgoAAAANSUhEUg=="
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: data))
        XCTAssertEqual(restored.screenshot, "iVBORw0KGgoAAAANSUhEUg==")
    }

    func testTerminalContentMessagePreservesExplicitEmptyURLs() throws {
        let original = TerminalContentMessage(
            windowId: "w1",
            content: "$ pwd\n",
            urls: []
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let dict = try jsonDict(from: data)
        XCTAssertNotNil(dict["urls"], "modern Mac builds send [] so iOS can clear a stale URL tray")

        let restored = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: data))
        XCTAssertEqual(restored.urls, [])
    }

    func testTerminalContentMessageHasAutosuggestDefaultsFalseWhenAbsent() throws {
        // Pre-autosuggest Mac builds omit the field entirely — must decode false.
        let json = """
        {"type":"terminal_content","windowId":"w1","content":"$ ls\\n"}
        """.data(using: .utf8)!
        let msg = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: json))
        XCTAssertFalse(msg.hasAutosuggest)
    }

    func testTerminalContentMessageHasAutosuggestRoundTrip() throws {
        let original = TerminalContentMessage(
            windowId: "w1",
            content: "$ git ch\u{1B}[2meckout main\u{1B}[0m",
            autosuggest: TerminalAutosuggest(typed: "$ git ch", suggestion: "eckout main")
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: data))
        XCTAssertTrue(restored.hasAutosuggest)
        XCTAssertEqual(restored.autosuggest?.typed, "$ git ch")
        XCTAssertEqual(restored.autosuggest?.suggestion, "eckout main")
        XCTAssertEqual(restored.autosuggest?.accepted, "$ git checkout main")
    }

    /// A Mac old enough to send the flag but not the text: the button must
    /// still gate on, with nothing to render.
    func testTerminalContentMessageFlagWithoutTextStillReadsAsSuggestion() throws {
        let json = """
        {"type":"terminal_content","windowId":"w1","content":"$ ls","hasAutosuggest":true}
        """.data(using: .utf8)!
        let msg = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: json))
        XCTAssertTrue(msg.hasAutosuggest)
        XCTAssertNil(msg.autosuggest)
    }

    /// And the reverse: a peer that reads the text but whose flag went missing
    /// must not conclude there is no suggestion.
    func testTerminalContentMessageTextWithoutFlagStillReadsAsSuggestion() throws {
        let json = """
        {"type":"terminal_content","windowId":"w1","content":"$ ls","autosuggest":{"typed":"$ l","suggestion":"s -la"}}
        """.data(using: .utf8)!
        let msg = try XCTUnwrap(MessageCoder.decode(TerminalContentMessage.self, from: json))
        XCTAssertTrue(msg.hasAutosuggest)
        XCTAssertEqual(msg.autosuggest?.accepted, "$ ls -la")
    }

    /// The cap is enforced in the initializer, so no caller can put an
    /// unbounded scrape on a broadcast that fires every 500ms per window.
    func testTerminalAutosuggestTruncatesEachHalf() {
        let long = String(repeating: "x", count: AutosuggestLimits.maxCharacters + 50)
        let suggestion = TerminalAutosuggest(typed: long, suggestion: long)
        XCTAssertEqual(suggestion.typed.count, AutosuggestLimits.maxCharacters)
        XCTAssertEqual(suggestion.suggestion.count, AutosuggestLimits.maxCharacters)
    }

    func testTerminalAutosuggestAcceptedLineOmitsComposerMarker() {
        let suggestion = TerminalAutosuggest(typed: "› ", suggestion: "Ask Codex to do anything")
        XCTAssertEqual(suggestion.accepted, "Ask Codex to do anything")
    }

    // MARK: - Pinning

    /// The Mac owns the pin set and has already floated pinned windows to the
    /// front, so the flag is what lets a client DRAW the pin — order does not
    /// depend on it.
    func testWindowStatePinnedRoundTrips() throws {
        let original = WindowState(id: "w1", name: "zsh", app: "iTerm2", enabled: true,
                                   frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
                                   state: "neutral", color: "#4A90E2", isPinned: true)
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let restored = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: data))
        XCTAssertTrue(restored.isPinned)
    }

    /// A Mac that predates pinning omits the field; every window reads unpinned
    /// rather than failing to decode.
    func testWindowStatePinnedDefaultsFalseWhenAbsent() throws {
        let json = """
        {"id":"w1","name":"zsh","app":"iTerm2","enabled":true,"state":"neutral","color":"#4A90E2",
         "frame":{"x":0,"y":0,"width":1,"height":1}}
        """.data(using: .utf8)!
        let restored = try XCTUnwrap(MessageCoder.decode(WindowState.self, from: json))
        XCTAssertFalse(restored.isPinned)
    }

    /// Q-53: the Mac reports a window it minimized for the phone, so the tray
    /// can list it; a Mac from before the field reads every window as not
    /// minimized rather than failing to decode.
    func testWindowStateMinimizedRoundTripsAndDefaultsFalse() throws {
        let original = WindowState(id: "w1", name: "zsh", app: "iTerm2", enabled: true,
                                   frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
                                   state: "neutral", color: "#4A90E2", isMinimized: true)
        let data = try XCTUnwrap(MessageCoder.encode(original))
        XCTAssertTrue(try XCTUnwrap(MessageCoder.decode(WindowState.self, from: data)).isMinimized)

        let old = """
        {"id":"w1","name":"zsh","app":"iTerm2","enabled":true,"state":"neutral","color":"#4A90E2",
         "frame":{"x":0,"y":0,"width":1,"height":1}}
        """.data(using: .utf8)!
        XCTAssertFalse(try XCTUnwrap(MessageCoder.decode(WindowState.self, from: old)).isMinimized)
    }

    func testMinimizeWindowMessageEncodesAndRoundTrips() throws {
        let msg = MinimizeWindowMessage(windowId: "w-park")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "minimize_window")
        XCTAssertEqual(dict["windowId"] as? String, "w-park")
        XCTAssertNotNil(dict["messageId"], "carries an idempotency token like close_window")
        let restored = try XCTUnwrap(MessageCoder.decode(MinimizeWindowMessage.self, from: data))
        XCTAssertEqual(restored.windowId, "w-park")
        XCTAssertEqual(restored.messageId, msg.messageId)
    }

    func testSetPinMessageRoundTrips() throws {
        let data = try XCTUnwrap(MessageCoder.encode(SetPinMessage(windowId: "w1", pinned: true)))
        let restored = try XCTUnwrap(MessageCoder.decode(SetPinMessage.self, from: data))
        XCTAssertEqual(restored.type, "set_pin")
        XCTAssertEqual(restored.windowId, "w1")
        XCTAssertTrue(restored.pinned)
    }

    /// Unpin is a distinct instruction, not the absence of one — the phone
    /// sends the state it wants, so a stale broadcast cannot turn an unpin into
    /// a no-op.
    func testSetPinMessageCarriesUnpin() throws {
        let data = try XCTUnwrap(MessageCoder.encode(SetPinMessage(windowId: "w1", pinned: false)))
        let restored = try XCTUnwrap(MessageCoder.decode(SetPinMessage.self, from: data))
        XCTAssertFalse(restored.pinned)
    }

    // MARK: - Cross-platform JSON key compatibility

    func testSortedKeysEncoding() throws {
        // MessageCoder uses .sortedKeys — verify keys are alphabetically ordered
        let msg = SendTextMessage(windowId: "w1", text: "test")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let jsonString = String(data: data, encoding: .utf8)!

        // With sorted keys, "pressReturn" comes before "text", "text" before "type", etc.
        let pressReturnIndex = jsonString.range(of: "pressReturn")!.lowerBound
        let textIndex = jsonString.range(of: "\"text\"")!.lowerBound
        let typeIndex = jsonString.range(of: "\"type\"")!.lowerBound

        XCTAssertTrue(pressReturnIndex < textIndex)
        XCTAssertTrue(textIndex < typeIndex)
    }

    // MARK: - Attach-existing-iTerm flow

    func testScanITermWindowsMessageEncoding() throws {
        let msg = ScanITermWindowsMessage()
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "scan_iterm_windows")
    }

    func testAttachITermWindowMessageEncoding() throws {
        let msg = AttachITermWindowMessage(windowNumber: 4271, sessionId: "ABC-DEF")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "attach_iterm_window")
        XCTAssertEqual(dict["windowNumber"] as? Int, 4271)
        XCTAssertEqual(dict["sessionId"] as? String, "ABC-DEF")
    }

    func testITermWindowListMessageRoundTrip() throws {
        let infos = [
            ITermWindowInfo(windowNumber: 1, title: "claude", sessionId: "A",
                            cwd: "/Users/dev/proj", isAlreadyTracked: false, isMiniaturized: false),
            ITermWindowInfo(windowNumber: 2, title: "zsh", sessionId: "B",
                            cwd: "/tmp", isAlreadyTracked: true, isMiniaturized: true),
        ]
        let data = try XCTUnwrap(MessageCoder.encode(ITermWindowListMessage(windows: infos)))
        let decoded = try XCTUnwrap(MessageCoder.decode(ITermWindowListMessage.self, from: data))
        XCTAssertEqual(decoded.type, "iterm_window_list")
        XCTAssertEqual(decoded.windows, infos)
    }

    // MARK: - Push Notifications

    func testRegisterPushDeviceMessageEncoding() throws {
        let msg = RegisterPushDeviceMessage(deviceToken: "ABCD1234", environment: "development")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "register_push_device")
        XCTAssertEqual(dict["deviceToken"] as? String, "ABCD1234")
        XCTAssertEqual(dict["environment"] as? String, "development")
    }

    /// 2026-12-08: the Mac sent every push under its own configured bundle id,
    /// so a phone built under another one had each push rejected
    /// `DeviceTokenNotForTopic`. The phone now says which app owns the token.
    func testRegisterPushDeviceMessageCarriesTheBundleId() throws {
        let msg = RegisterPushDeviceMessage(deviceToken: "ABCD1234", environment: "development",
                                            bundleId: "com.example.fork")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        XCTAssertEqual(try jsonDict(from: data)["bundleId"] as? String, "com.example.fork")
        XCTAssertEqual(MessageCoder.decode(RegisterPushDeviceMessage.self, from: data)?.bundleId,
                       "com.example.fork")
    }

    /// Both directions of an old peer: an old phone's message has no
    /// `bundleId` and must still decode; a message without one must not put
    /// the key on the wire.
    func testRegisterPushDeviceMessageWithoutABundleIdIsTheOldShape() throws {
        let old = Data(#"{"type":"register_push_device","deviceToken":"ABCD1234","environment":"production"}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(RegisterPushDeviceMessage.self, from: old))
        XCTAssertEqual(decoded.deviceToken, "ABCD1234")
        XCTAssertNil(decoded.bundleId)

        let data = try XCTUnwrap(MessageCoder.encode(
            RegisterPushDeviceMessage(deviceToken: "ABCD1234", environment: "production")))
        XCTAssertNil(try jsonDict(from: data)["bundleId"])
    }

    func testPushPreferencesMessageRoundTrip() throws {
        let msg = PushPreferencesMessage(
            deviceToken: "TKN",
            paused: true,
            quietHoursStart: 22,
            quietHoursEnd: 7,
            sound: false,
            foregroundBanner: true
        )
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(PushPreferencesMessage.self, from: data))
        XCTAssertEqual(decoded.type, "push_preferences")
        XCTAssertEqual(decoded.paused, true)
        XCTAssertEqual(decoded.quietHoursStart, 22)
        XCTAssertEqual(decoded.quietHoursEnd, 7)
        XCTAssertEqual(decoded.sound, false)
        XCTAssertEqual(decoded.foregroundBanner, true)
    }

    func testPushPreferencesMessageEncodesNilQuietHoursAsAbsentOrNull() throws {
        let msg = PushPreferencesMessage(
            deviceToken: "TKN",
            paused: false,
            quietHoursStart: nil,
            quietHoursEnd: nil,
            sound: true,
            foregroundBanner: false
        )
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(PushPreferencesMessage.self, from: data))
        XCTAssertNil(decoded.quietHoursStart)
        XCTAssertNil(decoded.quietHoursEnd)
    }

    /// The phone sets its TZ alongside quiet hours so the Mac can evaluate
    /// "10 PM" in the phone's clock, not the Mac's — matters when the two
    /// aren't co-located. Older iOS clients omit the field, and we verify
    func testPushPreferencesMessageCarriesShowPromptText() throws {
        let msg = PushPreferencesMessage(deviceToken: "TKN", paused: false, quietHoursStart: nil, quietHoursEnd: nil,
                                         sound: true, foregroundBanner: false, showPromptText: true)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        XCTAssertEqual(try jsonDict(from: data)["showPromptText"] as? Bool, true)
        let legacy = #"{"type":"push_preferences","deviceToken":"TKN","paused":false,"sound":true,"foregroundBanner":false}"#
        let decoded = try XCTUnwrap(MessageCoder.decode(PushPreferencesMessage.self, from: Data(legacy.utf8)))
        XCTAssertNil(decoded.showPromptText, "an older phone leaves it unset; the desktop treats that as off")
    }

    /// it round-trips both ways.
    func testPushPreferencesMessageCarriesTimeZone() throws {
        let msg = PushPreferencesMessage(
            deviceToken: "TKN",
            paused: false,
            quietHoursStart: 22,
            quietHoursEnd: 7,
            sound: true,
            foregroundBanner: false,
            bannerEnabled: true,
            timeZone: "America/Phoenix"
        )
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(PushPreferencesMessage.self, from: data))
        XCTAssertEqual(decoded.timeZone, "America/Phoenix")

        let legacy = PushPreferencesMessage(
            deviceToken: "TKN",
            paused: false,
            quietHoursStart: nil,
            quietHoursEnd: nil,
            sound: true,
            foregroundBanner: false
        )
        let legacyData = try XCTUnwrap(MessageCoder.encode(legacy))
        let legacyDecoded = try XCTUnwrap(MessageCoder.decode(PushPreferencesMessage.self, from: legacyData))
        XCTAssertNil(legacyDecoded.timeZone)
    }

    // MARK: - Helpers

    // MARK: - Mac permissions / settings-pane messages

    func testMacPermissionsEncoding() throws {
        let msg = MacPermissionsMessage(accessibility: true, appleEvents: false, screenRecording: true)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "mac_permissions")
        XCTAssertEqual(dict["accessibility"] as? Bool, true)
        XCTAssertEqual(dict["appleEvents"] as? Bool, false)
        XCTAssertEqual(dict["screenRecording"] as? Bool, true)
    }

    func testMacPermissionsRoundTrip() throws {
        let msg = MacPermissionsMessage(accessibility: false, appleEvents: true, screenRecording: false)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(MacPermissionsMessage.self, from: data))
        XCTAssertEqual(decoded, msg)
        XCTAssertNil(decoded.pushConfigured)
        XCTAssertNil(decoded.pushProblem, "a desktop without the field never raises a false alarm")
    }

    func testMacPermissionsPushStatusRoundTripsAndNamesWhatIsMissing() throws {
        let msg = MacPermissionsMessage(accessibility: true, appleEvents: true, screenRecording: true,
                                        pushConfigured: false, pushMissing: ["Key ID", "Team ID"])
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["pushConfigured"] as? Bool, false)
        XCTAssertEqual(dict["pushMissing"] as? [String], ["Key ID", "Team ID"])
        let decoded = try XCTUnwrap(MessageCoder.decode(MacPermissionsMessage.self, from: data))
        XCTAssertEqual(decoded, msg)
        XCTAssertEqual(decoded.pushProblem, "Mac is missing Key ID, Team ID")

        let configured = MacPermissionsMessage(accessibility: true, appleEvents: true, screenRecording: true,
                                               pushConfigured: true, pushMissing: [])
        XCTAssertNil(configured.pushProblem)
        let bare = MacPermissionsMessage(accessibility: true, appleEvents: true, screenRecording: true,
                                         pushConfigured: false)
        XCTAssertEqual(bare.pushProblem, "Push is not set up on the Mac")
    }

    func testMacPermissionsLegacyPayloadDecodesWithoutPushFields() throws {
        let json = #"{"type":"mac_permissions","accessibility":true,"appleEvents":true,"screenRecording":true}"#
        let decoded = try XCTUnwrap(MessageCoder.decode(MacPermissionsMessage.self, from: Data(json.utf8)))
        XCTAssertNil(decoded.pushConfigured)
        XCTAssertNil(decoded.pushMissing)
    }

    func testOpenMacSettingsPaneEncoding() throws {
        for pane in MacSettingsPane.allCases {
            let msg = OpenMacSettingsPaneMessage(pane: pane)
            let data = try XCTUnwrap(MessageCoder.encode(msg))
            let dict = try jsonDict(from: data)

            XCTAssertEqual(dict["type"] as? String, "open_mac_settings_pane")
            XCTAssertEqual(dict["pane"] as? String, pane.rawValue)
        }
    }

    func testOpenMacSettingsPaneRoundTrip() throws {
        let msg = OpenMacSettingsPaneMessage(pane: .accessibility)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(OpenMacSettingsPaneMessage.self, from: data))
        XCTAssertEqual(decoded.pane, .accessibility)
    }

    func testMacSettingsPaneSystemSettingsURLs() {
        XCTAssertEqual(
            MacSettingsPane.accessibility.systemSettingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
        XCTAssertEqual(
            MacSettingsPane.automation.systemSettingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        )
        XCTAssertEqual(
            MacSettingsPane.screenRecording.systemSettingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )

        for pane in MacSettingsPane.allCases {
            XCTAssertNotNil(pane.systemSettingsURL)
        }
    }

    private func jsonDict(from data: Data) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    // MARK: - Whisper PTT Messages

    func testAudioChunkMessageRoundTrip() throws {
        let sessionId = UUID()
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let original = AudioChunkMessage(
            sessionId: sessionId, seq: 7, pcmBase64: pcm.base64EncodedString(), isFinal: false
        )
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "audio_chunk")
        XCTAssertEqual(dict["sessionId"] as? String, sessionId.uuidString)
        XCTAssertEqual(dict["seq"] as? Int, 7)
        XCTAssertEqual(dict["isFinal"] as? Bool, false)

        let decoded = try XCTUnwrap(MessageCoder.decode(AudioChunkMessage.self, from: data))
        XCTAssertEqual(decoded.sessionId, sessionId)
        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(Data(base64Encoded: decoded.pcmBase64), pcm)
        XCTAssertEqual(decoded.isFinal, false)
    }

    func testAudioChunkMessageFinalMarker() throws {
        let msg = AudioChunkMessage(sessionId: UUID(), seq: 99, pcmBase64: "", isFinal: true)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(AudioChunkMessage.self, from: data))
        XCTAssertTrue(decoded.isFinal)
        XCTAssertEqual(decoded.pcmBase64, "")
    }

    func testTranscriptResultMessageRoundTrip() throws {
        let sessionId = UUID()
        let original = TranscriptResultMessage(sessionId: sessionId, text: "hello SwiftUI", error: nil)
        let data = try XCTUnwrap(MessageCoder.encode(original))
        let decoded = try XCTUnwrap(MessageCoder.decode(TranscriptResultMessage.self, from: data))
        XCTAssertEqual(decoded.sessionId, sessionId)
        XCTAssertEqual(decoded.text, "hello SwiftUI")
        XCTAssertNil(decoded.error)
    }

    func testTranscriptResultMessageErrorPath() throws {
        let msg = TranscriptResultMessage(sessionId: UUID(), text: "", error: "whisperkit load failed")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(TranscriptResultMessage.self, from: data))
        XCTAssertEqual(decoded.text, "")
        XCTAssertEqual(decoded.error, "whisperkit load failed")
    }

    func testWhisperStatusMessageReadyRoundTrip() throws {
        let msg = WhisperStatusMessage(state: .ready)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(WhisperStatusMessage.self, from: data))
        XCTAssertEqual(decoded.state, .ready)
    }

    func testWhisperStatusMessageDownloadingRoundTrip() throws {
        let msg = WhisperStatusMessage(state: .downloading(progress: 0.42))
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(WhisperStatusMessage.self, from: data))
        if case .downloading(let p) = decoded.state {
            XCTAssertEqual(p, 0.42, accuracy: 0.001)
        } else {
            XCTFail("expected .downloading")
        }
    }

    func testWhisperStatusMessageFailedRoundTrip() throws {
        let msg = WhisperStatusMessage(state: .failed(message: "no network"))
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(WhisperStatusMessage.self, from: data))
        if case .failed(let m) = decoded.state {
            XCTAssertEqual(m, "no network")
        } else {
            XCTFail("expected .failed")
        }
    }

    // MARK: - Heartbeat (GH #19)

    func testHeartbeatMessageEncoding() throws {
        let msg = HeartbeatMessage(seq: 42, ts: 1_700_000_000.5)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "heartbeat")
        XCTAssertEqual(dict["seq"] as? Int, 42)
        XCTAssertEqual(dict["ts"] as? Double, 1_700_000_000.5)
    }

    func testHeartbeatMessageRoundTrip() throws {
        let msg = HeartbeatMessage(seq: 7, ts: 1_700_123_456.789)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(HeartbeatMessage.self, from: data))
        XCTAssertEqual(decoded.type, "heartbeat")
        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(decoded.ts, 1_700_123_456.789, accuracy: 0.001)
    }

    func testHeartbeatAckMessageEncoding() throws {
        let msg = HeartbeatAckMessage(seq: 42)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)

        XCTAssertEqual(dict["type"] as? String, "heartbeat_ack")
        XCTAssertEqual(dict["seq"] as? Int, 42)
    }

    func testHeartbeatAckMessageRoundTrip() throws {
        let msg = HeartbeatAckMessage(seq: 99)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let decoded = try XCTUnwrap(MessageCoder.decode(HeartbeatAckMessage.self, from: data))
        XCTAssertEqual(decoded.type, "heartbeat_ack")
        XCTAssertEqual(decoded.seq, 99)
    }

    // MARK: - QA Mode

    func testSetQAPairRoundTrip() {
        let msg = SetQAPairMessage(targetId: "com.apple.iphonesimulator.42",
                                   terminalId: "com.googlecode.iterm2.117")
        let data = try! MessageCoder.encoder.encode(msg)
        let decoded = try! MessageCoder.decoder.decode(SetQAPairMessage.self, from: data)
        XCTAssertEqual(decoded.type, "set_qa_pair")
        XCTAssertEqual(decoded.targetId, "com.apple.iphonesimulator.42")
        XCTAssertEqual(decoded.terminalId, "com.googlecode.iterm2.117")
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"target_id\""), "Wire key must be snake_case: \(json)")
        XCTAssertTrue(json.contains("\"terminal_id\""), "Wire key must be snake_case: \(json)")
    }

    func testClearQAPairRoundTrip() {
        let msg = ClearQAPairMessage()
        let data = try! MessageCoder.encoder.encode(msg)
        let decoded = try! MessageCoder.decoder.decode(ClearQAPairMessage.self, from: data)
        XCTAssertEqual(decoded.type, "clear_qa_pair")
    }

    func testQAPairLostRoundTrip() {
        let msg = QAPairLostMessage(missingId: "com.apple.iphonesimulator.42",
                                    reason: QAPairLostMessage.Reason.windowClosed)
        let data = try! MessageCoder.encoder.encode(msg)
        let decoded = try! MessageCoder.decoder.decode(QAPairLostMessage.self, from: data)
        XCTAssertEqual(decoded.type, "qa_pair_lost")
        XCTAssertEqual(decoded.missingId, "com.apple.iphonesimulator.42")
        XCTAssertEqual(decoded.reason, QAPairLostMessage.Reason.windowClosed)
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"missing_id\""), "Wire key must be snake_case: \(json)")
    }

    func testWindowStateTargetKindEncodes() {
        let w = WindowState(
            id: "1", name: "iPhone 17 Pro Max", app: "Simulator",
            enabled: true,
            frame: WindowFrame(x: 0, y: 0, width: 0.5, height: 0.5),
            state: "neutral", color: "#3a4a6b", targetKind: "simulator"
        )
        let data = try! MessageCoder.encoder.encode(w)
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"targetKind\":\"simulator\""), json)
    }

    func testWindowStateTargetKindDecodesNilWhenMissing() {
        // Older Mac builds don't include the field. Phone must decode cleanly.
        let json = """
        {"id":"1","name":"iTerm","app":"iTerm2","enabled":false,
         "frame":{"x":0,"y":0,"width":1,"height":1},
         "state":"neutral","color":"#fff","isThinking":false}
        """
        let data = Data(json.utf8)
        let decoded = try! MessageCoder.decoder.decode(WindowState.self, from: data)
        XCTAssertNil(decoded.targetKind)
    }

    func testWindowStateTargetKindDecodesValueWhenPresent() {
        let json = """
        {"id":"1","name":"Sim","app":"Simulator","enabled":false,
         "frame":{"x":0,"y":0,"width":1,"height":1},
         "state":"neutral","color":"#fff","isThinking":false,
         "targetKind":"simulator"}
        """
        let data = Data(json.utf8)
        let decoded = try! MessageCoder.decoder.decode(WindowState.self, from: data)
        XCTAssertEqual(decoded.targetKind, "simulator")
    }

    // MARK: - SpaceActivity

    private func spaceWindow(_ id: String, spaceID: String?) -> WindowState {
        WindowState(id: id, name: id, app: "Test", enabled: true,
                    frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
                    state: "idle", color: "#000000", spaceID: spaceID)
    }

    private func space(_ id: String, current: Bool = false) -> SpaceState {
        SpaceState(id: id, name: id, isCurrent: current)
    }

    func testActiveSpacesDropsDesktopsWithNoWindows() {
        let spaces = [space("space-1", current: true), space("space-3")]
        let windows = [spaceWindow("a", spaceID: "space-1"),
                       spaceWindow("b", spaceID: "space-1")]
        XCTAssertEqual(SpaceActivity.active(spaces: spaces, windows: windows).map(\.id),
                       ["space-1"])
    }

    func testActiveSpacesKeepsEveryDesktopThatHasAWindow() {
        let spaces = [space("space-1", current: true), space("space-3")]
        let windows = [spaceWindow("a", spaceID: "space-1"),
                       spaceWindow("b", spaceID: "space-3")]
        XCTAssertEqual(SpaceActivity.active(spaces: spaces, windows: windows).map(\.id),
                       ["space-1", "space-3"])
    }

    func testActiveSpacesPreservesTheMacsSpaceOrder() {
        let spaces = [space("space-1"), space("space-3"), space("space-7")]
        let windows = [spaceWindow("a", spaceID: "space-7"),
                       spaceWindow("b", spaceID: "space-1")]
        XCTAssertEqual(SpaceActivity.active(spaces: spaces, windows: windows).map(\.id),
                       ["space-1", "space-7"])
    }

    func testActiveSpacesIgnoresWindowsWithNoSpaceMetadata() {
        let spaces = [space("space-1"), space("space-3")]
        let windows = [spaceWindow("a", spaceID: nil)]
        XCTAssertTrue(SpaceActivity.active(spaces: spaces, windows: windows).isEmpty)
    }

    func testResolvedSelectionKeepsAPickThatStillHasActivity() {
        let active = [space("space-1"), space("space-3")]
        XCTAssertEqual(SpaceActivity.resolvedSelection("space-3", activeSpaces: active),
                       "space-3")
    }

    func testResolvedSelectionFallsBackToAllWhenThePickedDesktopWentQuiet() {
        let active = [space("space-1")]
        XCTAssertNil(SpaceActivity.resolvedSelection("space-3", activeSpaces: active))
    }

    func testResolvedSelectionLeavesAllDesktopsAlone() {
        let active = [space("space-1"), space("space-3")]
        XCTAssertNil(SpaceActivity.resolvedSelection(nil, activeSpaces: active))
    }

    // MARK: - SpaceActivity: a selection surviving a new snapshot

    /// "All Windows" has to STICK. The phone used to re-arm the filter to the
    /// current bucket on every layout update that carried spaces, so choosing
    /// All Windows reverted to On Screen within one broadcast and the filter
    /// could not be turned off at all.
    func testAllWindowsSurvivesAnUpdate() {
        let incoming = [space("space-current", current: true), space("space-other")]
        XCTAssertNil(SpaceActivity.selectionSurvivingUpdate(nil, incoming: incoming))
    }

    /// A new snapshot must never invent a filter the user did not ask for,
    /// even when it names a current bucket.
    func testAnUpdateNeverInventsASelection() {
        let incoming = [space("space-current", current: true)]
        XCTAssertNil(SpaceActivity.selectionSurvivingUpdate(nil, incoming: incoming))
    }

    func testAPickSurvivesAnUpdateThatStillOffersIt() {
        let incoming = [space("space-current", current: true), space("space-other")]
        XCTAssertEqual(SpaceActivity.selectionSurvivingUpdate("space-other", incoming: incoming),
                       "space-other")
    }

    /// The bucket emptied out, so the pick has nowhere to point — fall back to
    /// All Windows rather than stranding the grid on a filter with no chip.
    func testAPickVanishesWhenItsBucketIsGone() {
        let incoming = [space("space-current", current: true)]
        XCTAssertNil(SpaceActivity.selectionSurvivingUpdate("space-other", incoming: incoming))
    }

    // MARK: - SpaceActivity: the collapsed chip

    /// Collapsed, the chip is the row's ONLY evidence of what the grid is
    /// showing. If it read "All Windows" while a filter was active, it would
    /// quietly lie about why windows are missing from the grid below it.
    func testCollapsedTitleNamesThePinnedDesktop() {
        let active = [space("space-1"), space("space-3")]
        XCTAssertEqual(
            SpaceActivity.collapsedTitle(activeSpaces: active, effectiveSpaceID: "space-3"),
            "space-3")
    }

    func testCollapsedTitleReadsAllWindowsWhenTheFilterIsOff() {
        let active = [space("space-1"), space("space-3")]
        XCTAssertEqual(
            SpaceActivity.collapsedTitle(activeSpaces: active, effectiveSpaceID: nil),
            "All Windows")
    }

    /// Belt and braces with `resolvedSelection`: even handed an id that is no
    /// longer active, the collapsed chip must not name a bucket the grid is
    /// not filtered to.
    func testCollapsedTitleFallsBackWhenTheIdIsNoLongerActive() {
        let active = [space("space-1")]
        XCTAssertEqual(
            SpaceActivity.collapsedTitle(activeSpaces: active, effectiveSpaceID: "space-3"),
            "All Windows")
    }

    /// The badge must match the number of cards rendered below it — a count
    /// that disagrees with the grid is worse than no count.
    func testCollapsedCountCountsOnlyThePinnedDesktopsWindows() {
        let windows = [spaceWindow("a", spaceID: "space-1"),
                       spaceWindow("b", spaceID: "space-3"),
                       spaceWindow("c", spaceID: "space-3")]
        XCTAssertEqual(
            SpaceActivity.collapsedCount(windows: windows, effectiveSpaceID: "space-3"), 2)
    }

    func testCollapsedCountCountsEveryWindowWhenTheFilterIsOff() {
        let windows = [spaceWindow("a", spaceID: "space-1"),
                       spaceWindow("b", spaceID: nil)]
        XCTAssertEqual(
            SpaceActivity.collapsedCount(windows: windows, effectiveSpaceID: nil), 2)
    }

    /// A window the Mac could not place on a Space counts toward no desktop,
    /// matching `active(spaces:windows:)`.
    func testCollapsedCountIgnoresWindowsWithNoSpaceMetadata() {
        let windows = [spaceWindow("a", spaceID: nil)]
        XCTAssertEqual(
            SpaceActivity.collapsedCount(windows: windows, effectiveSpaceID: "space-1"), 0)
    }

    // MARK: - PreferencesSnapshot: dictation auto-send

    func testPreferencesSnapshotRoundTripsDictationAutoSend() throws {
        let snapshot = PreferencesSnapshot(dictationAutoSend: true)
        let data = try MessageCoder.encoder.encode(snapshot)
        let decoded = try MessageCoder.decoder.decode(PreferencesSnapshot.self, from: data)
        XCTAssertEqual(decoded.dictationAutoSend, true)
    }

    /// A Mac that predates the setting simply omits the key; the phone must
    /// read that as "no opinion" and keep its own value rather than being
    /// reset to off on every restore.
    func testPreferencesSnapshotDecodesAbsentDictationAutoSendAsNil() throws {
        let json = "{\"ttsEnabled\":true}"
        let decoded = try MessageCoder.decoder.decode(PreferencesSnapshot.self,
                                                      from: Data(json.utf8))
        XCTAssertNil(decoded.dictationAutoSend)
        XCTAssertEqual(decoded.ttsEnabled, true)
    }

    func testPreferencesSnapshotCarriesDictationAutoSendWhenOff() throws {
        let snapshot = PreferencesSnapshot(dictationAutoSend: false)
        let data = try MessageCoder.encoder.encode(snapshot)
        let decoded = try MessageCoder.decoder.decode(PreferencesSnapshot.self, from: data)
        XCTAssertEqual(decoded.dictationAutoSend, false)
    }

    // GH #38: the phone's terminal text size rides the prefs backup.
    func testTerminalTextSizeRidesThePreferencesSnapshot() throws {
        let blob = try JSONEncoder().encode(PreferencesSnapshot(terminalTextSize: 13.5))
        let back = try JSONDecoder().decode(PreferencesSnapshot.self, from: blob)
        XCTAssertEqual(back.terminalTextSize, 13.5)
        // A backup written before the field existed still decodes, as nil,
        // so a restore leaves the phone's current size alone.
        let old = try JSONDecoder().decode(PreferencesSnapshot.self, from: Data(#"{"ttsEnabled":true}"#.utf8))
        XCTAssertNil(old.terminalTextSize)
    }

    // Keyboard button colors ride the prefs backup.
    func testPreferenceRestoreMessageNamesItsDevice() throws {
        let msg = PreferenceRestoreMessage(deviceID: "DEV-1", preferences: PreferencesSnapshot())
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let dict = try jsonDict(from: data)
        XCTAssertEqual(dict["type"] as? String, "preferences_restore")
        XCTAssertEqual(dict["deviceID"] as? String, "DEV-1")

        let back = try MessageCoder.decoder.decode(PreferenceRestoreMessage.self, from: data)
        XCTAssertEqual(back.deviceID, "DEV-1")
    }

    func testPreferenceRestoreMessageFromAnOlderMacHasNoDevice() throws {
        // A Mac from before the field sends none; the phone must still decode it.
        let old = try MessageCoder.decoder.decode(
            PreferenceRestoreMessage.self,
            from: Data(#"{"type":"preferences_restore","preferences":{"ttsEnabled":true}}"#.utf8))
        XCTAssertNil(old.deviceID)
        XCTAssertEqual(old.preferences.ttsEnabled, true)

        let legacyInit = PreferenceRestoreMessage(preferences: PreferencesSnapshot())
        XCTAssertNil(legacyInit.deviceID)
    }

    func testQuickSlotColorsRideThePreferencesSnapshot() throws {
        let json = ##"{"b:esc":"#4A90D9"}"##
        let blob = try JSONEncoder().encode(PreferencesSnapshot(quickSlotColorsJSON: json))
        let back = try JSONDecoder().decode(PreferencesSnapshot.self, from: blob)
        XCTAssertEqual(back.quickSlotColorsJSON, json)
        let old = try JSONDecoder().decode(PreferencesSnapshot.self, from: Data(#"{"ttsEnabled":true}"#.utf8))
        XCTAssertNil(old.quickSlotColorsJSON)
    }
}

/// US-115 / US-116: the additive broadcast fields. Each one is optional on
/// the wire, absent when nil, and JSON from before it existed still decodes.
final class BroadcastWireFieldsTests: XCTestCase {

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func test_errorWithoutMessageIdIsUnchangedOnTheWire() throws {
        let data = try XCTUnwrap(MessageCoder.encode(ErrorMessage(reason: "boom")))
        let dict = try json(data)
        XCTAssertEqual(dict["type"] as? String, "error")
        XCTAssertEqual(dict["reason"] as? String, "boom")
        XCTAssertNil(dict["messageId"], "nil must be absent, not null")
        let decoded = try XCTUnwrap(MessageCoder.decode(ErrorMessage.self, from: data))
        XCTAssertNil(decoded.messageId)
    }

    func test_errorWithMessageIdRoundTrips() throws {
        let id = UUID()
        let data = try XCTUnwrap(MessageCoder.encode(ErrorMessage(reason: "Text send failed: x", messageId: id)))
        XCTAssertEqual(try json(data)["messageId"] as? String, id.uuidString)
        let decoded = try XCTUnwrap(MessageCoder.decode(ErrorMessage.self, from: data))
        XCTAssertEqual(decoded.messageId, id)
        XCTAssertEqual(decoded.reason, "Text send failed: x")
    }

    func test_oldErrorJsonDecodes() throws {
        let data = Data(#"{"type":"error","reason":"Window no longer exists"}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(ErrorMessage.self, from: data))
        XCTAssertEqual(decoded.reason, "Window no longer exists")
        XCTAssertNil(decoded.messageId)
    }

    func test_sendTextRaiseWindowIsAbsentUnlessSet() throws {
        let plain = try XCTUnwrap(MessageCoder.encode(SendTextMessage(windowId: "w", text: "t")))
        XCTAssertNil(try json(plain)["raiseWindow"])
        XCTAssertNil(try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: plain)).raiseWindow)

        let quiet = try XCTUnwrap(MessageCoder.encode(SendTextMessage(windowId: "w", text: "t", raiseWindow: false)))
        XCTAssertEqual(try json(quiet)["raiseWindow"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: quiet)).raiseWindow, false)
    }

    func test_pastePromptRaiseWindowIsAbsentUnlessSet() throws {
        let plain = try XCTUnwrap(MessageCoder.encode(PastePromptMessage(id: "p", windowId: "w")))
        XCTAssertNil(try json(plain)["raiseWindow"])
        XCTAssertNil(try XCTUnwrap(MessageCoder.decode(PastePromptMessage.self, from: plain)).raiseWindow)

        let quiet = try XCTUnwrap(MessageCoder.encode(PastePromptMessage(id: "p", windowId: "w", raiseWindow: false)))
        XCTAssertEqual(try json(quiet)["raiseWindow"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(MessageCoder.decode(PastePromptMessage.self, from: quiet)).raiseWindow, false)
    }

    func test_oldSendTextAndPastePromptJsonDecode() throws {
        let sendText = Data(#"{"type":"send_text","windowId":"w","text":"t","pressReturn":true}"#.utf8)
        let decodedSend = try XCTUnwrap(MessageCoder.decode(SendTextMessage.self, from: sendText))
        XCTAssertNil(decodedSend.raiseWindow)
        XCTAssertNil(decodedSend.messageId)

        let paste = Data(#"{"type":"paste_prompt","id":"p","windowId":"w","pressReturn":false}"#.utf8)
        let decodedPaste = try XCTUnwrap(MessageCoder.decode(PastePromptMessage.self, from: paste))
        XCTAssertNil(decodedPaste.raiseWindow)
        XCTAssertEqual(decodedPaste.id, "p")
    }

    // MARK: - VibeCut status (Q-85)

    func testVibeCutStatusRequestRoundTrip() throws {
        let data = try XCTUnwrap(MessageCoder.encode(VibeCutStatusRequestMessage()))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "vibecut_status_request")
        XCTAssertEqual(json.count, 1)
        XCTAssertEqual(MessageCoder.decode(VibeCutStatusRequestMessage.self, from: data)?.type,
                       "vibecut_status_request")
    }

    func testVibeCutStatusRoundTripWithEveryField() throws {
        let msg = VibeCutStatusMessage(freshness: .changed, lastSyncAt: 1_793_150_000.5,
                                       syncedCount: 49, error: nil)
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "vibecut_status")
        XCTAssertEqual(json["freshness"] as? String, "changed")
        let decoded = try XCTUnwrap(MessageCoder.decode(VibeCutStatusMessage.self, from: data))
        XCTAssertEqual(decoded, msg)
        XCTAssertEqual(decoded.wireFreshness, .changed)
        XCTAssertEqual(decoded.syncedCount, 49)
    }

    func testVibeCutStatusDecodesWithoutTheOptionals() throws {
        let data = Data(#"{"type":"vibecut_status","freshness":"never_synced"}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(VibeCutStatusMessage.self, from: data))
        XCTAssertEqual(decoded.wireFreshness, .neverSynced)
        XCTAssertNil(decoded.lastSyncAt)
        XCTAssertNil(decoded.syncedCount)
        XCTAssertNil(decoded.error)
    }

    func testVibeCutStatusFromANewerMacReadsUnknownNeverCurrent() throws {
        let data = Data(#"{"type":"vibecut_status","freshness":"stale"}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(VibeCutStatusMessage.self, from: data))
        XCTAssertEqual(decoded.wireFreshness, .unknown)
        XCTAssertNil(VibeCutFreshnessWire(rawValue: "stale"))
    }

    func testSyncVibeCutAckFromAnOlderMacHasNoFreshness() throws {
        let data = Data(#"{"type":"sync_vibecut_ack","messageId":"6BA7B810-9DAD-11D1-80B4-00C04FD430C8","syncedCount":3,"skippedCount":0}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(SyncVibeCutAckMessage.self, from: data))
        XCTAssertNil(decoded.freshness)
        XCTAssertEqual(decoded.syncedCount, 3)
    }

    func testSyncVibeCutAckCarriesFreshness() throws {
        let ack = SyncVibeCutAckMessage(messageId: UUID(), syncedCount: 3, skippedCount: 0,
                                        freshness: VibeCutFreshnessWire.current.rawValue)
        let data = try XCTUnwrap(MessageCoder.encode(ack))
        let decoded = try XCTUnwrap(MessageCoder.decode(SyncVibeCutAckMessage.self, from: data))
        XCTAssertEqual(decoded.freshness, "current")
    }

    // MARK: - Mac build (Q-86)

    func testMacBuildRoundTrip() throws {
        let stamp = BuildInfo.Stamp(short: "1.5.7", build: "1", commit: "0038c48",
                                    date: "2026-10-27 19:55", number: "1642")
        let msg = MacBuildMessage(stamp: stamp, deviceID: "17161F64-0000-4000-8000-000000000000")
        let data = try XCTUnwrap(MessageCoder.encode(msg))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "mac_build")
        XCTAssertEqual(json["number"] as? String, "1642")
        XCTAssertNil(json["display"], "the display string is rendered on the phone, never sent")
        let decoded = try XCTUnwrap(MessageCoder.decode(MacBuildMessage.self, from: data))
        XCTAssertEqual(decoded, msg)
        XCTAssertEqual(decoded.stamp, stamp)
    }

    func testMacBuildDecodesWithoutTheStampedFields() throws {
        let data = Data(#"{"type":"mac_build","short":"1.5.7","build":"1","deviceID":"abc"}"#.utf8)
        let decoded = try XCTUnwrap(MessageCoder.decode(MacBuildMessage.self, from: data))
        XCTAssertNil(decoded.commit)
        XCTAssertNil(decoded.number)
        XCTAssertNil(decoded.date)
        XCTAssertEqual(BuildInfo.shortDisplay(decoded.stamp), "1.5.7")
    }

    func testOneRendererNamesBothPeersBuilds() throws {
        let stamp = BuildInfo.Stamp(short: "1.5.7", build: "1", commit: "0038c48",
                                    date: "2026-10-27 19:55", number: "1642")
        let data = try XCTUnwrap(MessageCoder.encode(MacBuildMessage(stamp: stamp, deviceID: "abc")))
        let decoded = try XCTUnwrap(MessageCoder.decode(MacBuildMessage.self, from: data))
        XCTAssertEqual(BuildInfo.shortDisplay(decoded.stamp), BuildInfo.shortDisplay(stamp))
        XCTAssertEqual(BuildInfo.shortDisplay(decoded.stamp), "1.5.7 (1642) 0038c48")
    }
}
