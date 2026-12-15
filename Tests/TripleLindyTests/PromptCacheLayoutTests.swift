// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import TripleLindyCore
import XCTest

final class PromptCacheLayoutTests: XCTestCase {
    func testOnlyTailMessageContainsImageForGlitterSlot1Cache() {
        let frame = CapturedFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1280,
            height: 800,
            displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let history: [[String: Any]] = [
            ["role": "assistant", "content": "", "tool_calls": [["id": "c1", "type": "function", "function": ["name": "open_app", "arguments": "{\"name\":\"Safari\"}"]]]],
            ["role": "tool", "tool_call_id": "c1", "content": "Opened Safari"],
        ]
        let ctx = DesktopContext(
            frontmostApp: "Safari",
            windowTitle: "Start Page",
            elements: [UIElementHint(role: "TextField", title: "Search", normX: 500, normY: 60)]
        )

        let msgs = SystemPrompts.buildQ435bMessages(
            goal: "Open GitHub",
            textHistory: history,
            currentFrame: frame,
            desktopContext: ctx,
            assessment: ScreenAssessment(goalAchievedProb: 0.1, actionEffectProb: 0.9, blocker: "none", route: "act_fast"),
            stepNumber: 2
        )

        XCTAssertEqual(msgs.count, 5)
        XCTAssertEqual(msgs[0]["role"] as? String, "system")

        // Every message before the final tail message must remain pure text (no image_url parts)
        // so Glitter's `qwen4_chat.cpp` places Slot 1 right before the live screenshot!
        for idx in 0..<(msgs.count - 1) {
            XCTAssertNil(msgs[idx]["content"] as? [[String: Any]], "Message \(idx) must stay text-only for Slot 1 KV caching")
        }

        let tailParts = msgs.last?["content"] as? [[String: Any]]
        XCTAssertEqual(tailParts?.count, 2)
        XCTAssertEqual(tailParts?.first?["type"] as? String, "image_url")
    }

    func testParsedToolCallConversionCoversAllDesktopTools() {
        XCTAssertEqual(
            ParsedToolCall(id: "1", name: "click", argumentsJSON: #"{"x":512,"y":300,"button":"right","clicks":2,"label":"Icon"}"#).toComputerAction(),
            .click(x: 512, y: 300, button: "right", clicks: 2, label: "Icon")
        )
        XCTAssertEqual(
            ParsedToolCall(id: "2", name: "type_text", argumentsJSON: #"{"text":"hello","press_enter":true}"#).toComputerAction(),
            .typeText(text: "hello", pressEnter: true)
        )
        XCTAssertEqual(
            ParsedToolCall(id: "3", name: "hotkey", argumentsJSON: #"{"keys":["cmd","l"]}"#).toComputerAction(),
            .hotkey(keys: ["cmd", "l"])
        )
        XCTAssertEqual(
            ParsedToolCall(id: "4", name: "annotate", argumentsJSON: #"{"x":400,"y":200,"label":"Here","style":"arrow"}"#).toComputerAction(),
            .annotate(x: 400, y: 200, width: 70, height: 40, label: "Here", style: .arrow)
        )
        XCTAssertEqual(
            ParsedToolCall(id: "5", name: "done", argumentsJSON: #"{"text":"All set"}"#).toComputerAction(),
            .done(summary: "All set")
        )
    }

    func testSafetyPolicyLocalHardStops() {
        let safari = DesktopContext(frontmostApp: "Safari", windowTitle: "Inbox")
        let keychain = DesktopContext(frontmostApp: "SecurityAgent", windowTitle: "Touch ID")

        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .click(x: 500, y: 500, button: "left", clicks: 1, label: "OK"), context: keychain))
        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .click(x: 500, y: 500, button: "left", clicks: 1, label: "Verify you are human CAPTCHA"), context: safari))
        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .click(x: 500, y: 500, button: "left", clicks: 1, label: "Send"), context: safari))
        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .typeText(text: "rm -rf /tmp/foo", pressEnter: true), context: safari))
        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .hotkey(keys: ["cmd", "shift", "backspace"]), context: safari))
        XCTAssertNotNil(SafetyPolicy.localHardStopReason(for: .openURL(url: "file:///etc/passwd"), context: safari))

        XCTAssertNil(SafetyPolicy.localHardStopReason(for: .click(x: 500, y: 500, button: "left", clicks: 1, label: "Search"), context: safari))
        XCTAssertNil(SafetyPolicy.localHardStopReason(for: .openURL(url: "https://github.com/Enntity/glitter"), context: safari))
    }
}
