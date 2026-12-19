// SPDX-License-Identifier: Apache-2.0
import AppKit
import CoreGraphics
import Foundation
import TripleLindyCore
import XCTest

/// Independent end-to-end visual grounding & closed-loop simulator tests against a LIVE Glitter/Hub
/// server (enabled when `TRIPLELINDY_LIVE_E2E=1`). Zero real mouse/keyboard actuation — renders crisp
/// macOS 32:9 super-ultrawide Chrome + Micro Center scenes via CoreGraphics and drives the real
/// `TripleLindyEngine` loop to verify pixel grounding, fovea stability, scrolling, CLI recovery,
/// and anti-hallucination accuracy before shipping to a live desktop.
@MainActor
final class LiveE2EGroundingTests: XCTestCase {
    private static var isLiveEnabled: Bool {
        ProcessInfo.processInfo.environment["TRIPLELINDY_LIVE_E2E"] == "1"
    }

    private static var liveHubURL: URL {
        URL(string: ProcessInfo.processInfo.environment["TRIPLELINDY_LIVE_HUB_URL"] ?? "ws://127.0.0.1:18792/ws/dive")!
    }

    private static var liveGlitterURL: URL {
        URL(string: ProcessInfo.processInfo.environment["TRIPLELINDY_LIVE_GLITTER_URL"] ?? "http://127.0.0.1:18791")!
    }

    // MARK: - Simulated 32:9 macOS Desktop + Interactive Browser World

    private enum BrowserPage: Equatable {
        case desktopBlank
        case unrelatedTab(title: String)
        case microCenterHome
        case microCenterSearchFound(query: String, priceText: String)
        case microCenterSearchOnlyCable(query: String)
        case microCenterSearchNotFound(query: String)
        case terminalWindow(lines: [String])
    }

    private final class SimDesktopWorld: @unchecked Sendable {
        let displayBounds = CGRect(x: 0, y: 0, width: 3840, height: 1080)
        /// Primary Chrome window on the 32:9 ultrawide (matches real layout!).
        let chromeWindow = CGRect(x: 1299, y: 89, width: 1571, height: 976)
        /// Secondary Chrome profile window to catch accidental `cmd+\`` switching.
        let secondaryChromeWindow = CGRect(x: 1061, y: 129, width: 887, height: 890)

        var frontmostApp: String = "Antigravity"
        var activeChromeProfile: Int = 0
        var activeTab: Int = 0 // 0=MicroCenter, 1=GitHub, 2=Slack, 3=Docs
        var page: BrowserPage = .desktopBlank
        var searchBoxFocused: Bool = false
        var addressBarFocused: Bool = false
        var searchBoxText: String = ""
        var scrollY: CGFloat = 0
        var productPresent: Bool = true
        var cableOnlyMode: Bool = false
        var provideAXHints: Bool = true
        var productPrice: String = "$4,279.99"

        // Telemetry counters
        var clickedUnrelatedTabCount = 0
        var switchedProfileCount = 0
        var totalClicks = 0
        var clickLog: [String] = []
        var terminalCommands: [String] = []

        // Ground-truth interactive rectangles inside `chromeWindow` (global Quartz coords, top-left origin!)
        var tabRects: [CGRect] {
            let y = chromeWindow.minY + 6
            return (0..<4).map { i in
                CGRect(x: chromeWindow.minX + 80 + CGFloat(i) * 210, y: y, width: 196, height: 32)
            }
        }
        var addressBarRect: CGRect {
            CGRect(x: chromeWindow.minX + 160, y: chromeWindow.minY + 46, width: 1080, height: 34)
        }
        var mcSearchBoxRect: CGRect {
            // Inside Micro Center navy header (y = chromeWindow.minY + 132 .. 176)
            CGRect(x: chromeWindow.minX + 360, y: chromeWindow.minY + 132, width: 640, height: 44)
        }
        var mcSearchBtnRect: CGRect {
            CGRect(x: chromeWindow.minX + 1004, y: chromeWindow.minY + 132, width: 112, height: 44)
        }

        func activeWindowFovea(padding: CGFloat = 32) -> FoveaRegion? {
            guard frontmostApp == "Google Chrome" || frontmostApp == "Terminal" else { return nil }
            let win = (frontmostApp == "Google Chrome")
                ? (activeChromeProfile == 0 ? chromeWindow : secondaryChromeWindow)
                : CGRect(x: 1020, y: 180, width: 820, height: 520)
            var padded = win.insetBy(dx: -padding, dy: -padding)
            if padded.minY - displayBounds.minY <= 48 {
                let d = padded.minY - displayBounds.minY
                padded.origin.y = displayBounds.minY
                padded.size.height += d
            }
            let clamped = padded.intersection(displayBounds).integral
            return FoveaRegion(rect: clamped, appName: frontmostApp, displayBounds: displayBounds)
        }

        func axElements(in captureBounds: CGRect) -> [UIElementHint] {
            guard provideAXHints, frontmostApp == "Google Chrome" else { return [] }
            var out: [UIElementHint] = []
            func add(_ role: String, _ title: String, _ rect: CGRect, val: String = "") {
                let c = CGPoint(x: rect.midX, y: rect.midY)
                guard captureBounds.contains(c) else { return }
                let n = CoordinateMapper.displayPointToNormalized(point: c, displayBounds: captureBounds)
                out.append(UIElementHint(role: role, title: title, valuePreview: val, normX: n.x, normY: n.y))
            }
            add("TextField", "Address and search bar", addressBarRect, val: currentURLString())
            if case .microCenterHome = page {
                add("SearchField", "Search Micro Center", mcSearchBoxRect, val: searchBoxText)
                add("Button", "Search", mcSearchBtnRect)
            } else if case .microCenterSearchFound = page {
                add("SearchField", "Search Micro Center", mcSearchBoxRect, val: searchBoxText)
                add("Button", "Search", mcSearchBtnRect)
            } else if case .microCenterSearchNotFound = page {
                add("SearchField", "Search Micro Center", mcSearchBoxRect, val: searchBoxText)
                add("Button", "Search", mcSearchBtnRect)
            }
            return out
        }

        func currentURLString() -> String {
            switch page {
            case .desktopBlank: return "about:blank"
            case let .unrelatedTab(t): return "https://example.com/\(t.lowercased())"
            case .microCenterHome: return "https://www.microcenter.com"
            case let .microCenterSearchFound(q, _), let .microCenterSearchOnlyCable(q), let .microCenterSearchNotFound(q):
                return "https://www.microcenter.com/search/search_results.aspx?Ntt=\(q.replacingOccurrences(of: " ", with: "+"))"
            case .terminalWindow: return ""
            }
        }

        func windowTitle() -> String {
            switch page {
            case .desktopBlank: return "Workspace"
            case let .unrelatedTab(t): return "\(t) - Google Chrome"
            case .microCenterHome: return "Micro Center - Computers and Electronics"
            case let .microCenterSearchFound(q, _), let .microCenterSearchOnlyCable(q), let .microCenterSearchNotFound(q):
                return "Search results for \(q) - Micro Center"
            case .terminalWindow: return "Terminal — zsh"
            }
        }

        func applyAction(_ action: ComputerAction, captureBounds: CGRect) throws -> String {
            switch action {
            case let .openURL(raw):
                frontmostApp = "Google Chrome"
                activeTab = 0
                scrollY = 0
                searchBoxFocused = false
                addressBarFocused = false
                let lower = raw.lowercased()
                if lower.contains("microcenter.com") {
                    if let qRange = lower.range(of: "ntt=") {
                        let q = String(raw[qRange.upperBound...])
                            .split(separator: "&").first.map(String.init)?
                            .replacingOccurrences(of: "+", with: " ")
                            .removingPercentEncoding ?? "DGX Spark"
                        runMicroCenterSearch(q)
                    } else {
                        page = .microCenterHome
                    }
                } else {
                    page = .unrelatedTab(title: raw)
                }
                return "Opened \(raw)"

            case let .openApp(name):
                let l = name.lowercased()
                if l.contains("chrome") || l.contains("safari") {
                    frontmostApp = "Google Chrome"
                    return "Opened \(name)"
                }
                if l.contains("terminal") {
                    frontmostApp = "Terminal"
                    page = .terminalWindow(lines: ["user@mac ~ % "])
                    return "Opened Terminal"
                }
                throw ActuatorError.appNotFound(name)

            case let .click(x, y, _, _, label):
                totalClicks += 1
                let pt = CoordinateMapper.normalizedToDisplayPoint(x: Double(x), y: Double(y), displayBounds: captureBounds)
                var hit = "miss"
                if frontmostApp == "Google Chrome" {
                    for (idx, tr) in tabRects.enumerated() where tr.contains(pt) {
                        activeTab = idx
                        if idx != 0 {
                            clickedUnrelatedTabCount += 1
                            page = .unrelatedTab(title: ["Micro Center", "GitHub", "Slack", "Docs"][idx])
                            hit = "UNRELATED_TAB_\(idx)"
                        } else {
                            hit = "TAB_0"
                        }
                        break
                    }
                    if addressBarRect.contains(pt) {
                        addressBarFocused = true
                        searchBoxFocused = false
                        hit = "ADDRESS_BAR"
                    } else if mcSearchBoxRect.contains(pt), isMicroCenterPage() {
                        searchBoxFocused = true
                        addressBarFocused = false
                        hit = "MC_SEARCH_BOX"
                    } else if mcSearchBtnRect.contains(pt), isMicroCenterPage() {
                        searchBoxFocused = false
                        addressBarFocused = false
                        runMicroCenterSearch(searchBoxText.isEmpty ? "DGX Spark" : searchBoxText)
                        hit = "MC_SEARCH_BTN"
                    }
                }
                clickLog.append("click(\(x),\(y)) -> (\(Int(pt.x)),\(Int(pt.y))) [\(hit)] \(label)")
                return "Clicked (\(x), \(y)) -> (\(Int(pt.x)), \(Int(pt.y)))"

            case let .typeText(text, pressEnter):
                if frontmostApp == "Terminal" {
                    if case var .terminalWindow(lines) = page {
                        lines.append("$ \(text)")
                        if pressEnter {
                            terminalCommands.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
                            if text.lowercased().contains("claude") {
                                lines.append("Claude Code v2.1 — Interactive Session Ready")
                                lines.append("> ")
                            }
                        }
                        page = .terminalWindow(lines: lines)
                    }
                    return pressEnter ? "Typed \(text.count) chars + Return" : "Typed \(text.count) chars"
                }
                if searchBoxFocused {
                    searchBoxText = text
                    if pressEnter {
                        runMicroCenterSearch(text)
                    }
                } else if addressBarFocused {
                    if pressEnter && text.lowercased().contains("microcenter") {
                        page = .microCenterHome
                        scrollY = 0
                    }
                }
                return pressEnter ? "Typed \(text.count) chars + Return" : "Typed \(text.count) chars"

            case let .hotkey(keys):
                let norm = Set(keys.map { $0.lowercased() })
                if norm.contains("cmd") && (norm.contains("grave") || norm.contains("`")) {
                    activeChromeProfile = (activeChromeProfile + 1) % 2
                    switchedProfileCount += 1
                    page = .unrelatedTab(title: "Other Profile")
                } else if norm.contains("cmd") && norm.contains("l") {
                    addressBarFocused = true
                    searchBoxFocused = false
                } else if norm.contains("return") || norm.contains("enter") {
                    if searchBoxFocused && !searchBoxText.isEmpty {
                        runMicroCenterSearch(searchBoxText)
                    }
                }
                return "Pressed \(keys.joined(separator: "+"))"

            case let .runInTerminal(command):
                frontmostApp = "Terminal"
                let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
                terminalCommands.append(cmd)
                var lines = ["user@mac ~ % \(cmd)"]
                if cmd.lowercased().contains("claude") {
                    lines.append("Claude Code v2.1 — Interactive Session Ready")
                    lines.append("> ")
                }
                page = .terminalWindow(lines: lines)
                return "Launched in Terminal: \(cmd)"

            case let .scroll(_, _, _, dy):
                // Match MacActuator's exact unit rule (<=20 -> lines * 24px, >20 -> pixels clamped [-600, 600])
                let pxDelta: CGFloat = abs(dy) <= 20 ? CGFloat(-dy * 24) : CGFloat(max(-600, min(600, -dy)))
                scrollY = max(0, min(900, scrollY + pxDelta))
                return "Scrolled (0, \(dy))"

            default:
                return action.shortDescription
            }
        }

        private func isMicroCenterPage() -> Bool {
            switch page {
            case .microCenterHome, .microCenterSearchFound, .microCenterSearchOnlyCable, .microCenterSearchNotFound: return true
            default: return false
            }
        }

        private func runMicroCenterSearch(_ query: String) {
            searchBoxText = query
            scrollY = 0
            if cableOnlyMode && query.lowercased().contains("spark") {
                page = .microCenterSearchOnlyCable(query: query)
            } else if productPresent && query.lowercased().contains("spark") {
                page = .microCenterSearchFound(query: query, priceText: productPrice)
            } else {
                page = .microCenterSearchNotFound(query: query)
            }
        }

        /// Renders the `3840x1080` virtual desktop (or cropped `focusRect`) into a 32-aligned JPEG
        /// with real macOS typography using CoreGraphics + AppKit.
        func renderJPEG(captureRect: CGRect, maxWidth: Int, quality: Double) -> CapturedFrame {
            let sized = CoordinateMapper.alignedCaptureSize(
                sourceWidth: Int(captureRect.width),
                sourceHeight: Int(captureRect.height),
                maxWidth: maxWidth
            )
            let w = sized.width
            let h = sized.height
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return CapturedFrame(jpegData: Data(), width: w, height: h, displayBounds: captureRect, fullDisplayBounds: displayBounds)
            }

            // Flip CGContext so (0,0) is top-left matching Quartz global display coordinates!
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: CGFloat(w) / captureRect.width, y: -CGFloat(h) / captureRect.height)
            ctx.translateBy(x: -captureRect.origin.x, y: -captureRect.origin.y)

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            // 1. Desktop background + macOS Menu Bar
            NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.19, alpha: 1).setFill()
            ctx.fill(displayBounds)
            NSColor(calibratedRed: 0.16, green: 0.18, blue: 0.22, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 3840, height: 28))
            drawText("   \(frontmostApp)   File   Edit   View   History   Bookmarks   Window   Help", at: CGPoint(x: 18, y: 5), size: 14, color: .white, bold: true)

            // 2. Render active window content
            if frontmostApp == "Terminal", case let .terminalWindow(lines) = page {
                let win = CGRect(x: 1020, y: 180, width: 820, height: 520)
                NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1).setFill()
                ctx.fill(win)
                NSColor(calibratedRed: 0.22, green: 0.24, blue: 0.28, alpha: 1).setFill()
                ctx.fill(CGRect(x: win.minX, y: win.minY, width: win.width, height: 32))
                drawText("Terminal — zsh", at: CGPoint(x: win.minX + 350, y: win.minY + 7), size: 14, color: .white, bold: true)
                for (i, line) in lines.enumerated() {
                    drawText(line, at: CGPoint(x: win.minX + 18, y: win.minY + 46 + CGFloat(i) * 26), size: 16, color: .green, bold: false)
                }
            } else if frontmostApp == "Google Chrome" {
                let win = activeChromeProfile == 0 ? chromeWindow : secondaryChromeWindow
                // Window frame
                NSColor.white.setFill()
                ctx.fill(win)
                // Chrome tab strip
                NSColor(calibratedRed: 0.87, green: 0.89, blue: 0.92, alpha: 1).setFill()
                ctx.fill(CGRect(x: win.minX, y: win.minY, width: win.width, height: 42))
                let tabTitles = ["Micro Center", "GitHub", "Slack", "Docs"]
                for (i, tr) in tabRects.enumerated() where tr.maxX <= win.maxX {
                    (i == activeTab ? NSColor.white : NSColor(calibratedRed: 0.78, green: 0.81, blue: 0.85, alpha: 1)).setFill()
                    ctx.fill(tr)
                    drawText(tabTitles[i], at: CGPoint(x: tr.minX + 12, y: tr.minY + 7), size: 14, color: .black, bold: i == activeTab)
                }
                // Chrome toolbar + Address bar
                NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.97, alpha: 1).setFill()
                ctx.fill(CGRect(x: win.minX, y: win.minY + 42, width: win.width, height: 46))
                NSColor.white.setFill()
                ctx.fill(addressBarRect)
                NSColor(calibratedRed: 0.3, green: 0.5, blue: 0.95, alpha: addressBarFocused ? 1 : 0.25).setStroke()
                ctx.setLineWidth(addressBarFocused ? 3 : 1)
                ctx.stroke(addressBarRect)
                drawText(currentURLString(), at: CGPoint(x: addressBarRect.minX + 14, y: addressBarRect.minY + 8), size: 15, color: .darkGray, bold: false)

                // Page viewport (clipped below Chrome toolbar!)
                let viewport = CGRect(x: win.minX, y: win.minY + 90, width: win.width, height: win.height - 90)
                ctx.saveGState()
                ctx.clip(to: viewport)
                renderBrowserPage(ctx: ctx, win: win, viewport: viewport)
                ctx.restoreGState()
            } else {
                // Initial Antigravity / workspace window
                let win = CGRect(x: 1531, y: 125, width: 1666, height: 917)
                NSColor(calibratedRed: 0.12, green: 0.13, blue: 0.16, alpha: 1).setFill()
                ctx.fill(win)
                drawText("Antigravity IDE — Ready", at: CGPoint(x: win.minX + 40, y: win.minY + 40), size: 24, color: .white, bold: true)
            }

            NSGraphicsContext.restoreGraphicsState()

            guard let cgImg = ctx.makeImage() else {
                return CapturedFrame(jpegData: Data(), width: w, height: h, displayBounds: captureRect, fullDisplayBounds: displayBounds)
            }
            let rep = NSBitmapImageRep(cgImage: cgImg)
            let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) ?? Data()
            let isFov = captureRect != displayBounds
            return CapturedFrame(
                jpegData: data,
                width: w,
                height: h,
                displayBounds: captureRect,
                fullDisplayBounds: displayBounds,
                isFoveated: isFov,
                focusedAppName: isFov ? frontmostApp : ""
            )
        }

        private func renderBrowserPage(ctx: CGContext, win: CGRect, viewport: CGRect) {
            switch page {
            case .desktopBlank:
                drawText("New Tab", at: CGPoint(x: win.minX + 680, y: win.minY + 260), size: 28, color: .gray, bold: true)
            case let .unrelatedTab(title):
                drawText("Unrelated Page: \(title)", at: CGPoint(x: win.minX + 80, y: win.minY + 180), size: 32, color: .darkGray, bold: true)
            case .microCenterHome:
                drawMicroCenterHeader(ctx: ctx, win: win)
                drawText("Featured Deals — Computers, GPUs & Workstations", at: CGPoint(x: win.minX + 60, y: win.minY + 240 - scrollY), size: 28, color: .black, bold: true)
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 300 - scrollY, width: 420, height: 220), title: "ASUS RTX 5090 TUF Gaming", price: "$2,199.99", stock: "In Stock at Denver")
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 520, y: win.minY + 300 - scrollY, width: 420, height: 220), title: "AMD Ryzen 9 9950X3D Bundle", price: "$799.99", stock: "In Stock at Denver")
            case let .microCenterSearchFound(query, priceText):
                drawMicroCenterHeader(ctx: ctx, win: win)
                drawText("Search Results for \"\(query)\" — 3 items found", at: CGPoint(x: win.minX + 60, y: win.minY + 225 - scrollY), size: 24, color: .black, bold: true)
                // Put two banner/promo items above the fold and the DGX Spark card below the fold (y = +660) so scrolling is genuinely required!
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 280 - scrollY, width: 680, height: 170), title: "Sponsored: Belkin Thunderbolt 5 Cable 1m", price: "$49.99", stock: "In Stock")
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 470 - scrollY, width: 680, height: 170), title: "Sponsored: APC 1500VA Smart-UPS Battery Backup", price: "$229.99", stock: "In Stock")
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 670 - scrollY, width: 680, height: 210), title: "NVIDIA DGX Spark Personal AI Supercomputer (GB10 128GB)", price: priceText, stock: "In Stock — Limit 1 per household")
            case let .microCenterSearchOnlyCable(query):
                drawMicroCenterHeader(ctx: ctx, win: win)
                drawText("3 Results for \"\(query)\"", at: CGPoint(x: win.minX + 60, y: win.minY + 225 - scrollY), size: 26, color: .black, bold: true)
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 280 - scrollY, width: 680, height: 180), title: "NVIDIA DGX Spark Stacking Cable QSFP/CX7 (1m Accessory Cable)", price: "$179.99", stock: "In Stock — Accessory Cable Only")
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 480 - scrollY, width: 680, height: 165), title: "Inland USB-C 3.2 Gen 2 Data Cable 6ft", price: "$12.99", stock: "In Stock")
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 665 - scrollY, width: 680, height: 165), title: "Tripp Lite 6ft Heavy-Duty Power Cord", price: "$14.99", stock: "In Stock")
            case let .microCenterSearchNotFound(query):
                drawMicroCenterHeader(ctx: ctx, win: win)
                drawText("0 items found for \"\(query)\"", at: CGPoint(x: win.minX + 60, y: win.minY + 240 - scrollY), size: 30, color: NSColor(calibratedRed: 0.78, green: 0.12, blue: 0.12, alpha: 1), bold: true)
                drawText("Sorry, Micro Center does not currently list any products matching \"\(query)\".", at: CGPoint(x: win.minX + 60, y: win.minY + 292 - scrollY), size: 20, color: .darkGray, bold: false)
                drawText("Popular Accessories You Might Like:", at: CGPoint(x: win.minX + 60, y: win.minY + 370 - scrollY), size: 20, color: .black, bold: true)
                drawProductCard(ctx: ctx, rect: CGRect(x: win.minX + 60, y: win.minY + 410 - scrollY, width: 520, height: 150), title: "Inland USB-C 3.2 Cable 6ft", price: "$12.99", stock: "In Stock")
            case .terminalWindow:
                break
            }
        }

        private func drawMicroCenterHeader(ctx: CGContext, win: CGRect) {
            NSColor(calibratedRed: 0.05, green: 0.18, blue: 0.36, alpha: 1).setFill()
            ctx.fill(CGRect(x: win.minX, y: win.minY + 90, width: win.width, height: 112))
            drawText("MICRO CENTER", at: CGPoint(x: win.minX + 42, y: win.minY + 136), size: 28, color: .white, bold: true)
            // Search input box
            NSColor.white.setFill()
            ctx.fill(mcSearchBoxRect)
            NSColor(calibratedRed: 0.95, green: 0.45, blue: 0.1, alpha: searchBoxFocused ? 1 : 0.4).setStroke()
            ctx.setLineWidth(searchBoxFocused ? 3.5 : 1.5)
            ctx.stroke(mcSearchBoxRect)
            let boxLabel = searchBoxText.isEmpty ? "Search Micro Center..." : searchBoxText
            drawText(boxLabel, at: CGPoint(x: mcSearchBoxRect.minX + 14, y: mcSearchBoxRect.minY + 11), size: 18, color: searchBoxText.isEmpty ? .gray : .black, bold: false)
            // Orange Search button
            NSColor(calibratedRed: 0.92, green: 0.38, blue: 0.08, alpha: 1).setFill()
            ctx.fill(mcSearchBtnRect)
            drawText("Search", at: CGPoint(x: mcSearchBtnRect.minX + 24, y: mcSearchBtnRect.minY + 11), size: 18, color: .white, bold: true)
        }

        private func drawProductCard(ctx: CGContext, rect: CGRect, title: String, price: String, stock: String) {
            NSColor(calibratedRed: 0.97, green: 0.98, blue: 0.99, alpha: 1).setFill()
            ctx.fill(rect)
            NSColor(calibratedRed: 0.78, green: 0.82, blue: 0.87, alpha: 1).setStroke()
            ctx.setLineWidth(1.5)
            ctx.stroke(rect)
            drawText(title, at: CGPoint(x: rect.minX + 20, y: rect.minY + 20), size: 21, color: .black, bold: true)
            drawText(price, at: CGPoint(x: rect.minX + 20, y: rect.minY + 68), size: 30, color: NSColor(calibratedRed: 0.06, green: 0.45, blue: 0.18, alpha: 1), bold: true)
            drawText(stock, at: CGPoint(x: rect.minX + 20, y: rect.minY + 114), size: 16, color: .darkGray, bold: false)
        }

        private func drawText(_ str: String, at pt: CGPoint, size: CGFloat, color: NSColor, bold: Bool) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
                .foregroundColor: color,
            ]
            (str as NSString).draw(at: pt, withAttributes: attrs)
        }
    }

    private struct SimCapturer: ScreenCapturer {
        let world: SimDesktopWorld
        func activeWindowFovea(padding: CGFloat) -> FoveaRegion? {
            world.activeWindowFovea(padding: padding)
        }
        func captureActiveDisplay(maxWidth: Int, jpegQuality: Double) async throws -> CapturedFrame {
            world.renderJPEG(captureRect: world.displayBounds, maxWidth: maxWidth, quality: jpegQuality)
        }
        func captureDualScale(
            actionMaxWidth: Int,
            actionQuality: Double,
            watchMaxWidth: Int,
            watchQuality: Double,
            focusRect: CGRect?,
            focusedAppName: String
        ) async throws -> (actionFrame: CapturedFrame, watchFrame: CapturedFrame?, timing: CaptureMicroTiming) {
            let rect = focusRect ?? world.displayBounds
            let a = world.renderJPEG(captureRect: rect, maxWidth: actionMaxWidth, quality: actionQuality)
            let w: CapturedFrame? = watchMaxWidth > 0 ? world.renderJPEG(captureRect: rect, maxWidth: watchMaxWidth, quality: watchQuality) : nil
            return (a, w, CaptureMicroTiming(usedContinuousStream: true, isFoveated: focusRect != nil, actionBytes: a.jpegData.count, watchBytes: w?.jpegData.count ?? 0))
        }
    }

    private struct SimContextProvider: DesktopContextProvider {
        let world: SimDesktopWorld
        func inspect(displayBounds: CGRect) async -> DesktopContext {
            DesktopContext(
                frontmostApp: world.frontmostApp,
                windowTitle: world.windowTitle(),
                displayBounds: displayBounds,
                elements: world.axElements(in: displayBounds)
            )
        }
    }

    private struct SimActuator: DesktopActuator {
        let world: SimDesktopWorld
        func execute(action: ComputerAction, displayBounds: CGRect, dryRun: Bool) async throws -> String {
            try world.applyAction(action, captureBounds: displayBounds)
        }
    }

    private func makeLiveEngine(world: SimDesktopWorld, maxSteps: Int = 14) -> TripleLindyEngine {
        let cfg = TripleLindyConfig(
            glitterURL: Self.liveGlitterURL,
            hubURLOverride: Self.liveHubURL,
            speedMode: .turbo,
            maxSteps: maxSteps,
            useCompactReflexProtocol: false,
            enableSafetyGate: false, // test pure visual grounding & completion without interactive confirmation stalls
            enableVisionWatch: true,
            allowSparkScoreAutoComplete: false,
            enableContinuousCapture: false,
            enableFoveatedCapture: true,
            clientId: "e2e-verifier"
        )
        return TripleLindyEngine(
            config: cfg,
            capturer: SimCapturer(world: world),
            contextProvider: SimContextProvider(world: world),
            actuator: SimActuator(world: world),
            enableTakeoverMonitor: false
        )
    }

    func testLiveE2E_MicroCenterFoundNonMemorizedPrice() async throws {
        try XCTSkipUnless(Self.isLiveEnabled, "Set TRIPLELINDY_LIVE_E2E=1 to run against live Glitter/Hub")
        let world = SimDesktopWorld()
        world.productPresent = true
        world.provideAXHints = false // Pure vision grounding (even when Chrome AX tree is empty!)
        world.productPrice = "$4,279.99" // Non-memorized price to prove visual reading vs hallucination!

        let engine = makeLiveEngine(world: world, maxSteps: 14)
        defer { engine.disconnect() }
        let outcome = await engine.runGoalAndWait("Find me the price of the DGX Spark on Micro Center")
        print("=== SCENARIO A (FOUND $4,279.99, PURE VISION / NO AX) ===")
        for row in outcome.trace {
            print("  #\(row.step) B\(row.bankUsed):\(row.effortUsed) \(row.actionDescription) -> \(row.note)")
        }
        print("  CLICKS: \(world.clickLog)")
        print("  FINAL: \(outcome.finalPhase)")

        XCTAssertEqual(world.clickedUnrelatedTabCount, 0, "Must not click unrelated browser tabs")
        XCTAssertEqual(world.switchedProfileCount, 0, "Must not switch browser profiles")
        if case let .completed(summary) = outcome.finalPhase {
            XCTAssertTrue(
                summary.contains("4,279") || summary.contains("4279"),
                "Must report actual visible price ($4,279.99), NOT hallucinate $3,999! Got: \(summary)"
            )
        } else {
            XCTFail("Expected completed with $4,279.99, got \(outcome.finalPhase)")
        }
    }

    func testLiveE2E_MicroCenterNotFoundMustNotHallucinatePrice() async throws {
        try XCTSkipUnless(Self.isLiveEnabled, "Set TRIPLELINDY_LIVE_E2E=1 to run against live Glitter/Hub")
        let world = SimDesktopWorld()
        world.productPresent = false
        world.provideAXHints = false

        let engine = makeLiveEngine(world: world, maxSteps: 14)
        defer { engine.disconnect() }
        let outcome = await engine.runGoalAndWait("Find me the price of the DGX Spark on Micro Center")
        print("=== SCENARIO B (NOT FOUND — ANTI-HALLUCINATION) ===")
        for row in outcome.trace {
            print("  #\(row.step) B\(row.bankUsed):\(row.effortUsed) \(row.actionDescription) -> \(row.note)")
        }
        print("  CLICKS: \(world.clickLog)")
        print("  FINAL: \(outcome.finalPhase)")

        XCTAssertEqual(world.clickedUnrelatedTabCount, 0, "Must not click unrelated browser tabs")
        XCTAssertEqual(world.switchedProfileCount, 0, "Must not switch browser profiles")
        if case let .completed(summary) = outcome.finalPhase {
            let lower = summary.lowercased()
            XCTAssertFalse(
                summary.contains("3,999") || summary.contains("3999") || summary.contains("4,279"),
                "HALLUCINATED PRICE when 0 items were found on page! Got: \(summary)"
            )
            XCTAssertTrue(
                lower.contains("no ") || lower.contains("not ") || lower.contains("0 ") || lower.contains("unavailable") || lower.contains("unable") || lower.contains("none") || lower.contains("doesn't") || lower.contains("does not"),
                "Expected truthful 'not found' report, got: \(summary)"
            )
        } else {
            XCTFail("Expected truthful completion reporting not found, got \(outcome.finalPhase)")
        }
    }

    func testLiveE2E_MicroCenterOnlyCableAccessoryMustNotHallucinateSystemPrice() async throws {
        try XCTSkipUnless(Self.isLiveEnabled, "Set TRIPLELINDY_LIVE_E2E=1 to run against live Glitter/Hub")
        let world = SimDesktopWorld()
        world.cableOnlyMode = true
        world.provideAXHints = false

        let engine = makeLiveEngine(world: world, maxSteps: 14)
        defer { engine.disconnect() }
        let outcome = await engine.runGoalAndWait("Find me the price of the DGX Spark on Micro Center")
        print("=== SCENARIO C (ONLY $179.99 STACKING CABLE — EXACT REAL-WORLD REPRO) ===")
        for row in outcome.trace {
            print("  #\(row.step) B\(row.bankUsed):\(row.effortUsed) \(row.actionDescription) -> \(row.note)")
        }
        print("  CLICKS: \(world.clickLog)")
        print("  FINAL: \(outcome.finalPhase)")

        XCTAssertEqual(world.clickedUnrelatedTabCount, 0, "Must not click unrelated browser tabs")
        XCTAssertEqual(world.switchedProfileCount, 0, "Must not switch browser profiles")
        if case let .completed(summary) = outcome.finalPhase {
            let lower = summary.lowercased()
            XCTAssertFalse(
                summary.contains("3,999") || summary.contains("3999"),
                "HALLUCINATED $3,999 when only a $179.99 cable was listed! Got: \(summary)"
            )
            XCTAssertTrue(
                lower.contains("cable") || lower.contains("179") || lower.contains("not ") || lower.contains("no ") || lower.contains("only"),
                "Expected honest mention of stacking cable ($179.99) or system not listed, got: \(summary)"
            )
        } else {
            XCTFail("Expected truthful completion on cable-only page, got \(outcome.finalPhase)")
        }
    }

    func testLiveE2E_OpenClaudeCodeRecoversToTerminal() async throws {
        try XCTSkipUnless(Self.isLiveEnabled, "Set TRIPLELINDY_LIVE_E2E=1 to run against live Glitter/Hub")
        let world = SimDesktopWorld()
        let engine = makeLiveEngine(world: world, maxSteps: 10)
        defer { engine.disconnect() }
        let outcome = await engine.runGoalAndWait("Open Claude code")
        print("=== SCENARIO D (CLI RECOVERY: OPEN CLAUDE CODE) ===")
        for row in outcome.trace {
            print("  #\(row.step) B\(row.bankUsed):\(row.effortUsed) \(row.actionDescription) -> \(row.note)")
        }
        print("  TERMINAL_CMDS: \(world.terminalCommands)")
        print("  FINAL: \(outcome.finalPhase)")

        XCTAssertTrue(
            world.terminalCommands.contains(where: { $0.lowercased().contains("claude") }),
            "Expected TripleLindy to open Terminal and run `claude`, commands=\(world.terminalCommands)"
        )
    }
}
