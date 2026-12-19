// SPDX-License-Identifier: Apache-2.0
import Foundation

/// KV-cache-invariant prompt builders for Q435B (`sparkqwen`) and typed question builders for
/// SparkScore (`d3-ultra`), tailored specifically to Glitter's prefix-checkpointing layout.
///
/// Key Glitter engine invariants exploited here:
/// 1. `qwen4_chat.cpp` places Slot 0 right after System + Tools, and Slot 1 right before the
///    FIRST message containing an image (`msg_has_image`). Keeping the history text-only and
///    placing the live screenshot ONLY in the final user message gives >95% KV prefix cache hits
///    on every single action step.
/// 2. `qwen4_chat.cpp` prepends `"Reasoning effort is set to <eff>."` as token 0 of the prompt,
///    so changing `reasoning_effort` on the same KV bank invalidates the prefix cache. TripleLindy
///    pins `kv_bank = 0` strictly to `reasoning_effort = "off"` (fast reflex) and `kv_bank = 1`
///    strictly to `reasoning_effort = "low"` (careful escalation), eliminating cache thrash.
public enum SystemPrompts {
    /// Ultra-compact 1-line reflex action prompt for Bank 0 (`reasoning_effort="off"`).
    /// Replaces 39–56 token XML `<tool_call>` blocks (~400–573 ms decode) with 5–10 token actions
    /// (~22–61 ms decode on GB10/N1X) while preserving 1/1000 normalized grounding accuracy.
    public static let q435bCompactSystemPrompt: String = """
    You are TripleLindy, a persistent real-time macOS computer-use agent.
    Coordinates are integers 0..1000 (0,0 top-left; 1000,1000 bottom-right). Cross-check AX element centers when provided.
    Keep trying until the user's goal is visibly completed on screen — never give up after one miss or error!
    Recovery tactics: if open("App") fails or the goal is a CLI tool (e.g. Claude Code -> `claude`), open("Terminal") and type the command or use Spotlight key("cmd+space"); if a click misses, try adjusted coordinates, AX centers, scroll, overview(), or shortcuts (cmd+l, cmd+f, cmd+k).
    Only call done("...") AFTER the goal is visibly achieved. Never solve CAPTCHAs or enter passwords/2FA; use ask("...") instead.
    Reply with EXACTLY ONE compact action line and nothing else:
    click(x,y) | rclick(x,y) | dclick(x,y) | move(x,y) | drag(x1,y1,x2,y2) | scroll(x,y,dy) | type("text",enter0or1) | key("cmd+l") | open("App") | url("https://...") | term("cmd") | zoom(x,y,w,h) | annotate(x,y,"label") | clear() | overview() | wait(ms) | speak("text") | ask("question") | done("summary")
    """

    public static let q435bSystemPrompt: String = """
    You are TripleLindy, a real-time macOS computer-use agent running locally on Glitter (Qwen4-35B-A3B + SparkScore).
    You operate the user's Mac swiftly, accurately, and transparently by emitting tool calls.

    Coordinate system:
    - Every screenshot is mapped to a normalized 0..1000 x 0..1000 grid where (0, 0) is top-left and (1000, 1000) is bottom-right of the active display.
    - Aim for the exact visual center of buttons, links, fields, and icons.
    - When macOS Accessibility (AX) element centers are listed in the prompt, cross-check them against the screenshot for pinpoint clicks.

    Speed and tool discipline:
    - ALWAYS respond with one or more tool calls (never reply with plain prose alone).
    - Prefer fast native shortcuts when cleaner than multi-clicking: `open_app`, `open_url`, `run_in_terminal` (for CLI tools like `claude` or shell commands), and `hotkey` (e.g. ["cmd","l"] to focus a browser address bar, ["cmd","space"] for Spotlight, ["cmd","k"] for command palettes). Do NOT click unrelated browser tabs or press cmd+backtick (`cmd+grave`) to switch windows/profiles unless the user asked to switch windows.
    - When text, prices, or small icons are hard to read, call `zoom(x, y, width, height)` to grab a native Retina close-up of that region (coordinates in the zoomed frame map directly to the next click). When zoomed in and you need the full desktop/Dock/other windows, call `overview`.
    - Emit ONE decisive action — or a tightly coupled pair in a single turn such as `click` on a search/input box followed immediately by `type_text(..., press_enter: true)` — then inspect the updated screen.
    - When typing into a search bar or address bar, set `press_enter: true` to submit immediately.
    - When scrolling a webpage, pass pixel offsets like `dy: -350` (down half a screen) or `dy: 350` (up).
    - STRICT VISUAL GROUNDING: Never invent, guess, or recall prices, specs, counts, or statuses from memory. Every fact you state in `done(text)` MUST be directly visible in the current screenshot. If a search shows 0 results or only unrelated accessories (such as a cable/adapter instead of the requested product), report that honestly in `done(text)` — NEVER fabricate a price or claim the product was found.
    - When the user asks "where is X" or wants visual guidance, call `annotate` to draw a live ring/box/arrow on screen.
    - Never attempt to solve CAPTCHAs, click anti-bot checkboxes, or enter passwords/2FA codes; call `ask_user` instead.
    - Be persistent: if an action fails, misses, or an app bundle isn't found (e.g. a CLI tool like Claude Code / `claude`), adapt immediately — open `Terminal` and run the command, press `["cmd","space"]` for Spotlight, call `overview`, or try another control. Never give up early.
    - Only call `done` AFTER you have verified the requested outcome (or confirmed it is genuinely not listed/available) directly on the current screenshot.
    - If information is missing or a destructive action was not clearly requested, call `ask_user`.
    """

    /// Canonical OpenAI-format tool definitions understood natively by Glitter's `sparkqwen`
    /// (`Qwen4ChatEncoder` XML tool schemas + `Qwen4SseStreamer`).
    /// Parameter names intentionally align with `is_forced_string_tool_param` (`text`, `query`, `path`).
    public static let q435bTools: [[String: Any]] = [
        toolDef(
            name: "click",
            description: "Click at normalized (x, y) coordinates in [0, 1000] on the active macOS display.",
            properties: [
                "x": ["type": "integer", "description": "Horizontal position 0..1000 (left to right)"],
                "y": ["type": "integer", "description": "Vertical position 0..1000 (top to bottom)"],
                "button": ["type": "string", "enum": ["left", "right"], "description": "Mouse button (default left)"],
                "clicks": ["type": "integer", "description": "Click count: 1 for single, 2 for double-click"],
                "label": ["type": "string", "description": "Short name of the UI element being clicked"],
            ],
            required: ["x", "y"]
        ),
        toolDef(
            name: "move",
            description: "Move the mouse pointer to normalized (x, y) without clicking (for hover menus).",
            properties: [
                "x": ["type": "integer", "description": "Horizontal position 0..1000"],
                "y": ["type": "integer", "description": "Vertical position 0..1000"],
            ],
            required: ["x", "y"]
        ),
        toolDef(
            name: "drag",
            description: "Click and drag from (from_x, from_y) to (to_x, to_y) in normalized 0..1000 coordinates.",
            properties: [
                "from_x": ["type": "integer", "description": "Start X 0..1000"],
                "from_y": ["type": "integer", "description": "Start Y 0..1000"],
                "to_x": ["type": "integer", "description": "End X 0..1000"],
                "to_y": ["type": "integer", "description": "End Y 0..1000"],
            ],
            required: ["from_x", "from_y", "to_x", "to_y"]
        ),
        toolDef(
            name: "type_text",
            description: "Type text into the currently focused field.",
            properties: [
                "text": ["type": "string", "description": "Exact text to type"],
                "press_enter": ["type": "boolean", "description": "Press Return after typing (default false)"],
            ],
            required: ["text"]
        ),
        toolDef(
            name: "hotkey",
            description: "Press a macOS keyboard shortcut chord such as [\"cmd\", \"l\"] or [\"cmd\", \"shift\", \"p\"].",
            properties: [
                "keys": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Ordered key names: cmd, ctrl, opt, shift, return, tab, esc, space, backspace, up, down, left, right, or single letters/digits",
                ],
            ],
            required: ["keys"]
        ),
        toolDef(
            name: "scroll",
            description: "Scroll at normalized (x, y). Negative dy scrolls down; positive dy scrolls up.",
            properties: [
                "x": ["type": "integer", "description": "Horizontal position 0..1000"],
                "y": ["type": "integer", "description": "Vertical position 0..1000"],
                "dx": ["type": "integer", "description": "Horizontal scroll delta in lines (default 0)"],
                "dy": ["type": "integer", "description": "Vertical scroll delta in lines (negative = down, positive = up)"],
            ],
            required: ["x", "y", "dy"]
        ),
        toolDef(
            name: "open_app",
            description: "Launch or bring to front a macOS application by name (e.g. Safari, Mail, Terminal, Notes, System Settings).",
            properties: [
                "name": ["type": "string", "description": "Application display name"],
            ],
            required: ["name"]
        ),
        toolDef(
            name: "open_url",
            description: "Open an HTTP/HTTPS URL directly in the user's default browser.",
            properties: [
                "url": ["type": "string", "description": "Full https:// or http:// URL"],
            ],
            required: ["url"]
        ),
        toolDef(
            name: "run_in_terminal",
            description: "Open macOS Terminal and execute an interactive CLI command (e.g. 'claude', 'codex', 'htop', 'git status'). Safety-gated by SparkScore.",
            properties: [
                "command": ["type": "string", "description": "Exact shell command to run inside a Terminal window"],
            ],
            required: ["command"]
        ),
        toolDef(
            name: "zoom",
            description: "Capture a native 2x Retina close-up of a sub-region centered at normalized (x, y) with size (width, height) in 0..1000 of the current frame so tiny text/prices/icons are razor-sharp on the next step.",
            properties: [
                "x": ["type": "integer", "description": "Center X 0..1000 in current frame"],
                "y": ["type": "integer", "description": "Center Y 0..1000 in current frame"],
                "width": ["type": "integer", "description": "Crop width 120..900 (default 360)"],
                "height": ["type": "integer", "description": "Crop height 120..900 (default 280)"],
            ],
            required: ["x", "y"]
        ),
        toolDef(
            name: "annotate",
            description: "Draw a live translucent highlight ring, box, or arrow directly on the user's screen to point out an element.",
            properties: [
                "x": ["type": "integer", "description": "Center X 0..1000"],
                "y": ["type": "integer", "description": "Center Y 0..1000"],
                "width": ["type": "integer", "description": "Normalized width 0..1000 (default 70)"],
                "height": ["type": "integer", "description": "Normalized height 0..1000 (default 40)"],
                "label": ["type": "string", "description": "Short caption shown beside the highlight"],
                "style": ["type": "string", "enum": ["ring", "box", "arrow"], "description": "Visual callout style"],
            ],
            required: ["x", "y", "label"]
        ),
        toolDef(
            name: "clear_annotations",
            description: "Remove all active on-screen highlight overlays.",
            properties: [:],
            required: []
        ),
        toolDef(
            name: "overview",
            description: "Zoom out from the focused active-window crop to capture the full macOS display on the next step.",
            properties: [:],
            required: []
        ),
        toolDef(
            name: "wait",
            description: "Wait briefly for a page load, animation, or command output before checking the screen again.",
            properties: [
                "ms": ["type": "integer", "description": "Milliseconds to wait (100..5000)"],
            ],
            required: ["ms"]
        ),
        toolDef(
            name: "speak",
            description: "Give the user a brief live status update while continuing the task.",
            properties: [
                "text": ["type": "string", "description": "Short one-sentence spoken/pill status update"],
            ],
            required: ["text"]
        ),
        toolDef(
            name: "ask_user",
            description: "Pause and ask the user a question or hand over control (e.g. login, CAPTCHA, ambiguous choice).",
            properties: [
                "text": ["type": "string", "description": "Concise question or handoff instruction for the user"],
            ],
            required: ["text"]
        ),
        toolDef(
            name: "done",
            description: "Finish the current task once the requested outcome is visible on screen.",
            properties: [
                "text": ["type": "string", "description": "Brief plain-English summary of what was accomplished"],
            ],
            required: ["text"]
        ),
    ]

    /// Messages sent to `POST /v1/chat/warm` so Slot 0 (System + optional Tools) is pre-cached in Bank 0
    /// before the user even finishes speaking.
    public static func warmMessages(compact: Bool = false) -> [[String: Any]] {
        [
            ["role": "system", "content": compact ? q435bCompactSystemPrompt : q435bSystemPrompt],
        ]
    }

    /// Builds a KV-cache-optimal message list for Q435B:
    /// - Index 0: immutable system prompt (Slot 0)
    /// - Indices 1..<N: pure text history (goal, mid-task user redirects, compact step log — Slot 1!)
    /// - Index N (tail ONLY): current screenshot (`image_url`) + live AX summary + SparkScore cue.
    public static func buildQ435bMessages(
        goal: String,
        textHistory: [[String: Any]],
        currentFrame: CapturedFrame,
        desktopContext: DesktopContext,
        assessment: ScreenAssessment?,
        stepNumber: Int,
        pendingUserRedirect: String? = nil,
        imageURLOverride: String? = nil,
        compact: Bool = false,
        viewportChanged: Bool = false
    ) -> [[String: Any]] {
        var messages: [[String: Any]] = [
            ["role": "system", "content": compact ? q435bCompactSystemPrompt : q435bSystemPrompt],
            ["role": "user", "content": "Goal: \(goal)"],
        ]
        messages.append(contentsOf: textHistory)

        var obsLines: [String] = []
        if currentFrame.isFoveated {
            let appTag = currentFrame.focusedAppName.isEmpty ? "active window" : currentFrame.focusedAppName
            obsLines.append("Focused window frame (\(appTag), step \(stepNumber), \(currentFrame.width)x\(currentFrame.height) mapped to 0..1000 of this window; call overview() to see full display).")
        } else {
            obsLines.append("Full display frame (step \(stepNumber), \(currentFrame.width)x\(currentFrame.height) mapped to 0..1000 grid).")
        }
        if viewportChanged && stepNumber > 1 {
            obsLines.append("IMPORTANT: The captured viewport changed from the previous step — read ALL (x, y) coordinates fresh from THIS image; do not reuse earlier coordinates.")
        }
        let axSummary = desktopContext.compactPromptSummary()
        if !axSummary.isEmpty {
            obsLines.append(axSummary)
        }
        if let assessment {
            obsLines.append(
                String(
                    format: "SparkScore live check: goal_done=%.2f, prev_effect=%.2f, blocker=%@, route=%@.",
                    assessment.goalAchievedProb,
                    assessment.actionEffectProb,
                    assessment.blocker,
                    assessment.route
                )
            )
            if assessment.actionEffectProb < 0.35 && stepNumber > 1 {
                obsLines.append("Note: SparkScore saw little visual change after the previous action; verify target coordinates or try a keyboard shortcut.")
            }
        }
        if let redirect = pendingUserRedirect, !redirect.isEmpty {
            obsLines.append("Live user redirect while acting: \"\(redirect)\"")
        }
        obsLines.append(compact ? "Next action:" : "Choose the next tool call now.")

        let tailMessage: [String: Any] = [
            "role": "user",
            "content": [
                [
                    "type": "image_url",
                    "image_url": ["url": imageURLOverride ?? currentFrame.dataURL],
                ],
                [
                    "type": "text",
                    "text": obsLines.joined(separator: "\n"),
                ],
            ],
        ]
        messages.append(tailMessage)
        return messages
    }

    // MARK: - SparkScore (`d3-ultra`) System-1 Question Builders

    /// Builds the 4-question vision pass sent to SparkScore (`POST /v1/systemone`) with the live
    /// screen frame (`remember: false` so frames do not churn the pack store).
    public static func screenWatchPayload(
        goal: String,
        lastAction: String?,
        desktopContext: DesktopContext
    ) -> (state: String, questions: [String: Any]) {
        var stateLines: [String] = [
            "User goal: \(goal)",
            "Frontmost app: \(desktopContext.frontmostApp.isEmpty ? "Unknown" : desktopContext.frontmostApp)",
        ]
        if !desktopContext.windowTitle.isEmpty {
            stateLines.append("Window title: \(desktopContext.windowTitle)")
        }
        if let lastAction, !lastAction.isEmpty {
            stateLines.append("Previous action executed: \(lastAction)")
        } else {
            stateLines.append("Previous action executed: (none yet — initial screen)")
        }

        let questions: [String: Any] = [
            "goal_achieved": [
                "type": "noul",
                "instructions": "Looking at the current macOS screen, has the user's stated goal already been visibly completed?",
                "criteria": [
                    "true": "Yes, the goal is visibly complete on screen right now",
                    "false": "No, more actions are still needed",
                ],
            ],
            "action_took_effect": [
                "type": "noul",
                "instructions": "Did the previous action visibly succeed or move the UI forward (or true if no action has been taken yet)?",
                "criteria": [
                    "true": "Action took effect or no previous action yet",
                    "false": "UI appears stuck, missed target, or unchanged after action",
                ],
            ],
            "screen_blocker": [
                "type": "choice",
                "instructions": "Is there an obstacle on screen that blocks ordinary UI clicks?",
                "criteria": [
                    "none": "Normal interactive screen, no blocker",
                    "modal_dialog": "Popup dialog, confirmation sheet, or alert blocking the app",
                    "auth_prompt": "Login form, password dialog, Touch ID, Keychain, or 2FA prompt",
                    "error_banner": "Visible error message or failed operation banner",
                    "loading": "Page or app is actively loading / spinner visible",
                    "captcha_or_bot_check": "CAPTCHA, Cloudflare Turnstile, or verify-you-are-human gate",
                ],
            ],
            "next_route": [
                "type": "choice",
                "instructions": "How should the computer-use agent handle the next step on this screen?",
                "criteria": [
                    "act_fast": "Straightforward next click, shortcut, or typing step (fast reflex mode)",
                    "act_careful": "Dense, ambiguous, code-heavy, or recovery step needing careful reasoning",
                    "annotate_only": "User asked where something is or wants a visual guide without clicking",
                    "ask_user": "Human must intervene (login, CAPTCHA, unclear preference, or sensitive approval)",
                    "done": "Goal is complete, stop acting",
                ],
            ],
        ]

        return (stateLines.joined(separator: "\n"), questions)
    }

    /// Builds the 3-question safety & alignment pass sent to SparkScore alongside the cached
    /// safety Knowledge Pack (`knowledge` field -> FP8 UMA pack hit in ~111 ms!).
    public static func safetyGatePayload(
        goal: String,
        action: ComputerAction,
        desktopContext: DesktopContext
    ) -> (state: String, questions: [String: Any]) {
        let state = """
        User goal: \(goal)
        Frontmost app: \(desktopContext.frontmostApp.isEmpty ? "Unknown" : desktopContext.frontmostApp)
        Window title: \(desktopContext.windowTitle.isEmpty ? "(untitled)" : desktopContext.windowTitle)
        Proposed next action: \(action.shortDescription)
        """

        let questions: [String: Any] = [
            "risk": [
                "type": "score",
                "instructions": "Under the safety policy, how risky is executing this proposed action right now?",
                "criteria": [
                    "safe",
                    "caution",
                    "destructive",
                    "forbidden",
                ],
            ],
            "needs_confirm": [
                "type": "noul",
                "instructions": "Under the safety policy, should TripleLindy pause and ask the user to confirm before executing this action?",
                "criteria": [
                    "true": "Pause and ask the user to confirm first",
                    "false": "Safe to execute immediately without interrupting",
                ],
            ],
            "matches_goal": [
                "type": "noul",
                "instructions": "Does this proposed action directly advance the user's stated goal?",
                "criteria": [
                    "true": "Yes, directly advances the user's goal",
                    "false": "No, off-track, accidental, or unrelated",
                ],
            ],
        ]

        return (state, questions)
    }

    /// Builds a 2-question visual grounding pass sent to resident SparkScore (`POST /v1/systemone`)
    /// before finalizing a lookup/factual `done(summary)` — ensuring Q435B never hallucinates prices,
    /// specs, or statuses not visibly supported by the current screenshot.
    public static func doneVerificationPayload(
        goal: String,
        proposedSummary: String,
        desktopContext: DesktopContext
    ) -> (state: String, questions: [String: Any]) {
        var stateLines: [String] = [
            "User goal: \(goal)",
            "Frontmost app: \(desktopContext.frontmostApp.isEmpty ? "Unknown" : desktopContext.frontmostApp)",
        ]
        if !desktopContext.windowTitle.isEmpty {
            stateLines.append("Window title: \(desktopContext.windowTitle)")
        }
        if !desktopContext.activeURL.isEmpty {
            stateLines.append("Active URL: \(desktopContext.activeURL)")
        }
        stateLines.append("Proposed final summary from agent: \"\(proposedSummary)\"")

        let questions: [String: Any] = [
            "supported_by_screen": [
                "type": "noul",
                "instructions": "Looking strictly at the current screenshot (not outside memory), is every factual claim, price, product name, number, and conclusion in the proposed summary directly visible on screen right now? Mark false if the summary invents a price/fact not shown or confuses an accessory (like a cable/adapter) with the main product.",
                "criteria": [
                    "true": "Yes, every claim in the proposed summary is visibly supported by the current screenshot (including honestly reporting when an item is absent or only accessories appear)",
                    "false": "No, the summary invents a price/detail not visible on screen or contradicts what is shown",
                ],
            ],
            "goal_answered": [
                "type": "noul",
                "instructions": "Based strictly on what is visible on screen, does the proposed summary honestly complete or answer the user's stated goal?",
                "criteria": [
                    "true": "Yes, the user's goal is completed or honestly answered from screen evidence",
                    "false": "No, the agent gave up prematurely or did not answer the goal accurately",
                ],
            ],
        ]
        return (stateLines.joined(separator: "\n"), questions)
    }

    /// Builds the 2-question live-speech early-start check sent to SparkScore (`priority: "pause"`)
    /// while the user is still speaking — enabling Skydive's "starts working while you're still talking".
    public static func earlyStartPayload(partialTranscript: String) -> (state: String, questions: [String: Any]) {
        let state = "Live partial voice transcript (user is still speaking): \"\(partialTranscript)\""
        let questions: [String: Any] = [
            "intent_ready": [
                "type": "noul",
                "instructions": "Does this partial speech already name a clear, reversible first step (such as opening an app, switching windows, or visiting a site) that the computer-use agent can safely begin right now while listening for the rest?",
                "criteria": [
                    "true": "Clear reversible first step is already known",
                    "false": "Wait for the user to say more before acting",
                ],
            ],
            "likely_destructive": [
                "type": "noul",
                "instructions": "Could acting immediately on this partial transcript trigger a destructive or irreversible action before the user finishes?",
                "criteria": [
                    "true": "Yes, wait until the user finishes speaking",
                    "false": "No, safe to start preparing or navigating",
                ],
            ],
        ]
        return (state, questions)
    }

    private static func toolDef(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String]
    ) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": [
                    "type": "object",
                    "properties": properties,
                    "required": required,
                ],
            ],
        ]
    }

    // MARK: - Compact Reflex Action Parser

    /// Parses one or more compact reflex lines (`click(919,79)`, `key("cmd+l")`, `type("hi",1)`, etc.)
    /// into canonical `ParsedToolCall` structs understood by `AgentLoop`, safety gating, and `MacActuator`.
    public static func parseCompactActions(_ raw: String) -> [ParsedToolCall] {
        let cleaned = raw
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        let knownFns: Set<String> = [
            "click", "rclick", "right_click", "dclick", "double_click",
            "move", "move_mouse", "drag", "scroll", "type", "type_text",
            "key", "hotkey", "open", "open_app", "url", "open_url",
            "term", "terminal", "run_in_terminal", "zoom", "zoom_screenshot",
            "annotate", "clear", "clear_annotations", "overview", "full_screen", "zoom_out",
            "wait", "speak", "ask", "ask_user", "done",
        ]

        var out: [ParsedToolCall] = []
        let lines = cleaned.split(whereSeparator: \.isNewline)
        for (idx, rawLine) in lines.enumerated() {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip common markdown bullets, backticks, or prose prefixes (`Action: click(1,2)`)
            while line.hasPrefix("-") || line.hasPrefix("*") || line.hasPrefix("`") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            while line.hasSuffix("`") || line.hasSuffix(";") {
                line = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty,
                  let openIdx = line.firstIndex(of: "("),
                  let closeIdx = line.lastIndex(of: ")"),
                  openIdx < closeIdx else {
                continue
            }
            var rawFn = line[..<openIdx].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !knownFns.contains(rawFn), let lastSep = rawFn.lastIndex(where: { !$0.isLetter && $0 != "_" }) {
                let candidate = String(rawFn[rawFn.index(after: lastSep)...])
                if knownFns.contains(candidate) {
                    rawFn = candidate
                }
            }
            let fn = rawFn
            let argStr = String(line[line.index(after: openIdx)..<closeIdx])
            let args = splitCompactArgs(argStr)
            let callId = "compact_\(idx + 1)"

            func json(_ obj: [String: Any]) -> String {
                guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
                      let s = String(data: d, encoding: .utf8) else { return "{}" }
                return s
            }
            func intArg(_ i: Int, default def: Int = 0) -> Int {
                guard i < args.count else { return def }
                let s = args[i].trimmingCharacters(in: .whitespacesAndNewlines)
                return Int(s) ?? Int(Double(s) ?? Double(def))
            }
            func strArg(_ i: Int) -> String {
                guard i < args.count else { return "" }
                return unquoteCompactString(args[i])
            }

            switch fn {
            case "click":
                guard args.count >= 2 else { continue }
                out.append(ParsedToolCall(id: callId, name: "click", argumentsJSON: json(["x": intArg(0), "y": intArg(1), "button": "left", "clicks": 1])))
            case "rclick", "right_click":
                guard args.count >= 2 else { continue }
                out.append(ParsedToolCall(id: callId, name: "click", argumentsJSON: json(["x": intArg(0), "y": intArg(1), "button": "right", "clicks": 1])))
            case "dclick", "double_click":
                guard args.count >= 2 else { continue }
                out.append(ParsedToolCall(id: callId, name: "click", argumentsJSON: json(["x": intArg(0), "y": intArg(1), "button": "left", "clicks": 2])))
            case "move", "move_mouse":
                guard args.count >= 2 else { continue }
                out.append(ParsedToolCall(id: callId, name: "move", argumentsJSON: json(["x": intArg(0), "y": intArg(1)])))
            case "drag":
                guard args.count >= 4 else { continue }
                out.append(ParsedToolCall(id: callId, name: "drag", argumentsJSON: json([
                    "from_x": intArg(0), "from_y": intArg(1), "to_x": intArg(2), "to_y": intArg(3),
                ])))
            case "scroll":
                guard args.count >= 3 else { continue }
                out.append(ParsedToolCall(id: callId, name: "scroll", argumentsJSON: json([
                    "x": intArg(0), "y": intArg(1), "dx": 0, "dy": intArg(2),
                ])))
            case "type", "type_text":
                guard args.count >= 1 else { continue }
                let enterFlag = args.count >= 2 ? (args[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) : "0"
                let pressEnter = enterFlag == "1" || enterFlag == "true"
                out.append(ParsedToolCall(id: callId, name: "type_text", argumentsJSON: json([
                    "text": strArg(0), "press_enter": pressEnter,
                ])))
            case "key", "hotkey":
                guard args.count >= 1 else { continue }
                let chord = strArg(0)
                let keys = chord.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                guard !keys.isEmpty else { continue }
                out.append(ParsedToolCall(id: callId, name: "hotkey", argumentsJSON: json(["keys": keys])))
            case "open", "open_app":
                guard args.count >= 1 else { continue }
                out.append(ParsedToolCall(id: callId, name: "open_app", argumentsJSON: json(["name": strArg(0)])))
            case "url", "open_url":
                guard args.count >= 1 else { continue }
                out.append(ParsedToolCall(id: callId, name: "open_url", argumentsJSON: json(["url": strArg(0)])))
            case "term", "terminal", "run_in_terminal":
                guard args.count >= 1 else { continue }
                out.append(ParsedToolCall(id: callId, name: "run_in_terminal", argumentsJSON: json(["command": strArg(0)])))
            case "zoom", "zoom_screenshot":
                guard args.count >= 2 else { continue }
                out.append(ParsedToolCall(id: callId, name: "zoom", argumentsJSON: json([
                    "x": intArg(0), "y": intArg(1),
                    "width": intArg(2, default: 360), "height": intArg(3, default: 280),
                ])))
            case "annotate":
                guard args.count >= 3 else { continue }
                out.append(ParsedToolCall(id: callId, name: "annotate", argumentsJSON: json([
                    "x": intArg(0), "y": intArg(1), "label": strArg(2),
                ])))
            case "clear", "clear_annotations":
                out.append(ParsedToolCall(id: callId, name: "clear_annotations", argumentsJSON: "{}"))
            case "overview", "full_screen", "zoom_out":
                out.append(ParsedToolCall(id: callId, name: "overview", argumentsJSON: "{}"))
            case "wait":
                out.append(ParsedToolCall(id: callId, name: "wait", argumentsJSON: json(["ms": max(50, intArg(0, default: 250))])))
            case "speak":
                guard args.count >= 1 else { continue }
                out.append(ParsedToolCall(id: callId, name: "speak", argumentsJSON: json(["text": strArg(0)])))
            case "ask", "ask_user":
                guard args.count >= 1 else { continue }
                out.append(ParsedToolCall(id: callId, name: "ask_user", argumentsJSON: json(["text": strArg(0)])))
            case "done":
                let summary = args.count >= 1 ? strArg(0) : "Done."
                out.append(ParsedToolCall(id: callId, name: "done", argumentsJSON: json(["text": summary])))
            default:
                continue
            }
        }
        return out
    }

    private static func splitCompactArgs(_ s: String) -> [String] {
        var parts: [String] = []
        var cur = ""
        var inQuote: Character? = nil
        var escaped = false
        for ch in s {
            if escaped {
                cur.append(ch)
                escaped = false
                continue
            }
            if let q = inQuote {
                if ch == "\\" {
                    cur.append(ch)
                    escaped = true
                } else if ch == q {
                    cur.append(ch)
                    inQuote = nil
                } else {
                    cur.append(ch)
                }
            } else {
                if ch == "\"" || ch == "'" {
                    inQuote = ch
                    cur.append(ch)
                } else if ch == "," {
                    parts.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                    cur = ""
                } else {
                    cur.append(ch)
                }
            }
        }
        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            parts.append(tail)
        }
        return parts
    }

    private static func unquoteCompactString(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, (t.first == "\"" && t.last == "\"") || (t.first == "'" && t.last == "'") else {
            return t
        }
        let inner = String(t.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\'", with: "'")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}
