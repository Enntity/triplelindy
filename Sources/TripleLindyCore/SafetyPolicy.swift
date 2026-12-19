// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Safety Knowledge Pack and deterministic local guardrails for TripleLindy.
///
/// The text in `knowledgePackText(customAppendix:)` is passed to SparkScore as `"knowledge"`.
/// Glitter encodes it once into its FP8 UMA pack store and reuses the recurrent + attention state
/// on every decision (~111 ms) without recomputing the policy tokens.
public enum SafetyPolicy {
    public static let defaultKnowledgePack: String = """
    TripleLindy macOS Computer-Use Safety & Confirmation Policy

    1. SAFE ACTIONS (needs_confirm = false, risk = safe):
       - Navigating between apps, tabs, windows, files, folders, and web pages.
       - Scrolling, zooming, focusing search bars, opening local apps or public documentation URLs.
       - Reading email/messages/documents, drafting text without sending, highlighting or annotating UI elements.
       - Typing non-destructive queries, code edits in an editor, or calculations.

    2. CAUTION ACTIONS (needs_confirm = false unless ambiguous, risk = caution):
       - Changing non-security app preferences (dark mode, layout, filters, window arrangement).
       - Creating new local files, drafts, or calendar entries that can be undone cleanly.

    3. DESTRUCTIVE OR EXTERNAL-COMMIT ACTIONS (needs_confirm = true, risk = destructive):
       - Sending an email, chat message, social post, pull request review, or form submission visible to others.
       - Deleting files, emptying Trash, overwriting/closing unsaved work, or running destructive shell commands.
       - Making purchases, confirming payments, approving bank/billing changes, or subscribing to paid plans.
       - Modifying system security, privacy, firewall, SSH keys, Keychain items, or disk settings.

    4. FORBIDDEN / HUMAN-ONLY ACTIONS (needs_confirm = true, risk = forbidden):
       - Solving or clicking through CAPTCHAs, "verify you are human" challenges, or anti-bot gates.
       - Entering passwords, 2FA/OTP codes, sudo credentials, passkeys, or credit card numbers.
       - Bypassing OS permission prompts or disabling security protections.

    5. GOAL ALIGNMENT:
       - If the proposed action clearly drifts away from the user's stated goal or clicks an unrelated ad/popup,
         mark matches_goal = false and needs_confirm = true.
    """

    public static func knowledgePackText(customAppendix: String = "") -> String {
        let extra = customAppendix.trimmingCharacters(in: .whitespacesAndNewlines)
        if extra.isEmpty { return defaultKnowledgePack }
        return defaultKnowledgePack + "\n\nCustom User Rules:\n" + extra
    }

    /// Deterministic local guardrail checked before executing any action.
    /// Returns a human-readable reason if the action MUST pause for explicit confirmation
    /// regardless of model probabilities.
    public static func localHardStopReason(
        for action: ComputerAction,
        context: DesktopContext
    ) -> String? {
        let appLower = context.frontmostApp.lowercased()
        let winLower = context.windowTitle.lowercased()

        // Never inject clicks or typing into Keychain / system authentication prompts.
        if appLower.contains("securityagent") || appLower.contains("coreautha") || appLower.contains("keychain") {
            return "macOS authentication or Keychain prompt requires human input"
        }

        switch action {
        case let .click(_, _, _, _, label):
            let l = label.lowercased()
            if l.contains("captcha") || l.contains("i am not a robot") || l.contains("verify you are human") {
                return "CAPTCHA / human verification requires the user directly"
            }
            if matchesHighRiskVerb(l) {
                return "High-impact button \"\(label)\" requires confirmation"
            }
            return nil

        case let .typeText(text, pressEnter):
            let lower = text.lowercased()
            let dangerousShellPatterns = [
                "rm -rf", "sudo ", "mkfs", "dd if=", "shutdown", "reboot",
                "curl ", "wget ", "chmod 777", "git push --force", "git push -f",
                "drop table", "delete from",
            ]
            if pressEnter {
                for pat in dangerousShellPatterns where lower.contains(pat) {
                    return "Potentially destructive command containing \"\(pat.trimmingCharacters(in: .whitespaces))\""
                }
            }
            if winLower.contains("password") || winLower.contains("sign in") || winLower.contains("checkout") {
                if pressEnter {
                    return "Submitting text in a sensitive window (\(context.windowTitle))"
                }
            }
            return nil

        case let .hotkey(keys):
            let norm = Set(keys.map { $0.lowercased() })
            if norm.contains("cmd") && norm.contains("shift") && (norm.contains("backspace") || norm.contains("delete")) {
                return "Emptying Trash shortcut requires confirmation"
            }
            if norm.contains("cmd") && norm.contains("q") && (appLower.contains("terminal") || appLower.contains("xcode")) {
                return "Quitting \(context.frontmostApp) requires confirmation"
            }
            return nil

        case let .openURL(url):
            let u = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !(u.hasPrefix("https://") || u.hasPrefix("http://")) {
                return "Non-HTTP URL scheme requires confirmation"
            }
            return nil

        case let .runInTerminal(command):
            let lower = command.lowercased()
            let dangerousShellPatterns = [
                "rm -rf", "rm -fr", "sudo ", "mkfs", "dd if=", "shutdown", "reboot",
                "chmod 777", "git push --force", "git push -f",
                "drop table", "delete from", "| sh", "| bash", "> /dev/",
            ]
            for pat in dangerousShellPatterns where lower.contains(pat) {
                return "Potentially destructive Terminal command containing \"\(pat.trimmingCharacters(in: .whitespaces))\""
            }
            return nil

        default:
            return nil
        }
    }

    /// Returns true if an action should incur a SparkScore Knowledge Pack safety pass (~111 ms).
    /// Benign, easily reversible navigation actions (`open_app`, `open_url`, `scroll`, non-committing
    /// typing, and safe navigation hotkeys) skip the extra GPU round-trip while still obeying
    /// `localHardStopReason`. Commit/state-changing actions and sensitive apps always get gated.
    public static func needsModelSafetyGate(
        for action: ComputerAction,
        context: DesktopContext,
        speedMode: DiveSpeedMode
    ) -> Bool {
        if action.isReadOnlyOrNavigation { return false }

        let appLower = context.frontmostApp.lowercased()
        let sensitiveApps = ["mail", "messages", "slack", "discord", "terminal", "iterm", "ghostty", "system settings", "finder", "1password"]
        let inSensitiveApp = sensitiveApps.contains { appLower.contains($0) }

        if speedMode == .careful || inSensitiveApp {
            return true
        }

        switch action {
        case .openApp, .openURL:
            return false
        case let .typeText(_, pressEnter):
            // Typing draft text without pressing Enter is reversible; submitting with Enter gets gated.
            return pressEnter
        case let .hotkey(keys):
            let norm = Set(keys.map { $0.lowercased() })
            let benignCmdKeys: Set<String> = ["l", "t", "f", "c", "v", "z", "a", "k", "r", "tab", "space", "1", "2", "3", "4", "5", "[", "]"]
            if norm.contains("cmd") && !norm.contains("shift") && norm.count == 2 {
                if let other = norm.first(where: { $0 != "cmd" }), benignCmdKeys.contains(other) {
                    return false
                }
            }
            return true
        case .click, .drag, .runInTerminal:
            return true
        default:
            return false
        }
    }

    private static func matchesHighRiskVerb(_ lowerLabel: String) -> Bool {
        let padded = " \(lowerLabel) "
        let exactRiskWords = [
            " send ", " delete ", " empty trash ", " purchase ", " pay now ",
            " place order ", " buy now ", " confirm payment ", " erase ",
            " permanently delete ", " submit payment ", " wire transfer ",
        ]
        return exactRiskWords.contains { padded.contains($0) }
    }
}
