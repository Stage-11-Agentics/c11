import Foundation
import SwiftUI
import AppKit
import Metal
import QuartzCore
import Combine
import Darwin
import Sentry
import Bonsplit
import IOSurface
import UniformTypeIdentifiers
import os

/// Claude Code's wrapper hooks already deliver structured notifications, so
/// its raw OSC completion notification would be a duplicate. The hook status
/// is workspace-scoped, though: it must not suppress OSC notifications emitted
/// by Grok, Codex, or another surface that happens to share that workspace.
enum GhosttyOSCNotificationPolicy {
    static func shouldSuppress(
        hasActiveClaudeHookSession: Bool,
        sourceTerminalKind: String?
    ) -> Bool {
        guard hasActiveClaudeHookSession else { return false }
        return AgentIdentityPolicy.normalizedKind(sourceTerminalKind) == "claude-code"
    }
}

#if os(macOS)
func cmuxShouldUseTransparentBackgroundWindow() -> Bool {
    let defaults = UserDefaults.standard
    let sidebarBlendMode = defaults.string(forKey: "sidebarBlendMode") ?? "withinWindow"
    let bgGlassEnabled = defaults.object(forKey: "bgGlassEnabled") as? Bool ?? false
    return sidebarBlendMode == "behindWindow" && bgGlassEnabled && !WindowGlassEffect.isAvailable
}

func cmuxShouldUseClearWindowBackground(for opacity: Double) -> Bool {
    cmuxShouldUseTransparentBackgroundWindow() || opacity < 0.999
}

private func cmuxTransparentWindowBaseColor() -> NSColor {
    // A tiny non-zero alpha matches Ghostty's window compositing behavior on macOS and
    // avoids visual artifacts that can happen with a fully clear window background.
    NSColor.white.withAlphaComponent(0.001)
}
#endif

#if DEBUG
private func cmuxChildExitProbePath() -> String? {
    let env = ProcessInfo.processInfo.environment
    guard env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_SETUP"] == "1",
          let path = env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_PATH"],
          !path.isEmpty else {
        return nil
    }
    return path
}

private func cmuxLoadChildExitProbe(at path: String) -> [String: String] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
        return [:]
    }
    return object
}

private func cmuxWriteChildExitProbe(_ updates: [String: String], increments: [String: Int] = [:]) {
    guard let path = cmuxChildExitProbePath() else { return }
    var payload = cmuxLoadChildExitProbe(at: path)
    for (key, by) in increments {
        let current = Int(payload[key] ?? "") ?? 0
        payload[key] = String(current + by)
    }
    for (key, value) in updates {
        payload[key] = value
    }
    guard let out = try? JSONSerialization.data(withJSONObject: payload) else { return }
    try? out.write(to: URL(fileURLWithPath: path), options: .atomic)
}

private func cmuxScalarHex(_ value: String?) -> String {
    guard let value else { return "" }
    return value.unicodeScalars
        .map { String(format: "%04X", $0.value) }
        .joined(separator: ",")
}
#endif

private enum GhosttyPasteboardHelper {
    private static let selectionPasteboard = NSPasteboard(
        name: NSPasteboard.Name("com.mitchellh.ghostty.selection")
    )
    private static let utf8PlainTextType = NSPasteboard.PasteboardType("public.utf8-plain-text")
    private static let shellEscapeCharacters = "\\ ()[]{}<>\"'`!#$&;|*?\t"
    private static let objectReplacementCharacter = Character(UnicodeScalar(0xFFFC)!)

    static func pasteboard(for location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD:
            return .general
        case GHOSTTY_CLIPBOARD_SELECTION:
            return selectionPasteboard
        default:
            return nil
        }
    }

    static func stringContents(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           !urls.isEmpty {
            return urls
                .map { $0.isFileURL ? escapeForShell($0.path) : $0.absoluteString }
                .joined(separator: " ")
        }

        // Prefer the explicit UTF-8 plain-text type when available. On modern
        // macOS `.string` is aliased to `public.utf8-plain-text`, but legacy
        // pasteboard producers (or apps writing both types) can leave a
        // Latin-1/ASCII-truncated `.string` value alongside a clean UTF-8
        // entry; reading UTF-8 first preserves bytes >= 0x80 (Hangul,
        // Cyrillic, Qt-emitted non-ASCII). See cmux#3069 / #2756 / #2891.
        //
        // Skip an empty UTF-8 entry so a pathological producer that registers
        // utf8PlainTextType with an empty value but populates `.string`
        // doesn't cause us to return empty.
        if let value = pasteboard.string(forType: utf8PlainTextType), !value.isEmpty {
            return value
        }

        if let value = pasteboard.string(forType: .string) {
            return value
        }

        if hasImageData(in: pasteboard),
           let html = pasteboard.string(forType: .html),
           htmlHasNoVisibleText(html) {
            return nil
        }

        if let htmlText = attributedStringContents(from: pasteboard, type: .html, documentType: .html) {
            return htmlText
        }

        if let rtfText = attributedStringContents(from: pasteboard, type: .rtf, documentType: .rtf) {
            return rtfText
        }

        return attributedStringContents(from: pasteboard, type: .rtfd, documentType: .rtfd)
    }

    static func hasString(for location: ghostty_clipboard_e) -> Bool {
        guard let pasteboard = pasteboard(for: location) else { return false }
        let types = pasteboard.types ?? []
        if types.contains(.fileURL) || types.contains(utf8PlainTextType) || types.contains(.string)
            || types.contains(.html) || types.contains(.rtf) || types.contains(.rtfd) {
            return true
        }
        return hasImageData(in: pasteboard)
    }

    static func writeString(_ string: String, to location: ghostty_clipboard_e) {
        guard let pasteboard = pasteboard(for: location) else { return }
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    static func escapeForShell(_ value: String) -> String {
        var result = value
        for char in shellEscapeCharacters {
            result = result.replacingOccurrences(of: String(char), with: "\\\(char)")
        }
        return result
    }

    private static func attributedStringContents(
        from pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType,
        documentType: NSAttributedString.DocumentType
    ) -> String? {
        let attributed = attributedString(
            from: pasteboard,
            type: type,
            documentType: documentType
        )

        let sanitized = attributed?.string
            .split(separator: objectReplacementCharacter, omittingEmptySubsequences: false)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let sanitized, !sanitized.isEmpty else { return nil }
        return sanitized
    }

    private static func attributedString(
        from pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType,
        documentType: NSAttributedString.DocumentType
    ) -> NSAttributedString? {
        let data =
            pasteboard.data(forType: type)
            ?? pasteboard.string(forType: type)?.data(using: .utf8)
        guard let data else { return nil }

        return try? NSAttributedString(
            data: data,
            options: [
                .documentType: documentType,
                .characterEncoding: String.Encoding.utf8.rawValue
            ],
            documentAttributes: nil
        )
    }

    private static func rtfdAttachmentImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        guard let attributed = attributedString(
            from: pasteboard,
            type: .rtfd,
            documentType: .rtfd
        ) else { return nil }

        var result: (data: Data, fileExtension: String)?
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, stop in
            guard let attachment = value as? NSTextAttachment else { return }

            if let fileWrapper = attachment.fileWrapper,
               let data = fileWrapper.regularFileContents,
               let imageRepresentation = imageAttachmentRepresentation(
                data: data,
                preferredFilename: fileWrapper.preferredFilename
               ) {
                result = imageRepresentation
                stop.pointee = true
            }
        }

        return result
    }

    private static func imageAttachmentRepresentation(
        data: Data,
        preferredFilename: String?
    ) -> (data: Data, fileExtension: String)? {
        let pathExtension =
            (preferredFilename as NSString?)?.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        if let type = !pathExtension.isEmpty ? UTType(filenameExtension: pathExtension) : nil,
           type.conforms(to: .image),
           let fileExtension = type.preferredFilenameExtension ?? nonEmpty(pathExtension) {
            return (data, fileExtension)
        }

        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(imageSource) as String?,
              let type = UTType(typeIdentifier),
              type.conforms(to: .image),
              let fileExtension = type.preferredFilenameExtension else { return nil }
        return (data, fileExtension)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func hasImageData(in pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        if types.contains(.tiff) || types.contains(.png) {
            return true
        }

        return types.contains { type in
            guard let utType = UTType(type.rawValue) else { return false }
            return utType.conforms(to: .image)
        }
    }

    private static func directImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        if let pngData = pasteboard.data(forType: .png) {
            return (pngData, "png")
        }

        for type in pasteboard.types ?? [] {
            guard type != .png,
                  type != .tiff,
                  let utType = UTType(type.rawValue),
                  utType.conforms(to: .image),
                  let imageData = pasteboard.data(forType: type),
                  let fileExtension = utType.preferredFilenameExtension,
                  !fileExtension.isEmpty else { continue }
            return (imageData, fileExtension)
        }

        return nil
    }

    private static func htmlHasNoVisibleText(_ html: String) -> Bool {
        let withoutComments = html.replacingOccurrences(
            of: "<!--[\\s\\S]*?-->",
            with: " ",
            options: .regularExpression
        )
        let withoutTags = withoutComments.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        let normalized = withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty
    }

    /// When the clipboard contains only image data (or rich text that resolves to
    /// an attachment-only image), saves it as a temporary image file and returns the
    /// shell-escaped file path. Returns nil if the clipboard contains text or no image.
    static func saveClipboardImageIfNeeded(
        from pasteboard: NSPasteboard = .general,
        assumeNoText: Bool = false
    ) -> String? {
        if !assumeNoText && stringContents(from: pasteboard) != nil { return nil }

        let imageData: Data
        let fileExtension: String
        if let directImage = directImageRepresentation(in: pasteboard) {
            imageData = directImage.data
            fileExtension = directImage.fileExtension
        } else if let rtfdAttachment = rtfdAttachmentImageRepresentation(in: pasteboard) {
            imageData = rtfdAttachment.data
            fileExtension = rtfdAttachment.fileExtension
        } else {
            guard hasImageData(in: pasteboard),
                  let image = NSImage(pasteboard: pasteboard),
                  let tiffData = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiffData),
                  let pngData = bitmap.representation(using: .png, properties: [:]) else { return nil }
            imageData = pngData
            fileExtension = "png"
        }

        let maxClipboardImageSize = 10 * 1024 * 1024  // 10 MB
        guard imageData.count <= maxClipboardImageSize else {
#if DEBUG
            dlog("terminal.paste.image.rejected reason=tooLarge bytes=\(imageData.count)")
#endif
            return nil
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let timestamp = formatter.string(from: Date())
        let filename = "clipboard-\(timestamp)-\(UUID().uuidString.prefix(8)).\(fileExtension)"
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent(filename)

        do {
            try imageData.write(to: URL(fileURLWithPath: path))
        } catch {
#if DEBUG
            dlog("terminal.paste.image.writeFailed error=\(error.localizedDescription)")
#endif
            return nil
        }

        return escapeForShell(path)
    }
}

#if DEBUG
func cmuxPasteboardStringContentsForTesting(_ pasteboard: NSPasteboard) -> String? {
    GhosttyPasteboardHelper.stringContents(from: pasteboard)
}

func cmuxPasteboardImagePathForTesting(_ pasteboard: NSPasteboard) -> String? {
    GhosttyPasteboardHelper.saveClipboardImageIfNeeded(from: pasteboard)
}
#endif

enum TerminalOpenURLTarget: Equatable {
    case embeddedBrowser(URL)
    case external(URL)

    var url: URL {
        switch self {
        case let .embeddedBrowser(url), let .external(url):
            return url
        }
    }
}

enum GhosttyDefaultBackgroundUpdateScope: Int {
    case unscoped = 0
    case app = 1
    case surface = 2

    var logLabel: String {
        switch self {
        case .unscoped: return "unscoped"
        case .app: return "app"
        case .surface: return "surface"
        }
    }
}

/// Coalesces Ghostty background notifications so consumers only observe
/// the latest runtime background for a burst of updates.
final class GhosttyDefaultBackgroundNotificationDispatcher {
    private let coalescer: NotificationBurstCoalescer
    private let postNotification: ([AnyHashable: Any]) -> Void
    private var pendingUserInfo: [AnyHashable: Any]?
    private var pendingEventId: UInt64 = 0
    private var pendingSource: String = "unspecified"
    private let logEvent: ((String) -> Void)?

    init(
        delay: TimeInterval = 1.0 / 30.0,
        logEvent: ((String) -> Void)? = nil,
        postNotification: @escaping ([AnyHashable: Any]) -> Void = { userInfo in
            NotificationCenter.default.post(
                name: .ghosttyDefaultBackgroundDidChange,
                object: nil,
                userInfo: userInfo
            )
        }
    ) {
        coalescer = NotificationBurstCoalescer(delay: delay)
        self.logEvent = logEvent
        self.postNotification = postNotification
    }

    func signal(backgroundColor: NSColor, opacity: Double, eventId: UInt64, source: String) {
        let signalOnMain = { [self] in
            pendingEventId = eventId
            pendingSource = source
            pendingUserInfo = [
                GhosttyNotificationKey.backgroundColor: backgroundColor,
                GhosttyNotificationKey.backgroundOpacity: opacity,
                GhosttyNotificationKey.backgroundEventId: NSNumber(value: eventId),
                GhosttyNotificationKey.backgroundSource: source
            ]
            logEvent?(
                "bg notify queued id=\(eventId) source=\(source) color=\(backgroundColor.hexString()) opacity=\(String(format: "%.3f", opacity))"
            )
            coalescer.signal { [self] in
                guard let userInfo = pendingUserInfo else { return }
                let eventId = pendingEventId
                let source = pendingSource
                pendingUserInfo = nil
                logEvent?("bg notify flushed id=\(eventId) source=\(source)")
                logEvent?("bg notify posting id=\(eventId) source=\(source)")
                postNotification(userInfo)
                logEvent?("bg notify posted id=\(eventId) source=\(source)")
            }
        }

        if Thread.isMainThread {
            signalOnMain()
        } else {
            DispatchQueue.main.async(execute: signalOnMain)
        }
    }
}

func decodeTerminalOpenURL(_ bytes: Data) -> String? {
    // Preserve malformed internal schemes so Ghostty never opens them outside
    // c11. Other schemes retain the existing strict UTF-8 decoding behavior.
    let decoded = String(decoding: bytes, as: UTF8.self)
    return PanelLinkTarget.usesScheme(decoded) ? decoded : String(data: bytes, encoding: .utf8)
}

func resolveTerminalOpenURLTarget(_ rawValue: String) -> TerminalOpenURLTarget? {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    // Internal schemes are consumed by the native activation adapter. They are
    // never a web URL, file URL, or external application fallback.
    guard !PanelLinkTarget.usesScheme(trimmed) else { return nil }
    #if DEBUG
    dlog("link.resolve input=\(trimmed)")
    #endif
    guard !trimmed.isEmpty else {
        #if DEBUG
        dlog("link.resolve result=nil (empty)")
        #endif
        return nil
    }

    if NSString(string: trimmed).isAbsolutePath {
        #if DEBUG
        dlog("link.resolve result=external(absolutePath) url=\(trimmed)")
        #endif
        return .external(URL(fileURLWithPath: trimmed))
    }

    if let parsed = URL(string: trimmed),
       let scheme = parsed.scheme?.lowercased() {
        if scheme == "http" || scheme == "https" {
            guard BrowserInsecureHTTPSettings.normalizeHost(parsed.host ?? "") != nil else {
                #if DEBUG
                dlog("link.resolve result=external(invalidHost) url=\(parsed)")
                #endif
                return .external(parsed)
            }
            #if DEBUG
            dlog("link.resolve result=embeddedBrowser url=\(parsed)")
            #endif
            return .embeddedBrowser(parsed)
        }
        #if DEBUG
        dlog("link.resolve result=external(scheme=\(scheme)) url=\(parsed)")
        #endif
        return .external(parsed)
    }

    if let webURL = resolveBrowserNavigableURL(trimmed) {
        guard BrowserInsecureHTTPSettings.normalizeHost(webURL.host ?? "") != nil else {
            #if DEBUG
            dlog("link.resolve result=external(bareHost-invalidHost) url=\(webURL)")
            #endif
            return .external(webURL)
        }
        #if DEBUG
        dlog("link.resolve result=embeddedBrowser(bareHost) url=\(webURL)")
        #endif
        return .embeddedBrowser(webURL)
    }

    guard let fallback = URL(string: trimmed) else {
        #if DEBUG
        dlog("link.resolve result=nil (unparseable)")
        #endif
        return nil
    }
    #if DEBUG
    dlog("link.resolve result=external(fallback) url=\(fallback)")
    #endif
    return .external(fallback)
}

enum TerminalKeyboardCopyModeSelectionMove: String, Equatable {
    case left
    case right
    case up
    case down
    case pageUp = "page_up"
    case pageDown = "page_down"
    case home
    case end
    case beginningOfLine = "beginning_of_line"
    case endOfLine = "end_of_line"
}

enum TerminalKeyboardCopyModeAction: Equatable {
    case exit
    case startSelection
    case clearSelection
    case copyAndExit
    case copyLineAndExit
    case scrollLines(Int)
    case scrollPage(Int)
    case scrollHalfPage(Int)
    case scrollToTop
    case scrollToBottom
    case jumpToPrompt(Int)
    case startSearch
    case searchNext
    case searchPrevious
    case adjustSelection(TerminalKeyboardCopyModeSelectionMove)
}

struct TerminalKeyboardCopyModeInputState: Equatable {
    var countPrefix: Int?
    var pendingYankLine = false
    var pendingG = false

    mutating func reset() {
        countPrefix = nil
        pendingYankLine = false
        pendingG = false
    }
}

enum TerminalKeyboardCopyModeResolution: Equatable {
    case perform(TerminalKeyboardCopyModeAction, count: Int)
    case consume
}

private let terminalKeyboardCopyModeMaxCount = 9_999

private var terminalKeyboardCopyModeIndicatorText: String {
    String(localized: "ghostty.copy-mode.indicator", defaultValue: "vim")
}

private var terminalKeyTableIndicatorDefaultText: String {
    String(localized: "ghostty.key-table.indicator", defaultValue: "key table")
}

private var terminalKeyTableIndicatorAccessibilityLabel: String {
    String(localized: "ghostty.key-table.icon.accessibility", defaultValue: "Key table")
}

private func terminalKeyboardCopyModeClampCount(_ value: Int) -> Int {
    min(max(value, 1), terminalKeyboardCopyModeMaxCount)
}

private func terminalKeyTableIndicatorText(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    switch trimmed.lowercased() {
    case "", "set":
        return terminalKeyTableIndicatorDefaultText
    case "vi", "vim":
        return terminalKeyboardCopyModeIndicatorText
    default:
        let normalized = trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? terminalKeyTableIndicatorDefaultText : normalized
    }
}

func terminalKeyboardCopyModeInitialViewportRow(
    rows: Int,
    imePointY: Double,
    imeCellHeight: Double,
    topPadding: Double = 0
) -> Int {
    let clampedRows = max(rows, 1)
    guard imeCellHeight > 0 else { return clampedRows - 1 }

    // `ghostty_surface_ime_point` returns a top-origin Y coordinate at the
    // cursor baseline plus one cell-height. Convert that to a zero-based row.
    let estimatedRow = Int(floor(((imePointY - topPadding) / imeCellHeight) - 1))
    return max(0, min(clampedRows - 1, estimatedRow))
}

private func terminalKeyboardCopyModeNormalizedModifiers(
    _ modifierFlags: NSEvent.ModifierFlags
) -> NSEvent.ModifierFlags {
    modifierFlags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function, .capsLock])
}

private func terminalKeyboardCopyModeChars(
    _ charactersIgnoringModifiers: String?
) -> String {
    guard let scalar = charactersIgnoringModifiers?.unicodeScalars.first else {
        return ""
    }
    return String(scalar).lowercased()
}

func terminalKeyboardCopyModeShouldBypassForShortcut(modifierFlags: NSEvent.ModifierFlags) -> Bool {
    let normalized = terminalKeyboardCopyModeNormalizedModifiers(modifierFlags)
    return normalized.contains(.command)
}

func terminalKeyboardCopyModeAction(
    keyCode: UInt16,
    charactersIgnoringModifiers: String?,
    modifierFlags: NSEvent.ModifierFlags,
    hasSelection: Bool
) -> TerminalKeyboardCopyModeAction? {
    let normalized = terminalKeyboardCopyModeNormalizedModifiers(modifierFlags)
    let chars = terminalKeyboardCopyModeChars(charactersIgnoringModifiers)

    if keyCode == 53 { // Escape
        return .exit
    }

    switch keyCode {
    case 126: // Up
        return hasSelection ? .adjustSelection(.up) : .scrollLines(-1)
    case 125: // Down
        return hasSelection ? .adjustSelection(.down) : .scrollLines(1)
    case 123: // Left
        return hasSelection ? .adjustSelection(.left) : nil
    case 124: // Right
        return hasSelection ? .adjustSelection(.right) : nil
    case 116: // Page Up
        return hasSelection ? .adjustSelection(.pageUp) : .scrollPage(-1)
    case 121: // Page Down
        return hasSelection ? .adjustSelection(.pageDown) : .scrollPage(1)
    case 115: // Home
        return hasSelection ? .adjustSelection(.home) : .scrollToTop
    case 119: // End
        return hasSelection ? .adjustSelection(.end) : .scrollToBottom
    default:
        break
    }

    if normalized == [.control] {
        if chars == "u" || chars == "\u{15}" {
            return hasSelection ? .adjustSelection(.pageUp) : .scrollHalfPage(-1)
        }
        if chars == "d" || chars == "\u{04}" {
            return hasSelection ? .adjustSelection(.pageDown) : .scrollHalfPage(1)
        }
        if chars == "b" || chars == "\u{02}" {
            return hasSelection ? .adjustSelection(.pageUp) : .scrollPage(-1)
        }
        if chars == "f" || chars == "\u{06}" {
            return hasSelection ? .adjustSelection(.pageDown) : .scrollPage(1)
        }
        if chars == "y" || chars == "\u{19}" {
            return hasSelection ? .adjustSelection(.up) : .scrollLines(-1)
        }
        if chars == "e" || chars == "\u{05}" {
            return hasSelection ? .adjustSelection(.down) : .scrollLines(1)
        }
        return nil
    }

    guard normalized.isEmpty || normalized == [.shift] else { return nil }

    switch chars {
    case "q":
        return .exit
    case "v":
        return hasSelection ? .clearSelection : .startSelection
    case "y":
        if normalized == [.shift], !hasSelection {
            return .copyLineAndExit
        }
        return hasSelection ? .copyAndExit : nil
    case "j":
        return hasSelection ? .adjustSelection(.down) : .scrollLines(1)
    case "k":
        return hasSelection ? .adjustSelection(.up) : .scrollLines(-1)
    case "h":
        return hasSelection ? .adjustSelection(.left) : nil
    case "l":
        return hasSelection ? .adjustSelection(.right) : nil
    case "g":
        if normalized == [.shift] {
            return hasSelection ? .adjustSelection(.end) : .scrollToBottom
        }
        // Bare "g" is a prefix key (e.g. gg); handled in resolve.
        return nil
    case "0", "^":
        return hasSelection ? .adjustSelection(.beginningOfLine) : nil
    case "$", "4":
        guard chars == "$" || normalized == [.shift] else { return nil }
        return hasSelection ? .adjustSelection(.endOfLine) : nil
    case "{", "[":
        guard chars == "{" || normalized == [.shift] else { return nil }
        return .jumpToPrompt(-1)
    case "}", "]":
        guard chars == "}" || normalized == [.shift] else { return nil }
        return .jumpToPrompt(1)
    case "/":
        return .startSearch
    case "n":
        return normalized == [.shift] ? .searchPrevious : .searchNext
    default:
        return nil
    }
}

func terminalKeyboardCopyModeResolve(
    keyCode: UInt16,
    charactersIgnoringModifiers: String?,
    modifierFlags: NSEvent.ModifierFlags,
    hasSelection: Bool,
    state: inout TerminalKeyboardCopyModeInputState
) -> TerminalKeyboardCopyModeResolution {
    let normalized = terminalKeyboardCopyModeNormalizedModifiers(modifierFlags)
    let chars = terminalKeyboardCopyModeChars(charactersIgnoringModifiers)

    if keyCode == 53 { // Escape
        state.reset()
        return .perform(.exit, count: 1)
    }

    if state.pendingYankLine {
        if chars == "y", normalized.isEmpty || normalized == [.shift] {
            let count = terminalKeyboardCopyModeClampCount(state.countPrefix ?? 1)
            state.reset()
            return .perform(.copyLineAndExit, count: count)
        }
        // Only `yy`/`Y` are supported as line-yank operators, so cancel the
        // pending yank and treat this key as a fresh command.
        state.pendingYankLine = false
    }

    if state.pendingG {
        if chars == "g", normalized.isEmpty {
            let count = terminalKeyboardCopyModeClampCount(state.countPrefix ?? 1)
            let action: TerminalKeyboardCopyModeAction = hasSelection ? .adjustSelection(.home) : .scrollToTop
            state.reset()
            return .perform(action, count: count)
        }
        // Not `gg`, cancel and treat as fresh command.
        state.pendingG = false
    }

    if normalized.isEmpty,
       let scalar = chars.unicodeScalars.first,
       scalar.isASCII,
       scalar.value >= 48,
       scalar.value <= 57 {
        let digit = Int(scalar.value - 48)
        if digit == 0 {
            if let currentCount = state.countPrefix {
                state.countPrefix = terminalKeyboardCopyModeClampCount(currentCount * 10)
                return .consume
            }
        } else {
            let currentCount = state.countPrefix ?? 0
            state.countPrefix = terminalKeyboardCopyModeClampCount((currentCount * 10) + digit)
            return .consume
        }
    }

    if !hasSelection, chars == "y", normalized.isEmpty {
        state.pendingYankLine = true
        return .consume
    }

    if chars == "g", normalized.isEmpty {
        state.pendingG = true
        return .consume
    }

    guard let action = terminalKeyboardCopyModeAction(
        keyCode: keyCode,
        charactersIgnoringModifiers: charactersIgnoringModifiers,
        modifierFlags: modifierFlags,
        hasSelection: hasSelection
    ) else {
        state.reset()
        return .consume
    }

    let count = terminalKeyboardCopyModeClampCount(state.countPrefix ?? 1)
    state.reset()
    return .perform(action, count: count)
}

/// One queued main turn, retaining only the newest scalar callback payload.
/// Clear admission before applying: a native bounded drain can wake us again
/// while the current turn is still executing. Never call native/UI code locked.
final class GhosttyCallbackCoalescer<Value> {
    private let lock = NSLock()
    private var pending: Value?
    private var queued = false
    private let schedule: (@escaping () -> Void) -> Void
#if DEBUG
    struct Stats: Codable {
        var requests = 0
        var enqueued = 0
        var drained = 0
        var pending = 0
        var maxPending = 0
    }
    private var stats = Stats()

    func debugStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }
#endif

    init(schedule: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.schedule = schedule
    }

    func submit(_ value: Value, apply: @escaping (Value) -> Void) {
        lock.lock()
        pending = value
#if DEBUG
        stats.requests += 1
#endif
        guard !queued else {
            lock.unlock()
            return
        }
        queued = true
#if DEBUG
        stats.enqueued += 1
        stats.pending += 1
        stats.maxPending = max(stats.maxPending, stats.pending)
#endif
        lock.unlock()

        schedule { [self] in
            lock.lock()
            let value = pending
            pending = nil
            queued = false
#if DEBUG
            stats.pending -= 1
            stats.drained += 1
#endif
            lock.unlock()
            if let value { apply(value) }
        }
    }
}

final class GhosttySurfaceCallbackContext {
    weak var surfaceView: GhosttyNSView?
    weak var terminalSurface: TerminalSurface?
    let surfaceId: UUID
    let scrollbarUpdates = GhosttyCallbackCoalescer<GhosttyScrollbar>()
    private let cellSizeUpdates = GhosttyCallbackCoalescer<CGSize>()
    private let linkHoverUpdates = GhosttyCallbackCoalescer<String>()

    init(surfaceView: GhosttyNSView, terminalSurface: TerminalSurface) {
        self.surfaceView = surfaceView
        self.terminalSurface = terminalSurface
        self.surfaceId = terminalSurface.id
    }

    var workspaceId: UUID? {
        terminalSurface?.workspaceId ?? surfaceView?.workspaceId
    }

    var runtimeSurface: ghostty_surface_t? {
        terminalSurface?.surface ?? surfaceView?.terminalSurface?.surface
    }

    /// Each native runtime gets a new context, even when its Swift view survives.
    /// Resolve weak targets only on main, after the native callback has returned.
    private var currentSurfaceView: GhosttyNSView? {
        precondition(Thread.isMainThread)
        guard let terminalSurface,
              terminalSurface.surfaceCallbackContext?.takeUnretainedValue() === self,
              let surfaceView,
              surfaceView.terminalSurface === terminalSurface else { return nil }
        return surfaceView
    }

    func enqueueScrollbarUpdate(_ scrollbar: GhosttyScrollbar) {
        scrollbarUpdates.submit(scrollbar) { [weak self] scrollbar in
            guard let surfaceView = self?.currentSurfaceView else { return }
            surfaceView.scrollbar = scrollbar
            surfaceView.terminalSurface?.noteScrollbar(total: scrollbar.total, len: scrollbar.len)
            NotificationCenter.default.post(
                name: .ghosttyDidUpdateScrollbar,
                object: surfaceView,
                userInfo: [GhosttyNotificationKey.scrollbar: scrollbar]
            )
        }
    }

    func enqueueLinkHover(_ href: String) {
        // Ghostty can call this with its renderer mutex held. Copy the payload
        // at the callback and resolve native titles only after returning.
        linkHoverUpdates.submit(href) { [weak self] href in
            self?.currentSurfaceView?.updatePanelLinkPreview(href)
        }
    }

    func updateCellSize(_ cellSize: CGSize) {
        // Surface.init reports this synchronously, before Swift receives the
        // native surface pointer. Preserve that main-thread initialization order.
        if Thread.isMainThread {
            applyCellSize(cellSize)
        } else {
            cellSizeUpdates.submit(cellSize) { [weak self] in self?.applyCellSize($0) }
        }
    }

    private func applyCellSize(_ cellSize: CGSize) {
        guard let surfaceView = currentSurfaceView else { return }
        surfaceView.cellSize = cellSize
        NotificationCenter.default.post(
            name: .ghosttyDidUpdateCellSize,
            object: surfaceView,
            userInfo: [GhosttyNotificationKey.cellSize: cellSize]
        )
    }
}

// Minimal Ghostty wrapper for terminal rendering
// This uses libghostty (GhosttyKit.xcframework) for actual terminal emulation

// MARK: - Ghostty App Singleton

class GhosttyApp {
    #if DEBUG
    private static let liveShared = GhosttyApp()
    private static let configFreeFixtureLock = NSLock()
    nonisolated(unsafe) private static var configFreeFixture: GhosttyApp?
    static var shared: GhosttyApp {
        configFreeFixtureLock.lock()
        let fixture = configFreeFixture
        configFreeFixtureLock.unlock()
        return fixture ?? liveShared
    }

    /// Model recovery tests need AppKit views, but never an operator's
    /// Ghostty configuration or a native app. Reset preserves the lazy live
    /// singleton: installing or removing this fixture never initializes it.
    @MainActor
    static func installConfigFreeFixtureForTesting() -> @MainActor () -> Void {
        configFreeFixtureLock.lock()
        let previous = configFreeFixture
        configFreeFixture = GhosttyApp(configFreeFixture: ())
        configFreeFixtureLock.unlock()
        return {
            Self.configFreeFixtureLock.lock()
            Self.configFreeFixture = previous
            Self.configFreeFixtureLock.unlock()
        }
    }
    #else
    static let shared = GhosttyApp()
    #endif
    private static let releaseBundleIdentifier = C11Identity.releaseBundleIdentifier
    private static let backgroundLogTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private(set) var app: ghostty_app_t?
    private let tickRequests = GhosttyCallbackCoalescer<Void>()
    private(set) var config: ghostty_config_t?
    private(set) var defaultBackgroundColor: NSColor = .windowBackgroundColor
    private(set) var defaultBackgroundOpacity: Double = 1.0
    /// [TextBox] Foreground color derived from the active Ghostty theme.
    /// Mirrors `defaultBackgroundColor`; consumed by `TextBoxInputContainer`
    /// for text/border/insertion-point styling that matches the terminal.
    private(set) var defaultForegroundColor: NSColor = .textColor
    private static func resolveBackgroundLogURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicitPath = c11Env("C11_DEBUG_BG_LOG", in: environment),
           !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: explicitPath)
        }

        if let debugLogPath = c11Env("C11_DEBUG_LOG", in: environment),
           !debugLogPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let baseURL = URL(fileURLWithPath: debugLogPath)
            let extensionSeparatorIndex = baseURL.lastPathComponent.lastIndex(of: ".")
            let stem = extensionSeparatorIndex.map { String(baseURL.lastPathComponent[..<$0]) } ?? baseURL.lastPathComponent
            let bgName = "\(stem)-bg.log"
            return baseURL.deletingLastPathComponent().appendingPathComponent(bgName)
        }

        // c11's per-user folder, never shared /tmp (C11H-364 L21).
        return URL(fileURLWithPath: C11UserRuntime.logPath("cmux-bg.log"))
    }

    let backgroundLogEnabled: Bool

    private static func resolveBackgroundLogEnabled() -> Bool {
        if c11Env("C11_DEBUG_BG", in: ProcessInfo.processInfo.environment) == "1" {
            return true
        }
        if c11Env("C11_DEBUG_LOG", in: ProcessInfo.processInfo.environment) != nil {
            return true
        }
        if ProcessInfo.processInfo.environment["GHOSTTYTABS_DEBUG_BG"] == "1" {
            return true
        }
        if UserDefaults.standard.bool(forKey: "cmuxDebugBG") {
            return true
        }
        return UserDefaults.standard.bool(forKey: "GhosttyTabsDebugBG")
    }
    private let backgroundLogURL = GhosttyApp.resolveBackgroundLogURL()
    private let backgroundLogStartUptime = ProcessInfo.processInfo.systemUptime
    private let backgroundLogLock = NSLock()
    private var backgroundLogSequence: UInt64 = 0
    private var appObservers: [NSObjectProtocol] = []
    private var bellAudioSound: NSSound?
    private var backgroundEventCounter: UInt64 = 0
    private var defaultBackgroundUpdateScope: GhosttyDefaultBackgroundUpdateScope = .unscoped
    private var defaultBackgroundScopeSource: String = "initialize"
    private var lastAppearanceColorScheme: GhosttyConfig.ColorSchemePreference?
    private lazy var defaultBackgroundNotificationDispatcher: GhosttyDefaultBackgroundNotificationDispatcher =
        // Theme chrome should track terminal theme changes in the same frame.
        // Keep coalescing semantics, but flush in the next main turn instead of waiting ~1 frame.
        GhosttyDefaultBackgroundNotificationDispatcher(delay: 0, logEvent: { [weak self] message in
            guard let self, self.backgroundLogEnabled else { return }
            self.logBackground(message)
        })

    // Scroll lag tracking
    private(set) var isScrolling = false
    private var scrollLagSampleCount = 0
    private var scrollLagTotalMs: Double = 0
    private var scrollLagMaxMs: Double = 0
    private let scrollLagThresholdMs: Double = 40
    private let scrollLagMinimumSamples = 8
    private let scrollLagMinimumAverageMs: Double = 12
    private let scrollLagReportCooldownSeconds: TimeInterval = 300
    private var lastScrollLagReportUptime: TimeInterval?
    private var scrollEndTimer: DispatchWorkItem?

    func markScrollActivity(hasMomentum: Bool, momentumEnded: Bool) {
        // Cancel any pending scroll-end timer
        scrollEndTimer?.cancel()
        scrollEndTimer = nil

        if momentumEnded {
            // Trackpad momentum ended - scrolling is done
            endScrollSession()
        } else if hasMomentum {
            // Trackpad scrolling with momentum - wait for momentum to end
            isScrolling = true
        } else {
            // Mouse wheel or non-momentum scroll - use timeout
            isScrolling = true
            let timer = DispatchWorkItem { [weak self] in
                self?.endScrollSession()
            }
            scrollEndTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: timer)
        }
    }

    private func endScrollSession() {
        guard isScrolling else { return }
        isScrolling = false

        // Report accumulated lag stats if any exceeded threshold
        if scrollLagSampleCount > 0 {
            let avgLag = scrollLagTotalMs / Double(scrollLagSampleCount)
            let maxLag = scrollLagMaxMs
            let samples = scrollLagSampleCount
            let threshold = scrollLagThresholdMs
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if Self.shouldCaptureScrollLagEvent(
                samples: samples,
                averageMs: avgLag,
                maxMs: maxLag,
                thresholdMs: threshold,
                minimumSamples: scrollLagMinimumSamples,
                minimumAverageMs: scrollLagMinimumAverageMs,
                nowUptime: nowUptime,
                lastReportedUptime: lastScrollLagReportUptime,
                cooldown: scrollLagReportCooldownSeconds
            ) {
                if TelemetrySettings.enabledForCurrentLaunch {
                    SentrySDK.capture(message: "Scroll lag detected") { scope in
                        scope.setLevel(.warning)
                        scope.setContext(value: [
                            "samples": samples,
                            "avg_ms": String(format: "%.2f", avgLag),
                            "max_ms": String(format: "%.2f", maxLag),
                            "threshold_ms": threshold
                        ], key: "scroll_lag")
                    }
                }
                lastScrollLagReportUptime = nowUptime
            }
            // Reset stats
            scrollLagSampleCount = 0
            scrollLagTotalMs = 0
            scrollLagMaxMs = 0
        }
    }

    private init() {
        backgroundLogEnabled = Self.resolveBackgroundLogEnabled()
        initializeGhostty()
    }

    #if DEBUG
    private init(configFreeFixture: Void) {
        backgroundLogEnabled = false
    }
    #endif

    #if DEBUG
    private static let initLogPath = C11UserRuntime.logPath("cmux-ghostty-init.log")

    private static func initLog(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        C11UserRuntime.appendLog(Data(line.utf8), to: initLogPath)
    }

    private static func dumpConfigDiagnostics(_ config: ghostty_config_t, label: String) {
        let count = Int(ghostty_config_diagnostics_count(config))
        guard count > 0 else {
            initLog("ghostty diagnostics (\(label)): none")
            return
        }
        initLog("ghostty diagnostics (\(label)): count=\(count)")
        for i in 0..<count {
            let diag = ghostty_config_get_diagnostic(config, UInt32(i))
            let msg = diag.message.flatMap { String(cString: $0) } ?? "(null)"
            initLog("  [\(i)] \(msg)")
        }
    }
    #endif

    private func initializeGhostty() {
        // Ensure TUI apps can use colors even if NO_COLOR is set in the launcher env.
        if getenv("NO_COLOR") != nil {
            unsetenv("NO_COLOR")
        }

        // Initialize Ghostty library first
        let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        if result != GHOSTTY_SUCCESS {
            print("Failed to initialize ghostty: \(result)")
            return
        }

        // Load config
        guard let primaryConfig = ghostty_config_new() else {
            print("Failed to create ghostty config")
            return
        }

        // Load default config (includes user config). If this fails hard (e.g. due to
        // invalid user config), ghostty_app_new may return nil; we fall back below.
        loadDefaultConfigFilesWithLegacyFallback(primaryConfig)
        updateDefaultBackground(from: primaryConfig, source: "initialize.primaryConfig")

        // Create runtime config with callbacks
        var runtimeConfig = ghostty_runtime_config_s()
        runtimeConfig.userdata = Unmanaged.passUnretained(self).toOpaque()
        runtimeConfig.supports_selection_clipboard = true
        runtimeConfig.wakeup_cb = { userdata in
            guard let userdata else { return }
            Unmanaged<GhosttyApp>.fromOpaque(userdata).takeUnretainedValue().scheduleTick()
        }
        runtimeConfig.action_cb = { app, target, action in
            return GhosttyApp.shared.handleAction(target: target, action: action)
        }
        runtimeConfig.read_clipboard_cb = { userdata, location, state in
            // Read clipboard. The gate decides from the request's kind before
            // anything reads the pasteboard: an OSC 52 read is answered only
            // under `clipboard-read = allow` (C11H-372).
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata),
                  let surface = callbackContext.runtimeSurface, let state else { return }

            let kind = GhosttyClipboardGate.RequestKind(request: state)
            let clipboardRead = GhosttyApp.shared.clipboardReadAccess()
            guard let answer = GhosttyClipboardGate.answerRead(kind: kind, clipboardRead: clipboardRead, readPasteboard: { allowImageFallback in
                let pasteboard = GhosttyPasteboardHelper.pasteboard(for: location)
                var value = pasteboard.flatMap { GhosttyPasteboardHelper.stringContents(from: $0) } ?? ""

                // When clipboard has only image data (e.g. screenshot), save as temp
                // PNG and paste the file path so CLI tools can receive images.
                if value.isEmpty, allowImageFallback,
                   let imagePath = pasteboard.flatMap({
                       GhosttyPasteboardHelper.saveClipboardImageIfNeeded(from: $0, assumeNoText: true)
                   })
                {
                    value = imagePath
                }
                return value
            }) else { return }
            if kind == .osc52Read, answer == .refused {
                GhosttyClipboardGate.logRefusal("osc52_read_refused", panel: callbackContext.surfaceId,
                                                setting: clipboardRead)
            }

            if kind == .paste, let terminal = callbackContext.terminalSurface,
               terminal.consumeHCClipboardPaste(answer.text, native: surface, request: state) { return }

            answer.text.withCString { ptr in
                ghostty_surface_complete_clipboard_request(surface, ptr, state, answer.confirmed)
            }
        }
        runtimeConfig.confirm_read_clipboard_cb = { userdata, content, state, request in
            // Ghostty asks after an unsafe paste or an OSC 52 read under
            // `clipboard-read = ask`. The gate never confirms a read's content.
            guard let content, let state else { return }
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata),
                  let surface = callbackContext.runtimeSurface else { return }

            let kind = GhosttyClipboardGate.RequestKind(request)
            guard let answer = GhosttyClipboardGate.answerConfirm(kind: kind, content: String(cString: content))
            else { return }
            if kind == .osc52Read {
                GhosttyClipboardGate.logRefusal("osc52_read_confirm_refused", panel: callbackContext.surfaceId,
                                                setting: GhosttyApp.shared.clipboardReadAccess())
            }
            answer.text.withCString { ptr in
                ghostty_surface_complete_clipboard_request(surface, ptr, state, answer.confirmed)
            }
        }
        runtimeConfig.write_clipboard_cb = { userdata, location, content, len, confirm in
            // Write clipboard. `confirm` is Ghostty's `clipboard-write = ask`
            // on an OSC 52 write; c11 has no prompt, so nothing is written.
            guard let content = content, len > 0 else { return }
            let buffer = UnsafeBufferPointer(start: content, count: Int(len))
            let items: [(mime: String?, data: String)] = buffer.compactMap { item in
                guard let dataPtr = item.data else { return nil }
                return (mime: item.mime.map { String(cString: $0) }, data: String(cString: dataPtr))
            }
            guard let text = GhosttyClipboardGate.textToWrite(items: items, confirm: confirm) else {
                if confirm {
                    GhosttyClipboardGate.logRefusal("osc52_write_refused",
                                                    panel: GhosttyApp.callbackContext(from: userdata)?.surfaceId,
                                                    setting: .ask)
                }
                return
            }
            GhosttyPasteboardHelper.writeString(text, to: location)
        }
        runtimeConfig.close_surface_cb = { userdata, needsConfirmClose in
            guard let callbackContext = GhosttyApp.callbackContext(from: userdata) else { return }
            let callbackSurfaceId = callbackContext.surfaceId
            let callbackWorkspaceId = callbackContext.workspaceId

#if DEBUG
            cmuxWriteChildExitProbe(
                [
                    "probeCloseSurfaceNeedsConfirm": needsConfirmClose ? "1" : "0",
                    "probeCloseSurfaceTabId": callbackWorkspaceId?.uuidString ?? "",
                    "probeCloseSurfaceSurfaceId": callbackSurfaceId.uuidString,
                ],
                increments: ["probeCloseSurfaceCbCount": 1]
            )
#endif

            DispatchQueue.main.async {
                guard let app = AppDelegate.shared else { return }
                // Close requests must be resolved by the callback's workspace/surface IDs only.
                // If the mapping is already gone (duplicate/stale callback), ignore it.
                if let callbackWorkspaceId,
                   let manager = app.workspaceManagerFor(workspaceId: callbackWorkspaceId) ?? app.workspaceManager,
                   let workspace = manager.workspaces.first(where: { $0.id == callbackWorkspaceId }),
                   workspace.panels[callbackSurfaceId] != nil {
                    if workspace.ghosttyCloseNeedsConfirm(panelId: callbackSurfaceId, ghosttyNeedsConfirm: needsConfirmClose) {
                        manager.closeRuntimeSurfaceWithConfirmation(
                            workspaceId: callbackWorkspaceId,
                            surfaceId: callbackSurfaceId
                        )
                    } else {
                        manager.closeRuntimeSurface(
                            workspaceId: callbackWorkspaceId,
                            surfaceId: callbackSurfaceId
                        )
                    }
                }
            }
        }

        // Create app
        if let created = ghostty_app_new(&runtimeConfig, primaryConfig) {
            self.app = created
            self.config = primaryConfig
        } else {
            #if DEBUG
            Self.initLog("ghostty_app_new(primary) failed; attempting fallback config")
            Self.dumpConfigDiagnostics(primaryConfig, label: "primary")
            #endif

            // If the user config is invalid, prefer a minimal fallback configuration so
            // cmux still launches with working terminals.
            ghostty_config_free(primaryConfig)

            guard let fallbackConfig = ghostty_config_new() else {
                print("Failed to create ghostty fallback config")
                return
            }

            ghostty_config_finalize(fallbackConfig)
            updateDefaultBackground(from: fallbackConfig, source: "initialize.fallbackConfig")

            guard let created = ghostty_app_new(&runtimeConfig, fallbackConfig) else {
                #if DEBUG
                Self.initLog("ghostty_app_new(fallback) failed")
                Self.dumpConfigDiagnostics(fallbackConfig, label: "fallback")
                #endif
                print("Failed to create ghostty app")
                ghostty_config_free(fallbackConfig)
                return
            }

            self.app = created
            self.config = fallbackConfig
        }

        // Notify observers that a usable config is available (initial load).
        lastAppearanceColorScheme = GhosttyConfig.currentColorSchemePreference()
        NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)

        #if os(macOS)
        if let app {
            ghostty_app_set_focus(app, NSApp.isActive)
        }

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, true)
        })

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let app = self?.app else { return }
            ghostty_app_set_focus(app, false)
        })

        #endif
    }

    private func loadDefaultConfigFilesWithLegacyFallback(_ config: ghostty_config_t) {
        ghostty_config_load_default_files(config)
        loadLegacyGhosttyConfigIfNeeded(config)
        ghostty_config_load_recursive_files(config)
        loadCmuxAppSupportGhosttyConfigIfNeeded(config)
        loadCJKFontFallbackIfNeeded(config)
        loadPanelLinkPreviewConfig(config)
        ghostty_config_finalize(config)
    }

    private func loadPanelLinkPreviewConfig(_ config: ghostty_config_t) {
        // Force callbacks for bare URLs as well as OSC 8: the true-destination
        // preview is a security control against misleading terminal labels.
        // The C API has no load-from-string entry point, hence this temporary
        // file. c11 presents only internal destinations and never writes the
        // operator's Ghostty configuration or changes general URL preview UI.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-link-preview-\(UUID().uuidString).conf")
        do {
            try "link-previews = true\n".write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }
            url.path.withCString { ghostty_config_load_file(config, $0) }
        } catch {
            #if DEBUG
            Self.initLog("failed to enable internal link previews: \(error)")
            #endif
        }
    }

    /// When the user has not configured `font-codepoint-map` for CJK ranges,
    /// Ghostty's `CTFontCollection` scoring may pick an inappropriate fallback
    /// font for Hiragana, Katakana, and CJK symbols. The scoring prioritizes
    /// monospace fonts, so decorative fonts with monospace attributes (e.g.
    /// AB_appare from Adobe CC, or LingWai) can be selected depending on what
    /// is installed. This injects a sensible default based on the system's
    /// preferred languages.
    ///
    /// See: https://github.com/manaflow-ai/cmux/pull/1017
    private func loadCJKFontFallbackIfNeeded(_ config: ghostty_config_t) {
        if Self.userConfigContainsCJKCodepointMap() { return }

        guard let mappings = Self.cjkFontMappings() else { return }

        let lines = mappings.map { range, font in
            "font-codepoint-map = \(range)=\(font)"
        }.joined(separator: "\n")

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-cjk-font-fallback-\(UUID().uuidString).conf")
        do {
            try lines.write(to: tmpURL, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            tmpURL.path.withCString { path in
                ghostty_config_load_file(config, path)
            }
        } catch {
            #if DEBUG
            Self.initLog("failed to write CJK font fallback config: \(error)")
            #endif
        }
    }

    /// Unicode ranges shared by all CJK languages (Han ideographs, symbols, fullwidth forms).
    private static let sharedCJKRanges = [
        "U+3000-U+303F",  // CJK Symbols and Punctuation
        "U+4E00-U+9FFF",  // CJK Unified Ideographs
        "U+F900-U+FAFF",  // CJK Compatibility Ideographs
        "U+FF00-U+FFEF",  // Halfwidth and Fullwidth Forms
        "U+3400-U+4DBF",  // CJK Unified Ideographs Extension A
    ]

    /// Unicode ranges specific to Japanese (kana).
    private static let japaneseRanges = [
        "U+3040-U+309F",  // Hiragana
        "U+30A0-U+30FF",  // Katakana
    ]

    /// Unicode ranges specific to Korean (Hangul).
    private static let koreanRanges = [
        "U+AC00-U+D7AF",  // Hangul Syllables
        "U+1100-U+11FF",  // Hangul Jamo
    ]

    /// Returns (range, font) pairs for CJK font fallback based on the system's
    /// preferred languages, or nil if no CJK language is detected. Each language
    /// only maps its own script ranges to avoid assigning glyphs to a font that
    /// lacks coverage (e.g. Hangul to Hiragino Sans).
    static func cjkFontMappings(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [(String, String)]? {
        var mappings: [(String, String)] = []
        var coveredShared = false

        for lang in preferredLanguages {
            let lower = lang.lowercased()
            let font: String
            var langRanges: [String] = []

            if lower.hasPrefix("ja") {
                font = "Hiragino Sans"
                langRanges = japaneseRanges
            } else if lower.hasPrefix("ko") {
                font = "Apple SD Gothic Neo"
                langRanges = koreanRanges
            } else if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
                font = "PingFang TC"
            } else if lower.hasPrefix("zh") {
                font = "PingFang SC"
            } else {
                continue
            }

            if !coveredShared {
                for range in sharedCJKRanges {
                    mappings.append((range, font))
                }
                coveredShared = true
            }

            for range in langRanges {
                mappings.append((range, font))
            }
        }

        return mappings.isEmpty ? nil : mappings
    }

    /// Checks whether the user's Ghostty config files already contain
    /// a `font-codepoint-map` entry covering CJK ranges. Also checks
    /// application-support config paths that cmux may load at runtime.
    static func userConfigContainsCJKCodepointMap(
        configPaths: [String] = defaultCJKScanPaths()
    ) -> Bool {
        var visited = Set<String>()
        for rawPath in configPaths {
            let path = NSString(string: rawPath).expandingTildeInPath
            if Self.configFileContainsCodepointMap(atPath: path, visited: &visited) {
                return true
            }
        }
        return false
    }

    /// Returns the default set of config paths to scan for existing
    /// `font-codepoint-map` entries. Includes both the standard Ghostty
    /// config locations and any app-support paths that cmux may load.
    private static func defaultCJKScanPaths() -> [String] {
        var paths = [
            "~/.config/ghostty/config",
            "~/.config/ghostty/config.ghostty",
            "~/Library/Application Support/com.mitchellh.ghostty/config",
            "~/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
        ]
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            let releaseDir = appSupport.appendingPathComponent(releaseBundleIdentifier)
            paths.append(releaseDir.appendingPathComponent("config").path)
            paths.append(releaseDir.appendingPathComponent("config.ghostty").path)

            if let bundleId = Bundle.main.bundleIdentifier, bundleId != releaseBundleIdentifier {
                let currentDir = appSupport.appendingPathComponent(bundleId)
                paths.append(currentDir.appendingPathComponent("config").path)
                paths.append(currentDir.appendingPathComponent("config.ghostty").path)
            }
        }
        return paths
    }

    /// Scans a single config file (and any files it includes) for
    /// `font-codepoint-map` entries. Tracks visited paths to prevent
    /// infinite recursion on cyclic includes.
    private static func configFileContainsCodepointMap(
        atPath path: String,
        visited: inout Set<String>
    ) -> Bool {
        let resolved = (path as NSString).standardizingPath
        guard !visited.contains(resolved) else { return false }
        visited.insert(resolved)

        guard let contents = try? String(contentsOfFile: resolved, encoding: .utf8) else {
            return false
        }
        let parentDir = (resolved as NSString).deletingLastPathComponent

        for line in contents.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("font-codepoint-map") {
                return true
            }
            if trimmed.hasPrefix("config-file") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    var includePath = parts[1]
                        .trimmingCharacters(in: .whitespaces)
                    // Ghostty supports optional includes with a trailing '?'
                    if includePath.hasSuffix("?") {
                        includePath.removeLast()
                    }
                    includePath = includePath
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let expanded = NSString(string: includePath).expandingTildeInPath
                    let absolute = (expanded as NSString).isAbsolutePath
                        ? expanded
                        : (parentDir as NSString).appendingPathComponent(expanded)
                    if configFileContainsCodepointMap(atPath: absolute, visited: &visited) {
                        return true
                    }
                }
            }
        }
        return false
    }

    static func shouldLoadLegacyGhosttyConfig(
        newConfigFileSize: Int?,
        legacyConfigFileSize: Int?
    ) -> Bool {
        guard let newConfigFileSize, newConfigFileSize == 0 else { return false }
        guard let legacyConfigFileSize, legacyConfigFileSize > 0 else { return false }
        return true
    }

    static func cmuxAppSupportConfigURLs(
        currentBundleIdentifier: String?,
        appSupportDirectory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        guard let currentBundleIdentifier, !currentBundleIdentifier.isEmpty else { return [] }

        func existingConfigURLs(for bundleIdentifier: String) -> [URL] {
            let directory = appSupportDirectory.appendingPathComponent(bundleIdentifier, isDirectory: true)
            return [
                directory.appendingPathComponent("config", isDirectory: false),
                directory.appendingPathComponent("config.ghostty", isDirectory: false)
            ].filter { url in
                guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                      let type = attrs[.type] as? FileAttributeType,
                      type == .typeRegular,
                      let size = attrs[.size] as? NSNumber else {
                    return false
                }
                return size.intValue > 0
            }
        }

        let currentURLs = existingConfigURLs(for: currentBundleIdentifier)
        if !currentURLs.isEmpty {
            return currentURLs
        }
        if SocketControlSettings.isDebugLikeBundleIdentifier(currentBundleIdentifier) {
            let releaseURLs = existingConfigURLs(for: releaseBundleIdentifier)
            if !releaseURLs.isEmpty {
                return releaseURLs
            }
        }
        return []
    }

    static func shouldApplyDefaultBackgroundUpdate(
        currentScope: GhosttyDefaultBackgroundUpdateScope,
        incomingScope: GhosttyDefaultBackgroundUpdateScope
    ) -> Bool {
        incomingScope.rawValue >= currentScope.rawValue
    }

    static func shouldReloadConfigurationForAppearanceChange(
        previousColorScheme: GhosttyConfig.ColorSchemePreference?,
        currentColorScheme: GhosttyConfig.ColorSchemePreference
    ) -> Bool {
        previousColorScheme != currentColorScheme
    }

    static func shouldCaptureScrollLagEvent(
        samples: Int,
        averageMs: Double,
        maxMs: Double,
        thresholdMs: Double,
        minimumSamples: Int = 8,
        minimumAverageMs: Double = 12,
        nowUptime: TimeInterval,
        lastReportedUptime: TimeInterval?,
        cooldown: TimeInterval = 300
    ) -> Bool {
        guard samples >= minimumSamples else { return false }
        guard averageMs.isFinite, maxMs.isFinite, thresholdMs.isFinite, nowUptime.isFinite, cooldown.isFinite else {
            return false
        }
        guard averageMs >= minimumAverageMs else { return false }
        guard maxMs > thresholdMs else { return false }
        if let lastReportedUptime, nowUptime - lastReportedUptime < cooldown {
            return false
        }
        return true
    }

    private func loadCmuxAppSupportGhosttyConfigIfNeeded(_ config: ghostty_config_t) {
        #if os(macOS)
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        guard let currentBundleIdentifier = Bundle.main.bundleIdentifier,
              !currentBundleIdentifier.isEmpty else { return }
        let urls = Self.cmuxAppSupportConfigURLs(
            currentBundleIdentifier: currentBundleIdentifier,
            appSupportDirectory: appSupport,
            fileManager: fm
        )
        guard !urls.isEmpty else { return }

        for url in urls {
            url.path.withCString { path in
                ghostty_config_load_file(config, path)
            }
        }

#if DEBUG
        dlog(
            "loaded cmux app support ghostty config from: \(urls.map(\.path).joined(separator: ", "))"
        )
#endif
        #endif
    }

    private func loadLegacyGhosttyConfigIfNeeded(_ config: ghostty_config_t) {
        #if os(macOS)
        // Ghostty 1.3+ prefers `config.ghostty`, but some users still have their real
        // settings in the legacy `config` file. If the new file exists but is empty,
        // load the legacy file as a compatibility fallback.
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let ghosttyDir = appSupport.appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
        let configNew = ghosttyDir.appendingPathComponent("config.ghostty", isDirectory: false)
        let configLegacy = ghosttyDir.appendingPathComponent("config", isDirectory: false)

        func fileSize(_ url: URL) -> Int? {
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber else { return nil }
            return size.intValue
        }

        guard Self.shouldLoadLegacyGhosttyConfig(
            newConfigFileSize: fileSize(configNew),
            legacyConfigFileSize: fileSize(configLegacy)
        ) else { return }

        configLegacy.path.withCString { path in
            ghostty_config_load_file(config, path)
        }

        #if DEBUG
        Self.initLog("loaded legacy ghostty config because config.ghostty was empty: \(configLegacy.path)")
        #endif
        #endif
    }

    private func scheduleTick() {
        tickRequests.submit(()) { [weak self] in self?.tick() }
    }

#if DEBUG
    func debugTickSchedulingStats() -> GhosttyCallbackCoalescer<Void>.Stats {
        tickRequests.debugStats()
    }
#endif

    func tick() {
        guard let app = app else { return }

        let start = CACurrentMediaTime()
        ghostty_app_tick(app)
        let elapsedMs = (CACurrentMediaTime() - start) * 1000

        // Track lag during scrolling
        if isScrolling {
            scrollLagSampleCount += 1
            scrollLagTotalMs += elapsedMs
            scrollLagMaxMs = max(scrollLagMaxMs, elapsedMs)
        }
    }

    func reloadConfiguration(soft: Bool = false, source: String = "unspecified") {
        guard let app else {
            logThemeAction("reload skipped source=\(source) soft=\(soft) reason=no_app")
            return
        }
        logThemeAction("reload begin source=\(source) soft=\(soft)")
        resetDefaultBackgroundUpdateScope(source: "reloadConfiguration(source=\(source))")
        if soft, let config {
            ghostty_app_update_config(app, config)
            lastAppearanceColorScheme = GhosttyConfig.currentColorSchemePreference()
            NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)
            scheduleSurfaceRefreshAfterConfigurationReload(source: source)
            logThemeAction("reload end source=\(source) soft=\(soft) mode=soft")
            return
        }

        guard let newConfig = ghostty_config_new() else {
            logThemeAction("reload skipped source=\(source) soft=\(soft) reason=config_alloc_failed")
            return
        }
        loadDefaultConfigFilesWithLegacyFallback(newConfig)
        ghostty_app_update_config(app, newConfig)
        updateDefaultBackground(
            from: newConfig,
            source: "reloadConfiguration(source=\(source))",
            scope: .unscoped
        )
        DispatchQueue.main.async {
            self.applyBackgroundToKeyWindow()
        }
        if let oldConfig = config {
            ghostty_config_free(oldConfig)
        }
        config = newConfig
        lastAppearanceColorScheme = GhosttyConfig.currentColorSchemePreference()
        NotificationCenter.default.post(name: .ghosttyConfigDidReload, object: nil)
        scheduleSurfaceRefreshAfterConfigurationReload(source: source)
        logThemeAction("reload end source=\(source) soft=\(soft) mode=full")
    }

    private func scheduleSurfaceRefreshAfterConfigurationReload(source: String) {
        DispatchQueue.main.async {
            AppDelegate.shared?.refreshTerminalSurfacesAfterGhosttyConfigReload(source: source)
        }
    }

    func synchronizeThemeWithAppearance(_ appearance: NSAppearance?, source: String) {
        let currentColorScheme = GhosttyConfig.currentColorSchemePreference(
            appAppearance: appearance ?? NSApp?.effectiveAppearance
        )
        let shouldReload = Self.shouldReloadConfigurationForAppearanceChange(
            previousColorScheme: lastAppearanceColorScheme,
            currentColorScheme: currentColorScheme
        )
        if backgroundLogEnabled {
            let previousLabel: String
            switch lastAppearanceColorScheme {
            case .light:
                previousLabel = "light"
            case .dark:
                previousLabel = "dark"
            case nil:
                previousLabel = "nil"
            }
            let currentLabel: String = currentColorScheme == .dark ? "dark" : "light"
            logBackground(
                "appearance sync source=\(source) previous=\(previousLabel) current=\(currentLabel) reload=\(shouldReload)"
            )
        }
        guard shouldReload else { return }
        lastAppearanceColorScheme = currentColorScheme
        reloadConfiguration(source: "appearanceSync:\(source)")
    }

    func openConfigurationInTextEdit() {
        #if os(macOS)
        let path = ghosttyStringValue(ghostty_config_open_path())
        guard !path.isEmpty else { return }
        let fileURL = URL(fileURLWithPath: path)
        let editorURL = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([fileURL], withApplicationAt: editorURL, configuration: configuration)
        #endif
    }

    private func ghosttyStringValue(_ value: ghostty_string_s) -> String {
        defer { ghostty_string_free(value) }
        guard let ptr = value.ptr, value.len > 0 else { return "" }
        let rawPtr = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
        let buffer = UnsafeBufferPointer(start: rawPtr, count: Int(value.len))
        return String(decoding: buffer, as: UTF8.self)
    }

    private func resetDefaultBackgroundUpdateScope(source: String) {
        let previousScope = defaultBackgroundUpdateScope
        let previousScopeSource = defaultBackgroundScopeSource
        defaultBackgroundUpdateScope = .unscoped
        defaultBackgroundScopeSource = "reset:\(source)"
        if backgroundLogEnabled {
            logBackground(
                "default background scope reset source=\(source) previousScope=\(previousScope.logLabel) previousSource=\(previousScopeSource)"
            )
        }
    }

    private func updateDefaultBackground(
        from config: ghostty_config_t?,
        source: String,
        scope: GhosttyDefaultBackgroundUpdateScope = .unscoped
    ) {
        guard let config else { return }

        var resolvedColor = defaultBackgroundColor
        var color = ghostty_config_color_s()
        let bgKey = "background"
        if ghostty_config_get(config, &color, bgKey, UInt(bgKey.lengthOfBytes(using: .utf8))) {
            resolvedColor = NSColor(
                red: CGFloat(color.r) / 255,
                green: CGFloat(color.g) / 255,
                blue: CGFloat(color.b) / 255,
                alpha: 1.0
            )
        }

        // [TextBox] Pick up the theme foreground alongside the background so
        // TextBoxInputContainer can mirror the terminal's text color.
        var fgColor = ghostty_config_color_s()
        let fgKey = "foreground"
        if ghostty_config_get(config, &fgColor, fgKey, UInt(fgKey.lengthOfBytes(using: .utf8))) {
            defaultForegroundColor = NSColor(
                red: CGFloat(fgColor.r) / 255,
                green: CGFloat(fgColor.g) / 255,
                blue: CGFloat(fgColor.b) / 255,
                alpha: 1.0
            )
        }

        var opacity = defaultBackgroundOpacity
        let opacityKey = "background-opacity"
        _ = ghostty_config_get(config, &opacity, opacityKey, UInt(opacityKey.lengthOfBytes(using: .utf8)))
        opacity = min(1.0, max(0.0, opacity))
        applyDefaultBackground(
            color: resolvedColor,
            opacity: opacity,
            source: source,
            scope: scope
        )
    }

    func focusFollowsMouseEnabled() -> Bool {
        guard let config else { return false }
        var enabled = false
        let key = "focus-follows-mouse"
        let keyLength = UInt(key.lengthOfBytes(using: .utf8))
        let found = ghostty_config_get(config, &enabled, key, keyLength)
        return found && enabled
    }

    /// Ghostty's effective multi-click interval (C11H-427). Finalize resolves
    /// an unset value to the system interval; the fallback mirrors that.
    func clickRepeatInterval() -> TimeInterval {
        var milliseconds: UInt32 = 0
        let key = "click-repeat-interval"
        let found = config.map { ghostty_config_get($0, &milliseconds, key, UInt(key.lengthOfBytes(using: .utf8))) } ?? false
        return TerminalClickSequence.repeatInterval(configuredMilliseconds: found ? milliseconds : nil,
                                                    systemInterval: NSEvent.doubleClickInterval)
    }

    func appleScriptAutomationEnabled() -> Bool {
        guard let config else { return false }
        var enabled = false
        let key = "macos-applescript"
        _ = ghostty_config_get(config, &enabled, key, UInt(key.lengthOfBytes(using: .utf8)))
        return enabled
    }

    fileprivate func configuredFontSizePoints() -> Float? {
        guard let config else { return nil }
        var points: Float = 0
        let key = "font-size"
        guard ghostty_config_get(config, &points, key, UInt(key.utf8.count)), points > 0 else { return nil }
        return points
    }

    /// The operator's `clipboard-read` setting, read per request from the
    /// loaded config; nil when it can't be read, which the clipboard gate
    /// treats as a refusal (C11H-372).
    func clipboardReadAccess() -> GhosttyClipboardGate.Access? {
        guard let config else { return nil }
        var value: UnsafePointer<Int8>?
        let key = "clipboard-read"
        guard ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8))),
              let value else {
            return nil
        }
        return GhosttyClipboardGate.Access(configValue: String(cString: value))
    }

    fileprivate func shellIntegrationMode() -> String {
        guard let config else { return "detect" }
        var value: UnsafePointer<Int8>?
        let key = "shell-integration"
        guard ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8))),
              let value else {
            return "detect"
        }
        return String(cString: value)
    }

    private func bellFeatures() -> CUnsignedInt {
        guard let config else { return 0 }
        var features: CUnsignedInt = 0
        let key = "bell-features"
        _ = ghostty_config_get(config, &features, key, UInt(key.lengthOfBytes(using: .utf8)))
        return features
    }

    private func bellAudioPath() -> String? {
        guard let config else { return nil }
        var value = ghostty_config_path_s()
        let key = "bell-audio-path"
        guard ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8))),
              let rawPath = value.path else {
            return nil
        }
        let path = String(cString: rawPath)
        return path.isEmpty ? nil : path
    }

    private func bellAudioVolume() -> Float {
        guard let config else { return 0.5 }
        var value: Double = 0.5
        let key = "bell-audio-volume"
        _ = ghostty_config_get(config, &value, key, UInt(key.lengthOfBytes(using: .utf8)))
        return Float(min(1.0, max(0.0, value)))
    }

    private func ringBell() {
        let features = bellFeatures()

        if (features & (1 << 0)) != 0 {
            NSSound.beep()
        }

        if (features & (1 << 1)) != 0,
           let path = bellAudioPath(),
           let sound = NSSound(contentsOfFile: path, byReference: false) {
            sound.volume = bellAudioVolume()
            bellAudioSound = sound
            if !sound.play() {
                bellAudioSound = nil
            }
        }

        if (features & (1 << 2)) != 0 {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func applyDefaultBackground(
        color: NSColor,
        opacity: Double,
        source: String,
        scope: GhosttyDefaultBackgroundUpdateScope
    ) {
        let previousScope = defaultBackgroundUpdateScope
        let previousScopeSource = defaultBackgroundScopeSource
        guard Self.shouldApplyDefaultBackgroundUpdate(currentScope: previousScope, incomingScope: scope) else {
            if backgroundLogEnabled {
                logBackground(
                    "default background skipped source=\(source) incomingScope=\(scope.logLabel) currentScope=\(previousScope.logLabel) currentSource=\(previousScopeSource) color=\(color.hexString()) opacity=\(String(format: "%.3f", opacity))"
                )
            }
            return
        }

        defaultBackgroundUpdateScope = scope
        defaultBackgroundScopeSource = source

        let previousHex = defaultBackgroundColor.hexString()
        let previousOpacity = defaultBackgroundOpacity
        defaultBackgroundColor = color
        defaultBackgroundOpacity = opacity
        let hasChanged = previousHex != defaultBackgroundColor.hexString() ||
            abs(previousOpacity - defaultBackgroundOpacity) > 0.0001
        if hasChanged {
            notifyDefaultBackgroundDidChange(source: source)
        }
        if backgroundLogEnabled {
            logBackground(
                "default background updated source=\(source) scope=\(scope.logLabel) previousScope=\(previousScope.logLabel) previousScopeSource=\(previousScopeSource) previousColor=\(previousHex) previousOpacity=\(String(format: "%.3f", previousOpacity)) color=\(defaultBackgroundColor) opacity=\(String(format: "%.3f", defaultBackgroundOpacity)) changed=\(hasChanged)"
            )
        }
    }

    private func nextBackgroundEventId() -> UInt64 {
        precondition(Thread.isMainThread, "Background event IDs must be generated on main thread")
        backgroundEventCounter &+= 1
        return backgroundEventCounter
    }

    private func notifyDefaultBackgroundDidChange(source: String) {
        let signal = { [self] in
            let eventId = nextBackgroundEventId()
            defaultBackgroundNotificationDispatcher.signal(
                backgroundColor: defaultBackgroundColor,
                opacity: defaultBackgroundOpacity,
                eventId: eventId,
                source: source
            )
        }
        if Thread.isMainThread {
            signal()
        } else {
            DispatchQueue.main.async(execute: signal)
        }
    }

    private func logThemeAction(_ message: String) {
        guard backgroundLogEnabled else { return }
        logBackground("theme action \(message)")
    }

    private func actionLabel(for action: ghostty_action_s) -> String {
        switch action.tag {
        case GHOSTTY_ACTION_RELOAD_CONFIG:
            return "reload_config"
        case GHOSTTY_ACTION_CONFIG_CHANGE:
            return "config_change"
        case GHOSTTY_ACTION_COLOR_CHANGE:
            return "color_change"
        default:
            return String(describing: action.tag)
        }
    }

    private func logAction(_ action: ghostty_action_s, target: ghostty_target_s, workspaceId: UUID?, surfaceId: UUID?) {
        guard backgroundLogEnabled else { return }
        let targetLabel = target.tag == GHOSTTY_TARGET_SURFACE ? "surface" : "app"
        logBackground(
            "action event target=\(targetLabel) action=\(actionLabel(for: action)) tab=\(workspaceId?.uuidString ?? "nil") surface=\(surfaceId?.uuidString ?? "nil")"
        )
    }

    private func performOnMain<T>(_ work: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { work() }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { work() }
        }
    }

    private func splitDirection(from direction: ghostty_action_split_direction_e) -> SplitDirection? {
        switch direction {
        case GHOSTTY_SPLIT_DIRECTION_RIGHT: return .right
        case GHOSTTY_SPLIT_DIRECTION_LEFT: return .left
        case GHOSTTY_SPLIT_DIRECTION_DOWN: return .down
        case GHOSTTY_SPLIT_DIRECTION_UP: return .up
        default: return nil
        }
    }

    private func focusDirection(from direction: ghostty_action_goto_split_e) -> NavigationDirection? {
        switch direction {
        // For previous/next, we use left/right as a reasonable default
        // Bonsplit doesn't have cycle-based navigation
        case GHOSTTY_GOTO_SPLIT_PREVIOUS: return .left
        case GHOSTTY_GOTO_SPLIT_NEXT: return .right
        case GHOSTTY_GOTO_SPLIT_UP: return .up
        case GHOSTTY_GOTO_SPLIT_DOWN: return .down
        case GHOSTTY_GOTO_SPLIT_LEFT: return .left
        case GHOSTTY_GOTO_SPLIT_RIGHT: return .right
        default: return nil
        }
    }

    private func resizeDirection(from direction: ghostty_action_resize_split_direction_e) -> ResizeDirection? {
        switch direction {
        case GHOSTTY_RESIZE_SPLIT_UP: return .up
        case GHOSTTY_RESIZE_SPLIT_DOWN: return .down
        case GHOSTTY_RESIZE_SPLIT_LEFT: return .left
        case GHOSTTY_RESIZE_SPLIT_RIGHT: return .right
        default: return nil
        }
    }

    private static func callbackContext(from userdata: UnsafeMutableRawPointer?) -> GhosttySurfaceCallbackContext? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttySurfaceCallbackContext>.fromOpaque(userdata).takeUnretainedValue()
    }

    private func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        if target.tag != GHOSTTY_TARGET_SURFACE {
            if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG ||
                action.tag == GHOSTTY_ACTION_CONFIG_CHANGE ||
                action.tag == GHOSTTY_ACTION_COLOR_CHANGE {
                logAction(action, target: target, workspaceId: nil, surfaceId: nil)
            }

            if action.tag == GHOSTTY_ACTION_DESKTOP_NOTIFICATION {
                let actionTitle = action.action.desktop_notification.title
                    .flatMap { String(cString: $0) } ?? ""
                let actionBody = action.action.desktop_notification.body
                    .flatMap { String(cString: $0) } ?? ""
                return performOnMain {
                    guard let workspaceManager = AppDelegate.shared?.workspaceManager,
                          let workspaceId = workspaceManager.selectedWorkspaceId else {
                        return false
                    }
                    // Suppress OSC notifications for workspaces with active Claude hook sessions.
                    // The hook system manages notifications with proper lifecycle tracking;
                    // raw OSC notifications would duplicate or outlive the structured hooks.
                    let owningManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: workspaceId) ?? workspaceManager
                    let surfaceId = owningManager.focusedSurfaceId(for: workspaceId)
                    if let workspace = owningManager.workspaces.first(where: { $0.id == workspaceId }),
                       GhosttyOSCNotificationPolicy.shouldSuppress(
                           hasActiveClaudeHookSession: workspace.agentPIDs["claude_code"] != nil,
                           sourceTerminalKind: surfaceId.flatMap {
                               workspace.surfaceTerminalKind(panelId: $0)
                           }
                       ) {
                        return true
                    }
                    let tabTitle = owningManager.titleForTab(workspaceId) ?? "Terminal"
                    let command = actionTitle.isEmpty ? tabTitle : actionTitle
                    let body = actionBody
                    TerminalNotificationStore.shared.addNotification(
                        workspaceId: workspaceId,
                        surfaceId: surfaceId,
                        title: command,
                        subtitle: "",
                        body: body
                    )
                    return true
                }
            }

            if action.tag == GHOSTTY_ACTION_RING_BELL {
                performOnMain {
                    self.ringBell()
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG {
                let soft = action.action.reload_config.soft
                logThemeAction("reload request target=app soft=\(soft)")
                performOnMain {
                    GhosttyApp.shared.reloadConfiguration(soft: soft, source: "action.reload_config.app")
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_COLOR_CHANGE,
               action.action.color_change.kind == GHOSTTY_ACTION_COLOR_KIND_BACKGROUND {
                let change = action.action.color_change
                let resolvedColor = NSColor(
                    red: CGFloat(change.r) / 255,
                    green: CGFloat(change.g) / 255,
                    blue: CGFloat(change.b) / 255,
                    alpha: 1.0
                )
                applyDefaultBackground(
                    color: resolvedColor,
                    opacity: defaultBackgroundOpacity,
                    source: "action.color_change.app",
                    scope: .app
                )
                DispatchQueue.main.async {
                    GhosttyApp.shared.applyBackgroundToKeyWindow()
                }
                return true
            }

            if action.tag == GHOSTTY_ACTION_CONFIG_CHANGE {
                updateDefaultBackground(
                    from: action.action.config_change.config,
                    source: "action.config_change.app",
                    scope: .app
                )
                DispatchQueue.main.async {
                    GhosttyApp.shared.applyBackgroundToKeyWindow()
                }
                return true
            }

            return false
        }
        let callbackContext = Self.callbackContext(from: ghostty_surface_userdata(target.target.surface))
        // The current native scrollbar path uses the main mailbox; coalesce its
        // bursts. Copy scalars here and keep any future off-main delivery from
        // reading view/model state before reaching the context's main flush.
        if action.tag == GHOSTTY_ACTION_SCROLLBAR {
            guard let callbackContext else { return false }
            callbackContext.enqueueScrollbarUpdate(GhosttyScrollbar(c: action.action.scrollbar))
            return true
        }
        if action.tag == GHOSTTY_ACTION_CELL_SIZE {
            guard let callbackContext else { return false }
            callbackContext.updateCellSize(CGSize(
                width: CGFloat(action.action.cell_size.width),
                height: CGFloat(action.action.cell_size.height)
            ))
            return true
        }
        let callbackWorkspaceId = callbackContext?.workspaceId
        let callbackSurfaceId = callbackContext?.surfaceId

        if action.tag == GHOSTTY_ACTION_SHOW_CHILD_EXITED {
            // The child (shell) exited. Ghostty will fall back to printing
            // "Process exited. Press any key..." into the terminal unless the host
            // handles this action. For cmux, the correct behavior is to close
            // the panel immediately (no prompt).
#if DEBUG
            dlog(
                "surface.action.showChildExited tab=\(callbackWorkspaceId?.uuidString.prefix(5) ?? "nil") " +
                "surface=\(callbackSurfaceId?.uuidString.prefix(5) ?? "nil")"
            )
#endif
#if DEBUG
            cmuxWriteChildExitProbe(
                [
                    "probeShowChildExitedWorkspaceId": callbackWorkspaceId?.uuidString ?? "",
                    "probeShowChildExitedTabId": callbackSurfaceId?.uuidString ?? "",
                ],
                increments: ["probeShowChildExitedCount": 1]
            )
#endif
            // Keep host-close async to avoid re-entrant close/deinit while Ghostty is still
            // dispatching this action callback.
            DispatchQueue.main.async {
                guard let app = AppDelegate.shared else { return }
                if let callbackWorkspaceId,
                   let callbackSurfaceId,
                   let manager = app.workspaceManagerFor(workspaceId: callbackWorkspaceId) ?? app.workspaceManager,
                   let workspace = manager.workspaces.first(where: { $0.id == callbackWorkspaceId }),
                   workspace.panels[callbackSurfaceId] != nil {
                    manager.closePanelAfterChildExited(workspaceId: callbackWorkspaceId, surfaceId: callbackSurfaceId)
                }
            }
            // Always report handled so Ghostty doesn't print the fallback prompt.
            return true
        }

        let openURLString: String?
        if action.tag == GHOSTTY_ACTION_OPEN_URL, let pointer = action.action.open_url.url {
            openURLString = decodeTerminalOpenURL(Data(bytes: pointer, count: Int(action.action.open_url.len)))
        } else {
            openURLString = nil
        }
        if let urlString = openURLString, PanelLinkTarget.usesScheme(urlString) {
            // Consume internal URLs even after the weak view has disappeared;
            // returning false would ask Ghostty to invoke the OS opener.
            if Thread.isMainThread, let surfaceView = callbackContext?.surfaceView {
                surfaceView.activatePanelLink(urlString)
            } else {
                let reason = Thread.isMainThread ? "source_unavailable" : "missing_native_input"
                DispatchQueue.main.async {
                    PanelLinkActivation.log(target: urlString, origin: "terminal",
                                            activation: "refused", result: reason)
                }
            }
            return true
        }

        guard let surfaceView = callbackContext?.surfaceView else { return false }
        if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG ||
            action.tag == GHOSTTY_ACTION_CONFIG_CHANGE ||
            action.tag == GHOSTTY_ACTION_COLOR_CHANGE {
            logAction(
                action,
                target: target,
                workspaceId: callbackWorkspaceId ?? surfaceView.workspaceId,
                surfaceId: callbackSurfaceId ?? surfaceView.terminalSurface?.id
            )
        }

        switch action.tag {
        case GHOSTTY_ACTION_NEW_SPLIT:
            guard let workspaceId = surfaceView.workspaceId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = splitDirection(from: action.action.new_split) else {
                return false
            }
            return performOnMain {
                guard let app = AppDelegate.shared,
                      let workspaceManager = app.workspaceManagerFor(workspaceId: workspaceId) ?? app.workspaceManager else {
                    return false
                }
                // A Ghostty new_split keybinding is the operator's (C11H-260).
                return PanelLineage.shared.withOrigin(.operator) {
                    workspaceManager.createSplit(workspaceId: workspaceId, surfaceId: surfaceId, direction: direction) != nil
                }
            }
        case GHOSTTY_ACTION_RING_BELL:
            performOnMain {
                self.ringBell()
            }
            return true
        case GHOSTTY_ACTION_GOTO_SPLIT:
            guard let workspaceId = surfaceView.workspaceId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = focusDirection(from: action.action.goto_split) else {
                return false
            }
            return performOnMain {
                guard let workspaceManager = AppDelegate.shared?.workspaceManager else { return false }
                return workspaceManager.moveSplitFocus(workspaceId: workspaceId, surfaceId: surfaceId, direction: direction)
            }
        case GHOSTTY_ACTION_RESIZE_SPLIT:
            guard let workspaceId = surfaceView.workspaceId,
                  let surfaceId = surfaceView.terminalSurface?.id,
                  let direction = resizeDirection(from: action.action.resize_split.direction) else {
                return false
            }
            let amount = action.action.resize_split.amount
            return performOnMain {
                guard let workspaceManager = AppDelegate.shared?.workspaceManager else { return false }
                return workspaceManager.resizeSplit(
                    workspaceId: workspaceId,
                    surfaceId: surfaceId,
                    direction: direction,
                    amount: amount
                )
            }
        case GHOSTTY_ACTION_EQUALIZE_SPLITS:
            guard let workspaceId = surfaceView.workspaceId else {
                return false
            }
            return performOnMain {
                guard let workspaceManager = AppDelegate.shared?.workspaceManager else { return false }
                return workspaceManager.equalizeSplits(workspaceId: workspaceId)
            }
        case GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM:
            guard let workspaceId = surfaceView.workspaceId,
                  let surfaceId = surfaceView.terminalSurface?.id else {
                return false
            }
            return performOnMain {
                guard let workspaceManager = AppDelegate.shared?.workspaceManager else { return false }
                return workspaceManager.toggleSplitZoom(workspaceId: workspaceId, surfaceId: surfaceId)
            }
        case GHOSTTY_ACTION_START_SEARCH:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let needle = action.action.start_search.needle.flatMap { String(cString: $0) }
            DispatchQueue.main.async {
                if let searchState = terminalSurface.searchState {
                    if let needle, !needle.isEmpty {
                        searchState.needle = needle
                    }
                } else {
                    terminalSurface.searchState = TerminalSurface.SearchState(needle: needle ?? "")
                }
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
            return true
        case GHOSTTY_ACTION_END_SEARCH:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            DispatchQueue.main.async {
                terminalSurface.searchState = nil
            }
            return true
        case GHOSTTY_ACTION_SEARCH_TOTAL:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let rawTotal = action.action.search_total.total
            let total: UInt? = rawTotal >= 0 ? UInt(rawTotal) : nil
            DispatchQueue.main.async {
                terminalSurface.searchState?.total = total
            }
            return true
        case GHOSTTY_ACTION_SEARCH_SELECTED:
            guard let terminalSurface = surfaceView.terminalSurface else { return true }
            let rawSelected = action.action.search_selected.selected
            let selected: UInt? = rawSelected >= 0 ? UInt(rawSelected) : nil
            DispatchQueue.main.async {
                terminalSurface.searchState?.selected = selected
            }
            return true
        case GHOSTTY_ACTION_SET_TITLE:
            let title = action.action.set_title.title
                .flatMap { String(cString: $0) } ?? ""
            if let workspaceId = surfaceView.workspaceId,
               let terminalSurface = surfaceView.terminalSurface {
                let surfaceId = terminalSurface.id
                DispatchQueue.main.async { [weak terminalSurface] in
                    guard let terminalSurface,
                          surfaceView.terminalSurface === terminalSurface,
                          terminalSurface.titleChurnFilter.admit(title) else { return }
                    NotificationCenter.default.post(
                        name: .ghosttyDidSetTitle,
                        object: surfaceView,
                        userInfo: [
                            GhosttyNotificationKey.workspaceId: workspaceId,
                            GhosttyNotificationKey.surfaceId: surfaceId,
                            GhosttyNotificationKey.title: title,
                        ]
                    )
                }
            }
            return true
        case GHOSTTY_ACTION_PWD:
            guard let workspaceId = surfaceView.workspaceId,
                  let surfaceId = surfaceView.terminalSurface?.id else { return true }
            let pwd = action.action.pwd.pwd.flatMap { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                AppDelegate.shared?.updateSurfaceDirectoryFromGhosttyAction(
                    workspaceId: workspaceId,
                    surfaceId: surfaceId,
                    directory: pwd
                )
            }
            return true
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            guard let workspaceId = surfaceView.workspaceId else { return true }
            let surfaceId = surfaceView.terminalSurface?.id
            let actionTitle = action.action.desktop_notification.title
                .flatMap { String(cString: $0) } ?? ""
            let actionBody = action.action.desktop_notification.body
                .flatMap { String(cString: $0) } ?? ""
            performOnMain {
                // Suppress only the Claude surface whose structured hooks would
                // duplicate this OSC notification. Other agents in the same
                // workspace still own their native terminal notifications.
                let owningManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: workspaceId) ?? AppDelegate.shared?.workspaceManager
                if let workspace = owningManager?.workspaces.first(where: { $0.id == workspaceId }),
                   GhosttyOSCNotificationPolicy.shouldSuppress(
                       hasActiveClaudeHookSession: workspace.agentPIDs["claude_code"] != nil,
                       sourceTerminalKind: surfaceId.flatMap {
                           workspace.surfaceTerminalKind(panelId: $0)
                       }
                   ) {
                    return
                }
                let tabTitle = owningManager?.titleForTab(workspaceId) ?? "Terminal"
                let command = actionTitle.isEmpty ? tabTitle : actionTitle
                let body = actionBody
                TerminalNotificationStore.shared.addNotification(
                    workspaceId: workspaceId,
                    surfaceId: surfaceId,
                    title: command,
                    subtitle: "",
                    body: body
                )
            }
            return true
        case GHOSTTY_ACTION_COLOR_CHANGE:
            if action.action.color_change.kind == GHOSTTY_ACTION_COLOR_KIND_BACKGROUND {
                let change = action.action.color_change
                surfaceView.backgroundColor = NSColor(
                    red: CGFloat(change.r) / 255,
                    green: CGFloat(change.g) / 255,
                    blue: CGFloat(change.b) / 255,
                    alpha: 1.0
                )
                if backgroundLogEnabled {
                    logBackground(
                        "surface override set tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil") override=\(surfaceView.backgroundColor?.hexString() ?? "nil") default=\(defaultBackgroundColor.hexString()) source=action.color_change.surface"
                    )
                }
                surfaceView.applySurfaceBackground()
                if backgroundLogEnabled {
                    logBackground("OSC background change tab=\(surfaceView.workspaceId?.uuidString ?? "unknown") color=\(surfaceView.backgroundColor?.description ?? "nil")")
                }
                DispatchQueue.main.async {
                    surfaceView.applyWindowBackgroundIfActive()
                }
            }
            return true
        case GHOSTTY_ACTION_CONFIG_CHANGE:
            if let staleOverride = surfaceView.backgroundColor {
                surfaceView.backgroundColor = nil
                if backgroundLogEnabled {
                    logBackground(
                        "surface override cleared tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil") cleared=\(staleOverride.hexString()) source=action.config_change.surface"
                    )
                }
                surfaceView.applySurfaceBackground()
                DispatchQueue.main.async {
                    surfaceView.applyWindowBackgroundIfActive()
                }
            }
            updateDefaultBackground(
                from: action.action.config_change.config,
                source: "action.config_change.surface tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil")",
                scope: .surface
            )
            if backgroundLogEnabled {
                logBackground(
                    "surface config change deferred terminal bg apply tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil") override=\(surfaceView.backgroundColor?.hexString() ?? "nil") default=\(defaultBackgroundColor.hexString())"
                )
            }
            return true
        case GHOSTTY_ACTION_RELOAD_CONFIG:
            let soft = action.action.reload_config.soft
            logThemeAction(
                "reload request target=surface tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil") soft=\(soft)"
            )
            return performOnMain {
                // Keep all runtime theme/default-background state in the same path.
                GhosttyApp.shared.reloadConfiguration(
                    soft: soft,
                    source: "action.reload_config.surface tab=\(surfaceView.workspaceId?.uuidString ?? "nil") surface=\(surfaceView.terminalSurface?.id.uuidString ?? "nil")"
                )
                return true
            }
        case GHOSTTY_ACTION_KEY_SEQUENCE:
            return performOnMain {
                surfaceView.updateKeySequence(action.action.key_sequence)
                return true
            }
        case GHOSTTY_ACTION_KEY_TABLE:
            return performOnMain {
                surfaceView.updateKeyTable(action.action.key_table)
                return true
            }
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            let link = action.action.mouse_over_link
            let href = link.url.flatMap { pointer -> String? in
                guard link.len <= 16 * 1024 else { return nil }
                return String(data: Data(bytes: pointer, count: Int(link.len)), encoding: .utf8)
            } ?? ""
            callbackContext?.enqueueLinkHover(href)
            return true
        case GHOSTTY_ACTION_OPEN_URL:
            guard let urlString = openURLString else { return false }
            #if DEBUG
            dlog("link.openURL raw=\(urlString)")
            #endif
            guard let target = resolveTerminalOpenURLTarget(urlString) else {
                #if DEBUG
                dlog("link.openURL resolve failed, returning false")
                #endif
                return false
            }
            switch target {
            case let .external(url):
                #if DEBUG
                dlog("link.openURL target=external, opening externally url=\(url)")
                #endif
                return performOnMain {
                    NSWorkspace.shared.open(url)
                }
            case let .embeddedBrowser(url):
                let sourceWorkspaceId = callbackWorkspaceId ?? surfaceView.workspaceId
                let sourcePanelId = callbackSurfaceId ?? surfaceView.terminalSurface?.id
                let optionHeld = NSEvent.modifierFlags.contains(.option)
                return performOnMain {
                    // The operator clicked the link (C11H-260).
                    PanelLineage.shared.withOrigin(.operator) {
                        openC11WebLink(url, sourceWorkspaceId: sourceWorkspaceId,
                                       sourcePanelId: sourcePanelId, optionHeld: optionHeld)
                    }
                }
            }
        default:
            return false
        }
    }

    private func applyBackgroundToKeyWindow() {
        guard let window = activeMainWindow() else { return }
        if cmuxShouldUseClearWindowBackground(for: defaultBackgroundOpacity) {
            window.backgroundColor = cmuxTransparentWindowBaseColor()
            window.isOpaque = false
            if backgroundLogEnabled {
                logBackground("applied transparent window background opacity=\(String(format: "%.3f", defaultBackgroundOpacity))")
            }
        } else {
            let color = defaultBackgroundColor.withAlphaComponent(defaultBackgroundOpacity)
            window.backgroundColor = color
            window.isOpaque = color.alphaComponent >= 1.0
            if backgroundLogEnabled {
                logBackground("applied default window background color=\(color) opacity=\(String(format: "%.3f", color.alphaComponent))")
            }
        }
    }

    private func activeMainWindow() -> NSWindow? {
        let keyWindow = NSApp.keyWindow
        if let raw = keyWindow?.identifier?.rawValue,
           raw == "cmux.main" || raw.hasPrefix("cmux.main.") {
            return keyWindow
        }
        return NSApp.windows.first(where: { window in
            guard let raw = window.identifier?.rawValue else { return false }
            return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
        })
    }

    func logBackground(_ message: String) {
        let timestamp = Self.backgroundLogTimestampFormatter.string(from: Date())
        let uptimeMs = (ProcessInfo.processInfo.systemUptime - backgroundLogStartUptime) * 1000
        let frame60 = Int((CACurrentMediaTime() * 60.0).rounded(.down))
        let frame120 = Int((CACurrentMediaTime() * 120.0).rounded(.down))
        let threadLabel = Thread.isMainThread ? "main" : "background"
        backgroundLogLock.lock()
        defer { backgroundLogLock.unlock() }
        backgroundLogSequence &+= 1
        let sequence = backgroundLogSequence
        let line =
            "\(timestamp) seq=\(sequence) t+\(String(format: "%.3f", uptimeMs))ms thread=\(threadLabel) frame60=\(frame60) frame120=\(frame120) cmux bg: \(message)\n"
        if let data = line.data(using: .utf8) {
            // No-follow, owner and single-link checked (C11H-364 L21).
            C11UserRuntime.appendLog(data, to: backgroundLogURL.path)
        }
    }
}

// MARK: - Debug Render Instrumentation

/// Lightweight instrumentation to detect whether Ghostty is actually requesting Metal drawables.
/// This helps catch "frozen until refocus" regressions without relying on screenshots (which can
/// mask redraw issues by forcing a window server flush).
final class GhosttyMetalLayer: CAMetalLayer {
    private let lock = NSLock()
    private var drawableCount: Int = 0
    private var lastDrawableTime: CFTimeInterval = 0

    func debugStats() -> (count: Int, last: CFTimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (drawableCount, lastDrawableTime)
    }

    override func nextDrawable() -> CAMetalDrawable? {
        lock.lock()
        drawableCount += 1
        lastDrawableTime = CACurrentMediaTime()
        lock.unlock()
        return super.nextDrawable()
    }
}

final class TerminalSurfaceRegistry {
    static let shared = TerminalSurfaceRegistry()

    private let lock = NSLock()
    private let surfaces = NSHashTable<AnyObject>.weakObjects()

    private init() {}

    func register(_ surface: TerminalSurface) {
        lock.lock()
        defer { lock.unlock() }
        surfaces.add(surface)
    }

    func allSurfaces() -> [TerminalSurface] {
        lock.lock()
        let objects = surfaces.allObjects.compactMap { $0 as? TerminalSurface }
        lock.unlock()
        return objects.sorted { lhs, rhs in
            lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

/// Global (all-terminals) font-size control.
///
/// Fans a *relative* Ghostty font-size binding action out to every live
/// terminal surface. Ghostty's `increase_font_size` / `decrease_font_size`
/// step from each surface's own current size, so terminals that were zoomed
/// independently stay relatively offset — the whole board moves together
/// without collapsing to a single shared size. This is distinct from the
/// per-surface Cmd +/-/0 path, which only touches the focused surface.
enum GlobalTerminalFontSize {
    enum Direction {
        case increase
        case decrease
        case reset

        /// Ghostty binding-action string. The `:1` steps by one point.
        var bindingAction: String {
            switch self {
            case .increase: return "increase_font_size:1"
            case .decrease: return "decrease_font_size:1"
            case .reset: return "reset_font_size"
            }
        }
    }

    /// Apply `direction` to every live terminal surface. Returns the count of
    /// surfaces that accepted the action. Must be called on the main thread
    /// (it drives Ghostty surfaces).
    @discardableResult
    static func apply(_ direction: Direction) -> Int {
        let action = direction.bindingAction
        var applied = 0
        for surface in TerminalSurfaceRegistry.shared.allSurfaces()
        where surface.performBindingAction(action) {
            applied += 1
        }
        return applied
    }
}

// MARK: - Display ID gate

/// Decides whether a display id is worth handing to `ghostty_surface_set_display_id`.
///
/// That call is not a cheap setter. It posts a message to the surface's renderer
/// thread through a bounded 64-slot blocking queue, and it blocks the *calling*
/// thread — always the main thread here — for as long as the queue stays full.
/// When a renderer thread stops draining, the queue fills and the main thread
/// parks in `__ulock_wait2` with no timeout: C11-191 caught exactly that in the
/// field as a 13h58m main-thread wedge under `GhosttyNSView.attachSurface`.
///
/// SwiftUI re-enters `updateNSView` → `attachSurface` for ordinary state
/// propagation (typing, activity marks, workspace switches), so those callers
/// pass `force: false` and the gate collapses the repeats down to the transitions
/// that actually move the id.
///
/// `force: true` is reserved for the sites that re-assert an *unchanged* id
/// deliberately — surface creation, focus gain, split/topology churn, and window
/// or screen moves. `renderer.setMacOSDisplayID` restarts a stalled CVDisplayLink
/// on every message it receives, which is how c11 recovers a stuck-vsync surface;
/// suppressing those would trade a hang for a frozen terminal.
struct GhosttyDisplayIDGate: Equatable {
    /// The last id admitted, or nil if none has been (or the surface it described
    /// is gone).
    private(set) var applied: UInt32?

    /// Whether `displayID` should be pushed, recording it when it should.
    ///
    /// A zero display id is never pushed: it is the "no display" sentinel
    /// `NSScreen.displayID` yields for a screen AppKit cannot resolve, and Ghostty
    /// has nothing useful to do with it.
    mutating func admit(_ displayID: UInt32, force: Bool) -> Bool {
        guard displayID != 0 else { return false }
        if !force, applied == displayID { return false }
        applied = displayID
        return true
    }

    /// Forget the recorded id, so the next push reaches the runtime regardless.
    /// Called whenever the underlying `ghostty_surface_t` changes: a new surface
    /// has a new renderer thread and knows nothing of what the old one was told.
    mutating func invalidate() {
        applied = nil
    }
}

// MARK: - Terminal Surface (owns the ghostty_surface_t lifecycle)

extension TerminalSurface {
    /// The c11 surface that owns a Ghostty surface handle, through the
    /// callback userdata c11 registers for every surface.
    static func owning(_ surface: ghostty_surface_t) -> TerminalSurface? {
        guard let userdata = ghostty_surface_userdata(surface) else { return nil }
        return Unmanaged<GhosttySurfaceCallbackContext>.fromOpaque(userdata)
            .takeUnretainedValue().terminalSurface
    }
}

/// Own the C template before the first deferred AppKit attachment. Producers in
/// Workspace/WorkspaceManager pass the native template synchronously to init;
/// none of its borrowed strings or env-array pointers survive that call.
struct OwnedTerminalSurfaceConfig {
    let scalars: ghostty_surface_config_s
    let workingDirectory: String?
    let command: String?
    let initialInput: String?
    let environment: [String: String]

    init(_ source: ghostty_surface_config_s) {
        workingDirectory = source.working_directory.map { String(cString: $0) }
        command = source.command.map { String(cString: $0) }
        initialInput = source.initial_input.map { String(cString: $0) }
        var environment: [String: String] = [:]
        if let entries = source.env_vars {
            for index in 0..<Int(source.env_var_count) {
                let entry = entries[index]
                if let key = entry.key, let value = entry.value {
                    environment[String(cString: key)] = String(cString: value)
                }
            }
        }
        self.environment = environment
        var scalars = source
        scalars.working_directory = nil
        scalars.command = nil
        scalars.initial_input = nil
        scalars.env_vars = nil
        scalars.env_var_count = 0
        self.scalars = scalars
    }
}

final class TerminalSurface: Identifiable, ObservableObject {
    // Main-thread OSC admission, before downstream coalescing/metadata precedence.
    fileprivate var titleChurnFilter = TerminalTitleChurnFilter()

    final class SearchState: ObservableObject {
        @Published var needle: String
        @Published var selected: UInt?
        @Published var total: UInt?

        init(needle: String = "") {
            self.needle = needle
            self.selected = nil
            self.total = nil
        }
    }

    private(set) var surface: ghostty_surface_t? {
        didSet {
            if oldValue != surface {
                nativeSurfaceLifetimeID = UUID()
            }
            if surface != nil { hasEverHadNativeSurface = true }
            // A different runtime surface has its own renderer thread and its own
            // display-link state, so nothing we told the old one carries over.
            displayIDGate.invalidate()
        }
    }
    private(set) var nativeSurfaceLifetimeID = UUID()
    /// C11-724: this terminal has had a screen at some point in this run, so someone may have typed into it.
    private(set) var hasEverHadNativeSurface = false
    /// C11-724: c11 started this terminal in this run (it was not restored) and it has never had a screen.
    /// Nobody has had anywhere to type a draft into it.
    @MainActor var hcLaunchedUnseen: Bool {
        guard let seam = hcLaunchedUnseenForTesting else {
            return HCHeadless.launchedUnseen(startedThisRun: hcSession?.identity.origin == .fresh,
                everHadScreen: hasEverHadNativeSurface, textLeftUnsubmitted: hcTextLeftUnsubmitted)
        }
        return seam
    }
    /// C11-724: c11 itself wrote text into this terminal with no Return after it (an unsubmitted send, a mail
    /// line whose Return was held back, a write that was cut), and has written no Return since.
    @MainActor private(set) var hcTextLeftUnsubmitted = false
    /// Test seam.
    @MainActor var hcLaunchedUnseenForTesting: Bool?
    /// Collapses redundant `ghostty_surface_set_display_id` traffic. See
    /// `GhosttyDisplayIDGate` for why an unnecessary push is not free.
    private var displayIDGate = GhosttyDisplayIDGate()
    private weak var attachedView: GhosttyNSView?
    /// The user-facing window backing the hosted view. Returns `nil` when the view is
    /// only parented to the internal headless bootstrap window used to start a Ghostty
    /// surface ahead of the real portal. Callers that want "is this visible/focusable
    /// to the operator" should use this instead of `hostedView.window` directly.
    var uiWindow: NSWindow? {
        guard let window = hostedView.window else { return nil }
        if let headlessStartupWindow, window === headlessStartupWindow {
            return nil
        }
        return window
    }

    /// Whether the terminal surface view is currently attached to a user-visible window.
    ///
    /// Use the hosted view rather than the inner surface view, since the surface can be
    /// temporarily unattached (surface not yet created / reparenting) even while the panel
    /// is already in the window. The headless bootstrap window does not count.
    var isViewInWindow: Bool { uiWindow != nil }

    /// True when `window` is the internal headless bootstrap window used to start the
    /// Ghostty runtime before AppKit moves the view into a real window.
    func isHeadlessStartupWindow(_ window: NSWindow?) -> Bool {
        guard let window, let headlessStartupWindow else { return false }
        return window === headlessStartupWindow
    }
    let id: UUID
    private(set) var workspaceId: UUID
    private let surfaceContext: ghostty_surface_context_e
    private let configTemplate: OwnedTerminalSurfaceConfig?
    private let workingDirectory: String?
    private let initialCommand: String?
    private var initialInput: String?
    private let initialEnvironmentOverrides: [String: String]
    var requestedWorkingDirectory: String? { workingDirectory }
    private var additionalEnvironment: [String: String]
    let hostedView: GhosttySurfaceScrollView
    private let surfaceView: GhosttyNSView
    private var lastPixelWidth: UInt32 = 0
    private var lastPixelHeight: UInt32 = 0
    private var lastXScale: CGFloat = 0
    private var lastYScale: CGFloat = 0
    private let debugMetadataLock = NSLock()
    private let createdAt: Date = Date()
    private var runtimeSurfaceCreatedAt: Date?
    private var teardownRequestedAt: Date?
    private var teardownRequestReason: String?
    @MainActor private(set) var hcSession: HCPanelSession? {
        // C11H-443: the input policy asks whether the operator pressed a key here.
        didSet {
            hcSession?.lastOperatorKey = { [weak self] in self?.lastOperatorKeystrokeAt }
            // C11-710: a lifted input pause looks at this panel's waiting mail again.
            hcSession?.onInputResumed = { [weak self] in
                guard let self else { return }
                AppDelegate.shared?.workspaceContainingPanel(panelId: self.id, preferredWorkspaceId: self.workspaceId)?
                    .workspace.recheckMailboxDoorbellAfterInputResumed(surfaceId: self.id)
            }
        }
    }
    @MainActor private var hcCompositionChecked = false
    /// C11H-434: the operator ended this panel's terminal and its panel stays
    /// (End All), so the surface keeps its last screen when hc closes the stream.
    @MainActor var hcKeepsScreenAfterEnd = false

    /// C11H-434: whether a surface whose hc stream just ended stays on screen
    /// with its last frame, rather than being freed and replaced by a blank
    /// one. Only this panel's current surface, in a live view, whose terminal
    /// was ended on purpose or has ended. The next owner release frees it.
    @MainActor
    func keepsEndedScreen(_ candidate: ghostty_surface_t) -> Bool {
        guard portalLifecycleState == .live, surface == candidate else { return false }
        if hcKeepsScreenAfterEnd { return true }
        if case .ended? = hcSession?.lifecycle { return true }
        return false
    }

    /// The keep decision a native bridge asks for its surface when its stream ends.
    @MainActor
    func hcKeepsSurface(_ candidate: ghostty_surface_t) -> @MainActor @Sendable () -> Bool {
        { [weak self] in self?.keepsEndedScreen(candidate) ?? false }
    }

    @MainActor
    func configureHCSessionIfNeeded() {
        guard !hcCompositionChecked else { return }
        hcCompositionChecked = true
        #if DEBUG
        if HCTrace.sink == nil { HCTrace.sink = { dlog($0) } }
        #endif
        // C11H-359 (M3): the session finds this panel's terminal by its labels
        // only on the machine the panel was made for.
        HCPanelPlacements.shared.set(hcRemoteTarget.map { .machine($0.machine) } ?? .local, for: id)
        hcSession = HCBackendComposition.shared.makePanelSession(panelID: id)
    }

    private var pendingTextQueue: [Data] = []
    private var pendingTextBytes: Int = 0
    private let maxPendingTextBytes = 1_048_576
    /// Set by `sendSubmitFormText` when the surface is not yet attached.
    /// `flushPendingTextIfNeeded` consumes the flag after writing the
    /// queued bytes, scheduling a synthetic Return outside the
    /// bracketed-paste sequence so the receiving shell or TUI actually
    /// submits the typed line on cold start.
    private var pendingSubmitOnFlush: Bool = false
    private var backgroundSurfaceStartQueued = false
    /// Test seam (C11H-96): when set, a background start request is handed to this sink instead of starting
    /// Ghostty. The request has passed the live/no-surface/not-already-queued guards; calling `finish` stands in
    /// for the main-queue turn that clears the queued flag. Nil in production.
    nonisolated(unsafe) static var backgroundStartSink: ((TerminalSurface, _ finish: @escaping () -> Void) -> Void)?
    #if DEBUG
    private var debugRuntimeStartHoldUntil: TimeInterval?
    private var debugPendingFlushHoldUntil: TimeInterval?

    /// Let a raw-mode PTY oracle start before consuming the actual pre-attach
    /// queue. Explicit release uses the production flush, with a bounded fallback.
    @MainActor
    func debugHoldPendingFlush(_ hold: Bool) {
        let expiry = hold ? ProcessInfo.processInfo.systemUptime + 10 : nil
        debugPendingFlushHoldUntil = expiry
        if let expiry {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.debugPendingFlushHoldUntil == expiry else { return }
                self.debugPendingFlushHoldUntil = nil
                self.flushPendingTextIfNeeded()
            }
        } else {
            flushPendingTextIfNeeded()
        }
    }

    /// A bounded, per-tab fixture for the socket timeout/queue path. It never
    /// tears down a live runtime and automatically releases after ten seconds.
    @MainActor
    func debugHoldRuntimeStart(_ hold: Bool) -> Bool {
        guard !hold || surface == nil else { return false }
        let expiry = hold ? ProcessInfo.processInfo.systemUptime + 10 : nil
        debugRuntimeStartHoldUntil = expiry
        if let expiry {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.debugRuntimeStartHoldUntil == expiry else { return }
                self.debugRuntimeStartHoldUntil = nil
                self.requestBackgroundSurfaceStartIfNeeded()
            }
        } else {
            requestBackgroundSurfaceStartIfNeeded()
        }
        return true
    }
    #endif
    /// Borderless, off-screen `NSWindow` used to bootstrap Ghostty's runtime surface
    /// before AppKit moves the view into a real portal-backed window. Required because
    /// `ghostty_surface_new` (via `attachToView`) gates on `view.window != nil`; for
    /// offscreen surfaces (e.g. `c11 new-surface --no-focus`) the real window never
    /// arrives until the user selects the tab. We attach into this window, let the
    /// PTY spawn, and release it when the real window arrives (`reconcileAttachedWindowIfNeeded`).
    private var headlessStartupWindow: NSWindow?
    fileprivate var surfaceCallbackContext: Unmanaged<GhosttySurfaceCallbackContext>?

    struct InputGenerationStamp: Equatable {
        let nativeGeneration: UInt64
        let hcEpoch: UInt64?
    }
    private var nativeInputGeneration: UInt64 = 0

    #if DEBUG
    // Seams for the delayed-Return call-site tests: a fake native handle, a
    // surface replacement (bumps the input generation) and sinks that observe
    // the Return key and programmatic text. The fake handle must be removed
    // (`installFakeNativeSurfaceForTesting(nil)`) before the surface is released.
    @MainActor func installFakeNativeSurfaceForTesting(_ pointer: ghostty_surface_t?) { surface = pointer }
    /// C11H-160 test seams: a native bridge installed as a real surface's start would, and a barrier run by
    /// replaceEndedHCWithShell right after the old bridge retired (the window in which a reveal can start one).
    @MainActor func installNativeBridgeForTesting(_ bridge: HCNativeBridge) {
        nativeInputGeneration &+= 1; hcHeadlessBridge = nil; hcNativeBridge = bridge
    }
    /// A native-backed bridge as createSurface installs it, with the production removal (generation moves, the
    /// pointer and bridge clear) and no Ghostty calls: output and destruction are no-ops on the fake pointer.
    /// Installs `bridge` as owning a fake native `pointer`, with production's removal and keep decision.
    /// `destroy` stands in for the free.
    @MainActor func installNativeBackedBridgeForTesting(_ bridge: HCNativeBridge, pointer: ghostty_surface_t,
                                                        destroy: @escaping @MainActor @Sendable () -> Void = {}) {
        nativeInputGeneration &+= 1; hcHeadlessBridge = nil; hcNativeBridge = bridge; surface = pointer
        bridge.installProcessor(process: { _ in }, removeFromUse: { [weak self, weak bridge] in
            self?.nativeSurfaceRemovedFromUse(pointer, bridge: bridge)
        }, keepsSurface: hcKeepsSurface(pointer), destroy: destroy)
    }
    @MainActor var nativeBridgeForTesting: HCNativeBridge? { hcNativeBridge }
    @MainActor var nativeInputGenerationForTesting: UInt64 { nativeInputGeneration }
    @MainActor static var replacementRetiredBarrierForTesting: ((TerminalSurface) async -> Void)?
    @MainActor func replaceNativeSurfaceForTesting() { nativeInputGeneration &+= 1 }
    var returnKeySinkForTesting: (() -> Void)?
    var textSinkForTesting: ((Data) -> Void)?
    #endif

    func captureInputGeneration() -> InputGenerationStamp {
        MainActor.assumeIsolated {
            InputGenerationStamp(nativeGeneration: nativeInputGeneration, hcEpoch: hcSession?.inputEpoch)
        }
    }

    func isInputGenerationCurrent(_ stamp: InputGenerationStamp) -> Bool {
        MainActor.assumeIsolated {
            guard surface != nil || hcHeadlessBridge != nil, stamp == captureInputGeneration() else { return false }
            guard let hcSession, hcSession.identity.persistence == .persistent else { return true }
            return hcSession.attachment != nil && hcSession.inputFault == nil
        }
    }

    @MainActor
    func makeHCNativeEncoder() -> any HCInputEncoder {
        let expected = nativeInputGeneration
        return HCNativePasteEncoder(surface: { [weak self] in
            guard let self, self.nativeInputGeneration == expected else { return nil }
            return self.surface
        }, returnDelayNanoseconds: { [weak self] source in
            if source == .feed || source == .mailbox {
                #if DEBUG
                let hold = self.map { FeedAnswerDebugHold.shared.consume(panelID: $0.id) ?? 0 } ?? 0
                #else
                let hold = 0
                #endif
                return UInt64(FeedAnswerTiming.returnDelayMilliseconds(
                    baseDelayMs: TextBoxBehavior.returnKeyDelayMs, debugHoldMs: hold)) * 1_000_000
            }
            return UInt64(max(0, TextBoxBehavior.returnKeyDelayMs)) * 1_000_000
        })
    }

    /// Ticket 12: the machine this panel's hc session runs on, when it is not
    /// this Mac. Fixed at creation; its `cwd` is a remote path, never used for
    /// local cwd tracking or probes. Nil for local panels.
    let hcRemoteTarget: HCRemoteTarget?
    /// C11-727: set once this terminal has run a `c11 ssh` session, and kept
    /// when the panel moves to another workspace or the session ends, so a
    /// plain click on a `c11:` link it printed never follows (fail closed).
    var hasRunOnAnotherMachine = false

    /// The machine and live folder a split of this panel inherits.
    @MainActor var hcRemoteSource: HCRemoteSource? {
        guard let hcRemoteTarget else { return nil }
        var record: HCTerminalRecord?
        if case .live(let live) = hcSession?.lifecycle { record = live }
        return HCRemoteSource(target: hcRemoteTarget, record: record)
    }

    private var hcNativeBridge: HCNativeBridge?
    private var hcRetiringBridge: HCNativeBridge?
    @MainActor private var hcLaunchSpec: HCPanelLaunchSpec?
    #if DEBUG
    /// Supplies only the external configuration input. Replacement identity,
    /// creation, attachment and guarded input still use the production path.
    @MainActor var replacementLaunchSnapshotForTesting: HCNativeLaunchSnapshot?
    #endif
    /// A start that lacked an input (typically the grid, before the first size)
    /// waits here and is retried by `hcStartInputsMayHaveArrived`.
    @MainActor private lazy var hcDeferredStart = HCDeferredStart { [weak self] blocker in
        #if DEBUG
        if let self { dlog("hc.trace start.refused panel=\(self.id.uuidString.prefix(8)) condition=\(blocker.rawValue)") }
        #endif
        // Stays truthful until the retry attaches: unresolved, not exec.
        guard let runtime = self?.hcSession else { return }
        runtime.publish(.unresolved(runtime.identity, .backendNotInstalled))
    }

    /// C11H-112: the bridge of an hc terminal that runs with no Ghostty surface (see `HCHeadless`). Set from
    /// the headless start until a real surface takes over, or the panel closes.
    @MainActor private(set) var hcHeadlessBridge: HCNativeBridge?
    /// C11H-167: a conversation resume typed into this terminal. With a Ghostty surface, the screen guard (the
    /// receipt is the current display). With none (a headless terminal, e.g. a hidden panel's replacement after a
    /// holder loss) no screen receipt ever comes, so hc's own status decides, as for a socket send (C11H-112):
    /// a plain shell or an idle agent takes it. `permitsResume` (the shell reported its prompt) holds either way.
    /// `attemptEpoch` (C11H-272) is the empty prompt a live-shell resume
    /// answers; nil for a replacement terminal's once-only resume.
    @MainActor
    func submitHCConversationResume(text: String, submitReturn: Bool, runtime: HCPanelSession,
                                    attachment: any HCAttachment, attemptEpoch: Date? = nil,
                                    permitsResume: @escaping @MainActor @Sendable () -> Bool) async -> HCInputOutcome {
        if headlessResumeEligible() {
            // Asked again after encoding and before the Return: the shell may leave its prompt, or an agent
            // turn blocked, while the write is queued; a surface that appears takes the screen route instead.
            return await HCConversationResumeSubmission.shared.submit(panelID: id, runtime: runtime, attachment: attachment,
                attemptEpoch: attemptEpoch,
                text: text, submitReturn: submitReturn, permitsResume: permitsResume, screenGuard: nil, returnGuard: nil,
                eligibility: { [weak self] in self?.headlessResumeEligible() ?? false })
        }
        if HCHeadless.sendRoute(hasSurface: surface != nil, hasHeadlessBridge: hcHeadlessBridge != nil) == .statusDecision {
            return .refused(.guardRefused)
        }
        return await HCConversationResumeSubmission.shared.submit(panelID: id, runtime: runtime, attachment: attachment,
            attemptEpoch: attemptEpoch,
            text: text, submitReturn: submitReturn, permitsResume: permitsResume,
            screenGuard: { receipt in receipt.revision == runtime.currentDisplayRevision },
            returnGuard: { receipt in receipt.revision == runtime.currentDisplayRevision })
    }

    /// Headless and hc's current status lets a resume in (C11H-112's send rule, never overridden).
    @MainActor
    private func headlessResumeEligible() -> Bool {
        guard HCHeadless.sendRoute(hasSurface: surface != nil, hasHeadlessBridge: hcHeadlessBridge != nil) == .statusDecision,
              case .deliver = HCHeadless.sendDecision(record: hcLiveRecord, allowUnguarded: false) else { return false }
        return true
    }

    /// The live hc record of this terminal (its agent status), for the headless prompt gate.
    @MainActor var hcLiveRecord: HCTerminalRecord? {
        if case .live(let record)? = hcSession?.lifecycle { return record }
        return nil
    }
    /// Test seams (C11H-112), nil/unused in production: replaces the hc session start of a headless start, so a
    /// test observes the bridge it would start with; and installs a runtime / headless bridge on a surface.
    nonisolated(unsafe) static var headlessStartSink: ((TerminalSurface, HCNativeBridge) -> Void)?
    @MainActor func installHCSessionForTesting(_ runtime: HCPanelSession) { hcSession = runtime; hcCompositionChecked = true }
    @MainActor func setHeadlessBridgeForTesting(_ bridge: HCNativeBridge?) { hcHeadlessBridge = bridge; hcNativeBridge = bridge }
    @MainActor func setLaunchSpecForTesting(_ spec: HCPanelLaunchSpec) { hcLaunchSpec = spec }
    @MainActor func drainHCPendingInputForTesting() { postHCReady() }
    @MainActor private var hcHeadlessGraceTask: Task<Void, Never>?
    @MainActor private var hcHeadlessRestoreObservation: AnyCancellable?

    /// Asks for this panel's hc terminal to be created and attached with no Ghostty surface, per
    /// `HCHeadless.startPolicy`: at once for a restored panel (behind the restore gate), after a short grace
    /// for a new one, so a panel that is about to be shown is created once at its real size. Never types
    /// input; the creation input and the start path are the shown panel's own.
    /// Test seam (C11H-112): observes every headless start request with its `restoring` flag. Nil in production.
    @MainActor static var headlessRequestSink: ((TerminalSurface, _ restoring: Bool) -> Void)?

    @MainActor
    func requestHCHeadlessStart(restoring: Bool) {
        Self.headlessRequestSink?(self, restoring)
        configureHCSessionIfNeeded()
        let persistent = hcSession.map { !HCPanelNativeLaunchPolicy.permitsExec(identity: $0.identity) } ?? false
        switch HCHeadless.startPolicy(persistent: persistent, hasNativeSurface: surface != nil,
                                      hasHeadlessAttachment: hcHeadlessBridge != nil, restoring: restoring) {
        case .leave: return
        case .now:
            // A restored panel reattaches headless only if its terminal is live in hc: an ended or unknown one
            // keeps today's policy (it is replaced or resumed when shown), and nothing is created for it here.
            guard hcHeadlessRestoreObservation == nil, let runtime = hcSession else { return }
            let started = DispatchTime.now().uptimeNanoseconds
            runtime.recordAttachmentProgress(phase: "headless", outcome: "waiting", started: started)
            // Inventory may take longer than the initial lookup budget. Wait
            // for a lifecycle event rather than abandoning the hidden panel.
            // Deliver after @Published's willSet so startup reads the new state.
            hcHeadlessRestoreObservation = runtime.$lifecycle.receive(on: DispatchQueue.main).sink {
                [weak self, weak runtime] lifecycle in
                MainActor.assumeIsolated {
                    guard let self, let runtime, self.hcSession === runtime,
                          self.portalLifecycleState == .live else { return }
                    switch lifecycle {
                    case .live:
                        guard case .live = runtime.lifecycle else { return }
                        self.hcHeadlessRestoreObservation = nil
                        self.hcHeadlessGraceTask?.cancel()
                        self.hcHeadlessGraceTask = nil
                        runtime.recordAttachmentProgress(phase: "headless", outcome: "live", started: started)
                        self.startHCHeadlessNow()
                    case .ended(let proof) where proof.kind == .createRejected && proof.key == nil && runtime.identity.key == nil:
                        // C11-779: this panel's terminal never ran (c11 quit before asking hc for it), so there
                        // is no end to show or resume: a hidden panel gets its first terminal like a new one.
                        // Stays subscribed: an inventory that blinks during the grace drops that start, and the
                        // next answer asks again. A panel with a key had a terminal, whose end is handled below.
                        self.startNeverRunHCHeadlessAfterGrace()
                    case .ended:
                        self.hcHeadlessRestoreObservation = nil
                        self.hcHeadlessGraceTask?.cancel()
                        self.hcHeadlessGraceTask = nil
                        runtime.recordAttachmentProgress(phase: "headless", outcome: "ended", started: started)
                    default: break
                    }
                }
            }
            // Keep the initial diagnostic budget, but its expiry is only a
            // report. The lifecycle subscription stays armed for a slow core.
            hcHeadlessGraceTask?.cancel()
            hcHeadlessGraceTask = Task { @MainActor [weak self, weak runtime] in
                let live = await runtime?.liveRecord(within: HCHeadless.restoredLiveWaitSeconds)
                guard let self, let runtime, !Task.isCancelled,
                      self.hcSession === runtime else { return }
                self.hcHeadlessGraceTask = nil
                if live == nil {
                    runtime.recordAttachmentProgress(phase: "headless", outcome: "waiting", started: started)
                }
                // C11-779: a creation hc never answered is settled once waited out, but only when asked, and a quiet
                // inventory never asks for a hidden panel again. Ask a few times, then leave it to the next event.
                for _ in 0..<HCHeadless.unansweredRechecks {
                    guard case .unresolved = runtime.lifecycle, runtime.identity.key == nil,
                          runtime.identity.creationID != nil else { return }
                    try? await Task.sleep(nanoseconds: HCHeadless.unansweredRecheckNanoseconds)
                    guard self.hcSession === runtime, self.portalLifecycleState == .live else { return }
                    runtime.beginHiddenResolution()
                }
            }
        case .afterGrace:
            guard hcHeadlessGraceTask == nil else { return }
            hcHeadlessGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: HCHeadless.graceNanoseconds)
                guard let self, !Task.isCancelled else { return }
                self.hcHeadlessGraceTask = nil
                self.startHCHeadlessNow()
            }
        }
    }

    @MainActor private var hcNeverRunStartPending = false
    /// The operator ended this panel (End All, End Session): it starts again only on their word.
    @MainActor var hcEndedOnPurpose = false

    /// The start checks for itself that the panel is still open, ended and without a surface or attachment.
    /// A panel ended on purpose during the grace, or carried through the 2.0 migration (its earlier terminal's
    /// end is recorded beside its identity), is not started here.
    @MainActor
    private func startNeverRunHCHeadlessAfterGrace() {
        guard !hcNeverRunStartPending else { return }
        hcNeverRunStartPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: HCHeadless.graceNanoseconds)
            guard let self else { return }
            self.hcNeverRunStartPending = false
            // A shown panel's own start replaces it as it resolves; one under way is left alone.
            guard !self.hcEndedOnPurpose, let runtime = self.hcSession, !runtime.isStartingAttachment,
                  case .ended = runtime.lifecycle,
                  HCPanelRestoreState.shared.entry(for: self.id)?.migrationEnd == nil else { return }
            guard self.surface != nil else { return self.startHCHeadlessNow(replacingEnded: true) }
            // It settled only after that start gave up (a slow inventory, or a creation waited out).
            try? await self.replaceEndedHCWithShell(evenWhenHidden: true)
        }
    }

    /// C11H-196: `replacingEnded` starts a fresh login shell for a panel whose terminal ended with the host (a
    /// reboot) and that was never started this launch: the same start a shown panel makes, headless, with no
    /// launch command or input (the resume is typed later, by the guarded submit).
    @MainActor
    private func startHCHeadlessNow(replacingEnded: Bool = false) {
        guard portalLifecycleState == .live, surface == nil, hcHeadlessBridge == nil,
              let runtime = hcSession, !HCPanelNativeLaunchPolicy.permitsExec(identity: runtime.identity) else { return }
        if replacingEnded {
            guard case .ended = runtime.lifecycle else { return }
        } else {
            guard HCInputReadyQueue.needsStart(runtime, current: hcSession, hasNativeSurface: false) else { return }
        }
        // The restore gate is the shown panel's own: parked now, run when it opens.
        if HCBackendComposition.shared.deferSurfaceStartUntilRestore(panelID: id, start: { [weak self] in
            MainActor.assumeIsolated { self?.resumeParkedHeadlessStart(replacingEnded: replacingEnded) }
        }) { return }
        nativeInputGeneration &+= 1
        let bridge = HCNativeBridge.headless(panelID: id, report: { [weak runtime] outcome in
            Task { @MainActor in runtime?.recordInputOutcome(outcome) }
        })
        hcHeadlessBridge = bridge
        hcNativeBridge = bridge
        if let sink = Self.headlessStartSink { sink(self, bridge); return }
        let managed = managedStartupEnvironment(hcRuntime: runtime)
        startHCSession(runtime, bridge: bridge, managed: managed,
                       command: replacingEnded ? configTemplate?.command : (initialCommand ?? configTemplate?.command),
                       cwd: workingDirectory ?? configTemplate?.workingDirectory,
                       initial: replacingEnded ? nil : (initialInput ?? configTemplate?.initialInput))
        // One creation consumes the caller's input, as a native creation does.
        if !replacingEnded { initialInput = nil }
    }

    /// The restore gate opened for a start parked as headless. A panel whose view is in a real window takes the
    /// normal surface route (it is shown, so it starts at its real size, and a refused surface falls back to
    /// headless); any other starts headless now.
    @MainActor
    private func resumeParkedHeadlessStart(replacingEnded: Bool = false) {
        if let view = attachedView, let window = view.window, !isHeadlessStartupWindow(window),
           portalLifecycleState == .live, surface == nil {
            createSurface(for: view)
        } else {
            startHCHeadlessNow(replacingEnded: replacingEnded)
        }
    }

    /// C11H-196: whether this panel's view is in a real window (shown), not the headless bootstrap window.
    @MainActor var isShownInRealWindow: Bool {
        attachedView?.window.map { !isHeadlessStartupWindow($0) } ?? false
    }

    /// C11H-196: start the fresh terminal for a panel whose terminal ended with the host, shown or not, without
    /// showing it. A panel already started this launch replaces through its own launch spec
    /// (`replaceEndedHCWithShell`, headless when hidden). A panel hidden since restore was never started and has
    /// no launch spec: it takes its own start path headless, which replaces the ended terminal exactly as a shown
    /// panel's start does. Returns once a creation is underway; throws when none could begin (the queue retries).
    @MainActor
    func startHostEndReplacement(startTimeout: TimeInterval = 15) async throws {
        guard let runtime = hcSession, runtime.identity.persistence == .persistent,
              case .ended = runtime.lifecycle else { throw HCUnavailableReason.staleIdentity }
        if hcLaunchSpec != nil {
            try await replaceEndedHCWithShell(evenWhenHidden: true)
            return
        }
        // A shown panel's own start is about to run (or is parked behind the restore gate): let it.
        guard surface == nil, hcHeadlessBridge == nil, portalLifecycleState == .live else {
            throw HCUnavailableReason.cancelled
        }
        startHCHeadlessNow(replacingEnded: true)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(startTimeout * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            guard hcSession === runtime else { throw HCUnavailableReason.staleIdentity }
            if case .ended = runtime.lifecycle {} else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw HCUnavailableReason.deadlineExceeded
    }

    /// A real surface now exists: the headless attachment gives way to it. The terminal is already live in hc,
    /// so the real bridge's attach skips creation, and hc sends it the current screen.
    @MainActor
    func handOffHeadlessHC(to nativeBridge: HCNativeBridge) {
        guard let headless = hcHeadlessBridge, let runtime = hcSession else { return }
        hcHeadlessBridge = nil
        hcHeadlessGraceTask?.cancel()
        hcHeadlessGraceTask = nil
        hcHeadlessRestoreObservation = nil
        runtime.prepareReattach()
        headless.retire {}
        Self.onLeftHeadless(id, workspaceId)
    }

    /// C11H-306: a panel that had no screen got one. Its workspace's held mail looks again, on the screen, instead
    /// of waiting for the held series. A hop to main, never a wait.
    nonisolated(unsafe) static var onLeftHeadless: (_ panelID: UUID, _ workspaceID: UUID?) -> Void = { panelID, workspaceID in
        DispatchQueue.main.async {
            guard let workspaceID, let app = AppDelegate.shared,
                  let manager = app.workspaceManagerFor(workspaceId: workspaceID) ?? app.workspaceManager,
                  let workspace = manager.workspaces.first(where: { $0.id == workspaceID }) else { return }
            workspace.mailboxPanelGotScreen(surfaceId: panelID)
        }
    }

    /// The surface was sized or the panel's view changed: let a waiting hc
    /// start try again. Deferred a turn so it never runs inside the resize.
    @MainActor
    func hcStartInputsMayHaveArrived() {
        guard hcDeferredStart.isWaiting else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.hcDeferredStart.inputsMayHaveArrived() }
        }
    }

    /// One start per native surface, retried while an input is missing. The
    /// grid is empty until the surface has been sized; a view created before
    /// its layout (a panel first shown after a no-window deferral) reaches here
    /// unsized, and nothing else would start it later.
    @MainActor
    private func startHCSession(_ runtime: HCPanelSession, bridge: HCNativeBridge,
                                managed: [String: String], command: String?, cwd: String?, initial: String?) {
        let generation = nativeInputGeneration
        // Decided once: createSurface sets hasCreatedNativeSurface right after
        // this call, so a retry must not read it again (initial-command).
        hcDeferredStart.begin(firstSurface: !HCBackendComposition.shared.hasCreatedNativeSurface) {
            [weak self, weak runtime, weak bridge] firstSurface in
            guard let self, let runtime, let bridge, self.nativeInputGeneration == generation,
                  self.hcSession === runtime, self.hcNativeBridge === bridge else { return .abandoned }
            return self.tryStartHCSession(runtime, bridge: bridge, managed: managed,
                                          command: command, cwd: cwd, initial: initial,
                                          firstSurface: firstSurface)
        }
    }

    /// Returns `.blocked` naming the first missing input, `.started` once the
    /// create/attach task is launched.
    @MainActor
    private func tryStartHCSession(_ runtime: HCPanelSession, bridge: HCNativeBridge,
                                   managed: [String: String], command: String?, cwd: String?,
                                   initial: String?, firstSurface: Bool) -> HCStartOutcome {
        guard let config = GhosttyApp.shared.config else { return .blocked(.ghosttyConfig) }
        // C11H-67: the shard this panel's creation would use, chosen before the
        // environment so its C11_HC_SESSION matches the session hc sets.
        let target = HCBackendComposition.shared.pool?.creationTarget(panelID: id, workspaceID: workspaceId,
                                                                         machine: hcRemoteTarget?.machine)
        guard let configuration = target?.configuration ?? HCBackendComposition.shared.configuration else {
            return .blocked(.hcConfiguration)
        }
        guard let grid = hcSurfaceGrid() ?? (bridge === hcHeadlessBridge ? HCHeadless.grid : nil) else {
            return .blocked(.surfaceGrid)
        }
        guard let snapshot = HCNativeLaunchSnapshot.capture(config,
                initial: firstSurface) else { return .blocked(.launchSnapshot) }
        #if DEBUG
        dlog("hc.trace start panel=\(id.uuidString.prefix(8)) grid=\(grid.columns)x\(grid.rows) " +
             "headless=\(isHeadlessStartupWindow(hostedView.window)) lifecycle=\(runtime.lifecycle)")
        #endif
        let nativeGeneration = nativeInputGeneration
        let home = FileManager.default.homeDirectoryForCurrentUser
        let finalCwd = cwd ?? snapshot.workingDirectory
        // Ghostty's exec order: process environment, shell integration, then
        // global config env overlaid by this panel's own launch environment.
        let tuple = HCShellIntegration.launchTuple(command: snapshot.effectiveCommand(override: command),
            base: snapshot.environment, globalOverrides: snapshot.overrides, panel: managed,
            mode: GhosttyApp.shared.shellIntegrationMode(), configuration: configuration)
        let integratedCommand = tuple.command
        let terminalEnvironment = tuple.environment
        let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
            grid: grid, facts: HCDisplayFacts(), focused: desiredFocusState)
        runtime.reconnectAttachment = { [weak self] record in
            guard let self else { throw HCUnavailableReason.cancelled }
            return try await self.recreateHCAttachment(record)
        }
        runtime.onEnded = { [weak self, weak runtime] evidence in
            guard let self, let runtime, self.hcSession === runtime else { return }
            self.hcPendingInput.failAll(.unavailable, runtime: runtime)
            guard let app = AppDelegate.shared,
                  let manager = app.workspaceManagerFor(workspaceId: self.workspaceId) ?? app.workspaceManager else { return }
            // C11H-232: an agent's terminal ended by an outside signal keeps its panel, with Resume conversation.
            if manager.workspaces.first(where: { $0.id == self.workspaceId })?
                .keepPanelAfterOutsideSignal(panelId: self.id, evidence: evidence, lastLive: runtime.lastLiveRecord) == true {
                return
            }
            // C11H-288: an end for a terminal this run never saw live was found at launch.
            manager.closePanelAfterChildExited(workspaceId: self.workspaceId, surfaceId: self.id,
                                               terminalWasLiveThisRun: runtime.lastLiveRecord != nil)
        }
        runtime.onFallback = { [weak self, weak runtime] in
            Task { @MainActor in
                guard let self, let runtime, self.hcSession === runtime else { return }
                // Launch input held for the rejected creation was never sent;
                // the fallback shell does not inherit it.
                self.hcPendingInput.failAll(.unavailable, runtime: runtime)
                await self.retireHCNativeSurface()
                guard self.portalLifecycleState == .live, runtime.identity.persistence == .nonpersistent,
                      let view = self.attachedView, view.window != nil else { return }
                // The rejected create transmitted nothing. This exec shell is
                // the one permitted fallback and consumes the original input.
                self.initialInput = initial
                self.createSurface(for: view)
            }
        }
        Task { @MainActor [weak self, weak runtime] in
            guard let self, let runtime, self.nativeInputGeneration == nativeGeneration,
                  self.hcSession === runtime, self.hcNativeBridge === bridge else { return }
            guard let rootArgv = snapshot.argv(command: integratedCommand) else {
                runtime.publish(.unresolved(runtime.identity, .invalidLaunchTuple)); return
            }
            // Ticket 12: a remote panel runs that machine's login shell in its
            // remote folder with only the portable environment.
            var launch = HCPanelLaunchSpec.placed(argv: rootArgv,
                localCwd: finalCwd == "home" ? home.path : (finalCwd == "inherit" ? nil : finalCwd),
                environment: terminalEnvironment,
                initialInput: initial.map { HCInitialInput.creation(from: $0) },
                workspaceID: self.workspaceId, remote: self.hcRemoteTarget,
                panelEnvironment: managed, session: target?.name)
            launch.shard = target?.id
            self.hcLaunchSpec = launch
            do {
                let attachment = try await runtime.attachSurface(launch: launch, bridge: bridge, display: display, replaceEnded: true)
                #if DEBUG
                dlog("hc.trace start.attached panel=\(self.id.uuidString.prefix(8)) gen=\(attachment.generation) " +
                     "current=\(self.nativeInputGeneration == nativeGeneration) bound=\(runtime.attachment === attachment)")
                #endif
                self.finishHCStart(runtime: runtime, attachment: attachment, generation: nativeGeneration)
            } catch {
                #if DEBUG
                dlog("hc.trace start.failed panel=\(self.id.uuidString.prefix(8)) error=\(error) lifecycle=\(runtime.lifecycle)")
                #endif
                // HCPanelSession publishes the unresolved/ended state; creating
                // a renderer never grants a second shell or retries a run.
            }
        }
        return .started
    }

    /// Current native grid for the first attach; nil until the surface is sized.
    @MainActor
    private func hcSurfaceGrid() -> HCGridSize? {
        guard let surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        return HCGridSize(columns: size.columns, rows: size.rows)
    }

    @MainActor
    private func retireHCNativeSurface() async {
        guard let bridge = hcNativeBridge ?? hcRetiringBridge else { return }
        hcRetiringBridge = bridge
        await withCheckedContinuation { continuation in bridge.release { continuation.resume() } }
        if hcRetiringBridge === bridge { hcRetiringBridge = nil }
    }

    /// The view a reattach creates its surface in: the real window when the
    /// panel is shown, otherwise the headless bootstrap window (re-adopted, or
    /// created). Nil when the panel is closing or has no view.
    /// A native bridge's retirement takes its surface out of UI use (before output retirement can free it):
    /// a new input generation, no surface, the bridge parked as retiring.
    @MainActor
    private func nativeSurfaceRemovedFromUse(_ removed: ghostty_surface_t, bridge: HCNativeBridge?) {
        guard surface == removed else { return }
        nativeInputGeneration &+= 1
        surface = nil
        surfaceCallbackContext = nil
        hcRetiringBridge = bridge
        hcNativeBridge = nil
    }

    @MainActor
    private func hcReattachView() -> GhosttyNSView? {
        guard portalLifecycleState == .live, let view = attachedView else { return nil }
        if view.window == nil { ensureHeadlessStartupWindowIfNeeded(reason: "hc-reattach") }
        return view.window != nil ? view : nil
    }

    @MainActor
    func recreateHCAttachment(_ record: HCTerminalRecord) async throws -> any HCAttachment {
        guard let runtime = hcSession, let launch = hcLaunchSpec,
              runtime.identity.key == nil || runtime.identity.key == record.key else { throw HCUnavailableReason.staleIdentity }
        // C11H-112: a terminal running headless reconnects headless: a new headless bridge at the fixed grid
        // replaces the dead one through the same runtime attachment path, with no Ghostty surface or window. A
        // real surface still takes over through `handOffHeadlessHC` when one is created.
        if surface == nil, hcHeadlessBridge != nil {
            guard portalLifecycleState == .live else { throw HCUnavailableReason.cancelled }
            runtime.prepareReattach()
            await retireHCNativeSurface()
            guard portalLifecycleState == .live, surface == nil, hcSession === runtime else { throw HCUnavailableReason.cancelled }
            nativeInputGeneration &+= 1
            let bridge = HCNativeBridge.headless(panelID: id, report: { [weak runtime] outcome in
                Task { @MainActor in runtime?.recordInputOutcome(outcome) }
            })
            hcHeadlessBridge = bridge
            hcNativeBridge = bridge
            runtime.publish(.live(record))
            let expected = nativeInputGeneration
            let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
                grid: HCHeadless.grid, facts: HCDisplayFacts(), focused: false)
            let attached = try await runtime.attachSurface(launch: launch, bridge: bridge, display: display)
            guard expected == nativeInputGeneration, runtime.attachment === attached else {
                attached.detach(); throw HCUnavailableReason.cancelled
            }
            postHCReady()
            return attached
        }
        // A hidden panel (a tab never mounted, or a host parked by portal
        // churn) reattaches in the headless bootstrap window, as its first
        // start did. Check before tearing down: retiring the surface and then
        // refusing for want of a window left the panel with neither.
        #if DEBUG
        dlog("hc.trace reattach panel=\(id.uuidString.prefix(8)) surface=\(surface != nil) " +
             "view=\(attachedView != nil) window=\(attachedView?.window != nil) headless=\(isHeadlessStartupWindow(hostedView.window))")
        #endif
        guard hcReattachView() != nil else { throw HCUnavailableReason.cancelled }
        // The attachment bound to the surface about to be retired is dead; if it
        // stayed bound, attachSurface below would return it (C11H-82).
        runtime.prepareReattach()
        await retireHCNativeSurface()
        guard let view = hcReattachView() else {
            #if DEBUG
            dlog("hc.trace reattach.cancelled panel=\(id.uuidString.prefix(8)) reason=noView-afterRetire")
            #endif
            throw HCUnavailableReason.cancelled
        }
        runtime.publish(.live(record))
        createSurface(for: view, startHC: false)
        guard let bridge = hcNativeBridge, let grid = hcSurfaceGrid() else {
            #if DEBUG
            dlog("hc.trace reattach.noSurface panel=\(id.uuidString.prefix(8)) surface=\(surface != nil) bridge=\(hcNativeBridge != nil)")
            #endif
            throw HCUnavailableReason.backendNotInstalled
        }
        let expected = nativeInputGeneration
        let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
            grid: grid, facts: HCDisplayFacts(), focused: desiredFocusState)
        let attached = try await runtime.attachSurface(launch: launch, bridge: bridge, display: display)
        guard expected == nativeInputGeneration, runtime.attachment === attached else {
            attached.detach(); throw HCUnavailableReason.cancelled
        }
        postHCReady()
        return attached
    }

    /// Replace an `.ended` persistent terminal with a plain login shell in the
    /// same panel. The caller already holds authoritative ended evidence.
    /// Detaches the stale attachment, retires the old native surface, and
    /// attaches a new terminal created with no agent argv and no initial input;
    /// `replaceEnded` publishes 3A's creation provenance. Never creates when
    /// the lifecycle is not `.ended`, and never retries a failed create.
    ///
    /// C11H-160: `evenWhenHidden` is for an end mid-session (a holder loss in
    /// a workspace nobody is looking at): a panel that is not shown gets its
    /// replacement headless (C11H-112's bridge at the fixed grid), so its
    /// conversation resumes now; a real surface takes over when it is shown.
    /// Startup's own resolution passes false and keeps today's rule.
    @MainActor
    func replaceEndedHCWithShell(evenWhenHidden: Bool = false) async throws {
        guard let runtime = hcSession, runtime.identity.persistence == .persistent,
              case .ended = runtime.lifecycle, let previous = hcLaunchSpec else {
            throw HCUnavailableReason.staleIdentity
        }
        let snapshot: HCNativeLaunchSnapshot?
        #if DEBUG
        if let fixture = replacementLaunchSnapshotForTesting { snapshot = fixture }
        else { snapshot = GhosttyApp.shared.config.flatMap { HCNativeLaunchSnapshot.capture($0, initial: false) } }
        #else
        snapshot = GhosttyApp.shared.config.flatMap { HCNativeLaunchSnapshot.capture($0, initial: false) }
        #endif
        guard let snapshot else {
            throw HCUnavailableReason.staleIdentity
        }
        // Everything that can refuse comes before anything is torn down: at
        // startup, a hidden panel or a surface not yet in a window leaves the
        // dead terminal exactly as it was for startup's own replacement to take.
        let shown = attachedView?.window.map { !isHeadlessStartupWindow($0) } ?? false
        guard portalLifecycleState == .live, shown || evenWhenHidden else {
            throw HCUnavailableReason.cancelled
        }
        guard let argv = snapshot.argv(override: nil) else {
            throw HCUnavailableReason.invalidLaunchTuple
        }
        // Same shard as the environment it reuses (C11H-67), and the same machine (C11H-434).
        let launch = previous.replacingEndedWithShell(argv: argv)
        hcPendingInput.failAll(.cancelled, runtime: runtime)
        // Retires the dead terminal's reconnect owner along with its attachment.
        // The bridge this replacement retires; any other bridge installed during retirement is a start that won.
        let retiring = hcNativeBridge
        guard runtime.prepareEndedReplacement() else { throw HCUnavailableReason.staleIdentity }
        await retireHCNativeSurface()
        #if DEBUG
        if let barrier = Self.replacementRetiredBarrierForTesting { await barrier(self) }
        #endif
        guard portalLifecycleState == .live, hcSession === runtime else { throw HCUnavailableReason.cancelled }
        // Re-read after the suspension, by identity: the old bridge's own removal moves the input generation and
        // clears the bridge, so only a different bridge installed meanwhile (a native start begun by a reveal) means
        // another start owns this panel. Let it settle, then replace through that bridge; never overwrite it.
        // With no such bridge, continue through the current view's native or headless creation (C11H-160, Astra).
        if let bridge = hcNativeBridge, bridge !== retiring, bridge !== hcHeadlessBridge {
            let expected = nativeInputGeneration
            let grid = surface != nil ? (hcSurfaceGrid() ?? HCHeadless.grid) : HCHeadless.grid
            let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
                grid: grid, facts: HCDisplayFacts(), focused: desiredFocusState)
            await runtime.settleStart()
            guard expected == nativeInputGeneration, hcNativeBridge === bridge, hcSession === runtime else {
                throw HCUnavailableReason.cancelled
            }
            let attached: any HCAttachment
            if let bound = runtime.attachment { attached = bound }
            else {
                attached = try await runtime.attachSurface(launch: hcLaunchSpec ?? launch, bridge: bridge, display: display,
                                                           replaceEnded: true)
            }
            guard expected == nativeInputGeneration, hcNativeBridge === bridge, runtime.attachment === attached else {
                throw HCUnavailableReason.cancelled
            }
            postHCReady()
            return
        }
        let shownNow = attachedView?.window.map { !isHeadlessStartupWindow($0) } ?? false
        if !shownNow {
            hcLaunchSpec = launch
            nativeInputGeneration &+= 1
            let bridge = HCNativeBridge.headless(panelID: id, report: { [weak runtime] outcome in
                Task { @MainActor in runtime?.recordInputOutcome(outcome) }
            })
            hcHeadlessBridge = bridge
            hcNativeBridge = bridge
            let expected = nativeInputGeneration
            let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
                grid: HCHeadless.grid, facts: HCDisplayFacts(), focused: false)
            let attached = try await runtime.attachSurface(launch: launch, bridge: bridge, display: display, replaceEnded: true)
            // Only an attachment made for this bridge counts: a start that took over meanwhile keeps its own.
            guard expected == nativeInputGeneration, hcNativeBridge === bridge, runtime.attachment === attached else {
                if runtime.attachment !== attached { attached.detach() }
                throw HCUnavailableReason.cancelled
            }
            postHCReady()
            return
        }
        guard let view = attachedView, view.window != nil else { throw HCUnavailableReason.cancelled }
        hcLaunchSpec = launch
        createSurface(for: view, startHC: false)
        guard let bridge = hcNativeBridge, let grid = hcSurfaceGrid() else {
            throw HCUnavailableReason.backendNotInstalled
        }
        let expected = nativeInputGeneration
        let display = HCDisplayState(revision: HCDisplayRevision(attachmentGeneration: 0, displayGeneration: 0),
            grid: grid, facts: HCDisplayFacts(), focused: desiredFocusState)
        let attached = try await runtime.attachSurface(launch: launch, bridge: bridge, display: display,
                                                       replaceEnded: true)
        guard expected == nativeInputGeneration, runtime.attachment === attached else {
            attached.detach(); throw HCUnavailableReason.cancelled
        }
        postHCReady()
    }

    /// A start's attach came back bound. Launch input held for the first bind belongs to the terminal, not to
    /// the surface start that ran it (C11H-218): `createSurface` moves the input generation before it can park or
    /// fail, so a headless or background start whose attach lands after that would skip the drain, the launch
    /// line would never be typed, and every later send would wait behind it as "reconnecting". The bound runtime
    /// drains it either way; only the current generation's start announces the surface ready.
    @MainActor
    func finishHCStart(runtime: HCPanelSession, attachment: any HCAttachment, generation: UInt64) {
        guard hcSession === runtime, runtime.attachment === attachment else { return }
        guard nativeInputGeneration == generation else {
            hcPendingInput.drain(runtime: runtime, panelID: id)
            return
        }
        postHCReady()
    }

    @MainActor
    private func postHCReady() {
        if let runtime = hcSession { hcPendingInput.drain(runtime: runtime, panelID: id) }
        NotificationCenter.default.post(name: .terminalSurfaceDidBecomeReady, object: self,
            userInfo: ["surfaceId": id, "workspaceId": workspaceId])
    }

    /// Tracks the last focus state to avoid sending redundant focus events.
    /// This prevents prompt redraw issues with zsh themes like Powerlevel10k.
    private var desiredFocusState: Bool = false
    private var lastFocusState: Bool?
#if DEBUG
    private var needsConfirmCloseOverrideForTesting: Bool?
    var hasLiveProcessOverrideForTesting: Bool?

    /// Test-only accessor that concatenates `pendingTextQueue` into a single
    /// string. Used by the Phase 1 snapshot round-trip acceptance fixture
    /// (and future layout-executor harnesses) to verify what `sendText`
    /// queued before the live Ghostty surface came up.
    ///
    /// `TerminalSurface` is an `NSView`; AppKit conventions put its state
    /// on the main actor. The `@MainActor` annotation here makes the race
    /// impossible by construction: any off-main caller would fail to
    /// compile. Existing callers (the acceptance harness, future
    /// executor tests) already run on the main actor so no behavioural
    /// change.
    @MainActor
    var pendingInitialInputForTests: String {
        var bytes = Data()
        for chunk in pendingTextQueue { bytes.append(chunk) }
        return String(data: bytes, encoding: .utf8) ?? ""
    }

    /// Test-only accessor mirroring `pendingInitialInputForTests`: reports
    /// whether a submit (synthetic Return) is armed to fire when the pending
    /// text flushes on surface attach. The layout-executor harness uses it to
    /// distinguish a blueprint's `submit: true` leaf (routed through
    /// `sendSubmitFormText`, which sets this on a not-yet-attached surface)
    /// from the default type-but-don't-submit path (`sendText`, which does
    /// not). Same `@MainActor` rationale as the accessor above.
    @MainActor
    var pendingSubmitOnFlushForTests: Bool {
        pendingSubmitOnFlush
    }

    @MainActor
    var appliedFocusForTests: Bool? { lastFocusState }
#endif
    private enum PortalLifecycleState: String {
        case live
        case closing
        case closed
    }
    private struct PortalHostLease {
        let hostId: ObjectIdentifier
        let order: UInt64
        let areaId: UUID?
        let inWindow: Bool
        let area: CGFloat
    }
    private var portalLifecycleState: PortalLifecycleState = .live
    private var portalLifecycleGeneration: UInt64 = 1
    private var activePortalHostLease: PortalHostLease?
    // Assigned once per host-to-surface assignment, never on a geometry
    // callback. While a lease is held, only a newer host may take it over.
    // After release the high-water mark no longer gates: SwiftUI can dismantle
    // the newer host and keep the older one (an area's split collapsing), and
    // that survivor must be able to reclaim or the terminal never rebinds.
    private static var nextPortalHostOrder: UInt64 = 0
    private var latestPortalHostOrder: UInt64 = 0
    private var latestPortalAreaId: UUID?
    // Hosts SwiftUI still holds for this terminal. A host asks for the lease
    // only from its own update and geometry callbacks, so when the holder is
    // dismantled after a survivor's last geometry tick (an area collapsing
    // through a host that never reached a window), nothing asks the survivor
    // again and the terminal stays drawn at its old frame. Releasing the lease
    // re-offers it to these hosts.
    private struct PortalHostCandidate {
        weak var host: AnyObject?
        let order: UInt64
        let reclaim: () -> Void
    }
    private var portalHostCandidates: [ObjectIdentifier: PortalHostCandidate] = [:]
    private var portalHostReofferScheduled = false

    static func allocatePortalHostOrder() -> UInt64 {
        nextPortalHostOrder += 1
        return nextPortalHostOrder
    }
    @Published var searchState: SearchState? = nil {
	        didSet {
	            if let searchState {
	                hostedView.cancelFocusRequest()
#if DEBUG
                dlog("find.searchState created tab=\(workspaceId.uuidString.prefix(5)) surface=\(id.uuidString.prefix(5))")
#endif
                searchNeedleCancellable = searchState.$needle
                    .removeDuplicates()
                    .map { needle -> AnyPublisher<String, Never> in
                        if needle.isEmpty || needle.count >= 3 {
                            return Just(needle).eraseToAnyPublisher()
                        }

                        return Just(needle)
                            .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
                            .eraseToAnyPublisher()
                    }
                    .switchToLatest()
                    .sink { [weak self] needle in
#if DEBUG
                        dlog("find.needle updated tab=\(self?.workspaceId.uuidString.prefix(5) ?? "?") surface=\(self?.id.uuidString.prefix(5) ?? "?") chars=\(needle.count)")
#endif
                        _ = self?.performBindingAction("search:\(needle)")
                    }
            } else if oldValue != nil {
                searchNeedleCancellable = nil
#if DEBUG
                dlog("find.searchState cleared tab=\(workspaceId.uuidString.prefix(5)) surface=\(id.uuidString.prefix(5))")
#endif
                _ = performBindingAction("end_search")
            }
        }
    }
    @Published private(set) var keyboardCopyModeActive: Bool = false
    private var searchNeedleCancellable: AnyCancellable?
    var currentKeyStateIndicatorText: String? { surfaceView.currentKeyStateIndicatorText }

    init(
        id: UUID? = nil,
        workspaceId: UUID,
        context: ghostty_surface_context_e,
        configTemplate: ghostty_surface_config_s?,
        workingDirectory: String? = nil,
        initialCommand: String? = nil,
        initialInput: String? = nil,
        initialEnvironmentOverrides: [String: String] = [:],
        additionalEnvironment: [String: String] = [:],
        remoteTarget: HCRemoteTarget? = nil
    ) {
        self.id = id ?? UUID()
        self.hcRemoteTarget = remoteTarget
        self.workspaceId = workspaceId
        self.surfaceContext = context
        self.configTemplate = configTemplate.map(OwnedTerminalSurfaceConfig.init)
        self.workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = initialCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialCommand = (trimmedCommand?.isEmpty == false) ? trimmedCommand : nil
        self.initialInput = (initialInput?.isEmpty == false) ? initialInput : nil
        self.initialEnvironmentOverrides = Self.mergedNormalizedEnvironment(base: [:], overrides: initialEnvironmentOverrides)
        self.additionalEnvironment = Self.mergedNormalizedEnvironment(base: [:], overrides: additionalEnvironment)
        // Match Ghostty's own SurfaceView: ensure a non-zero initial frame so the backing layer
        // has non-zero bounds and the renderer can initialize without presenting a blank/stretched
        // intermediate frame on the first real resize.
        let view = GhosttyNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        self.surfaceView = view
        self.hostedView = GhosttySurfaceScrollView(surfaceView: view)
        MainActor.assumeIsolated { configureHCSessionIfNeeded() }
        // Surface is created when attached to a view
        hostedView.attachSurface(self)
        TerminalSurfaceRegistry.shared.register(self)

        // Surfaces with startup work (`initialCommand` or `initialInput`) must spawn their PTY before
        // the user focuses the workspace; otherwise the agent restore / cold-boot
        // path stalls until the operator selects the tab. Ghostty's surface creation
        // expects a non-nil `view.window`, so we install the view in a hidden
        // bootstrap window now and swap to the real window when AppKit moves it there.
        if self.initialCommand != nil || self.initialInput != nil {
            MainActor.assumeIsolated {
                scheduleHeadlessRuntimeStartIfNeeded(reason: "startup")
            }
        }
    }


    func updateWorkspaceId(_ newWorkspaceId: UUID) {
        workspaceId = newWorkspaceId
        attachedView?.workspaceId = newWorkspaceId
        surfaceView.workspaceId = newWorkspaceId
    }

    // MARK: - Headless startup window
    //
    // Ghostty's surface creation gates on `view.window != nil` so that constructing
    // a `TerminalSurface` (e.g. for a model-only restore, a unit test, or a
    // background workspace) does not spawn a PTY. The trouble is real surfaces
    // created via `c11 new-surface --no-focus` are also off-window — SwiftUI never
    // mounts an unselected tab's view, so `attachToView` defers indefinitely and
    // `c11 send` quietly queues into oblivion.
    //
    // The fix (mirrored from manaflow-ai/cmux PR #4233) is to install the view in
    // a borderless, off-screen `NSWindow` long enough for `ghostty_surface_new` to
    // succeed, then swap to the real window when AppKit eventually mounts the view
    // for real. The headless window is invisible to the operator (`alphaValue = 0`,
    // `.ignoresMouseEvents`, excluded from the windows menu) and is released as
    // soon as `attachToView` fires for the real portal window.
    @MainActor
    private func scheduleHeadlessRuntimeStartIfNeeded(reason: String) {
        startRuntimeUsingHeadlessWindowIfNeeded(reason: reason)
    }

    @MainActor
    private func startRuntimeUsingHeadlessWindowIfNeeded(reason: String) {
        guard portalLifecycleState == .live, surface == nil else { return }
        ensureHeadlessStartupWindowIfNeeded(reason: reason)
        hostedView.attachSurface(self)
    }

    @MainActor
    private func ensureHeadlessStartupWindowIfNeeded(reason: String) {
        guard portalLifecycleState == .live, hostedView.window == nil else { return }
        // Portal churn can park the host while its bootstrap window survives.
        // Re-adopt it instead of leaving the cold start permanently unattached.
        if let window = headlessStartupWindow, let contentView = window.contentView {
            hostedView.frame = contentView.bounds
            contentView.addSubview(hostedView)
            return
        }

        let width = max(surfaceView.bounds.width, CGFloat(800))
        let height = max(surfaceView.bounds.height, CGFloat(600))
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.isExcludedFromWindowsMenu = true

        let contentView = NSView(frame: frame)
        hostedView.frame = contentView.bounds
        hostedView.autoresizingMask = [.width, .height]
        headlessStartupWindow = window
        hostedView.setVisibleInUI(false)
        hostedView.setActive(false)
        contentView.addSubview(hostedView)
        window.contentView = contentView

#if DEBUG
        dlog(
            "surface.headless_window.create surface=\(id.uuidString.prefix(8)) " +
            "reason=\(reason) window=\(ObjectIdentifier(window))"
        )
#endif
    }

    @MainActor
    private func releaseHeadlessStartupWindowIfNeeded(for view: GhosttyNSView) {
        guard let window = headlessStartupWindow else { return }
        guard let currentWindow = view.window, currentWindow !== window else { return }
        headlessStartupWindow = nil
        window.contentView = nil
        window.close()
#if DEBUG
        dlog(
            "surface.headless_window.release surface=\(id.uuidString.prefix(8)) " +
            "realWindow=\(ObjectIdentifier(currentWindow))"
        )
#endif
    }

    private func closeHeadlessStartupWindowIfNeeded() {
        let startupWindow = headlessStartupWindow
        headlessStartupWindow = nil
        guard let startupWindow else { return }

        let closeStartupWindow = {
            startupWindow.contentView = nil
            startupWindow.close()
        }
        if Thread.isMainThread {
            closeStartupWindow()
        } else {
            DispatchQueue.main.async(execute: closeStartupWindow)
        }
    }

    @MainActor
    func reconcileAttachedWindowIfNeeded(for view: GhosttyNSView) {
        guard attachedView === view else { return }
        releaseHeadlessStartupWindowIfNeeded(for: view)
        guard let screen = view.window?.screen ?? NSScreen.main,
              let displayID = screen.displayID else { return }
        // Reached from `updateNSView` on every SwiftUI update, so it must not
        // re-push an id the renderer already has. See `GhosttyDisplayIDGate`.
        applyDisplayID(displayID, force: false)
    }

    /// Hand a display id to the Ghostty renderer, subject to `displayIDGate`.
    ///
    /// Pass `force: true` only from the sites that re-assert an *unchanged* id on
    /// purpose — surface creation, focus gain, split/topology churn, window and
    /// screen moves. Everything reached from `updateNSView` passes `force: false`.
    func applyDisplayID(_ displayID: UInt32, force: Bool) {
        guard let surface else { return }
        guard displayIDGate.admit(displayID, force: force) else {
#if DEBUG
            // `push + skip` over a session is what the pre-gate code sent to the
            // renderer mailbox; `push` alone is what this code sends.
            dlog("surface.displayId.skip surface=\(id.uuidString.prefix(5)) display=\(displayID)")
#endif
            return
        }
#if DEBUG
        dlog(
            "surface.displayId.push surface=\(id.uuidString.prefix(5)) " +
            "display=\(displayID) force=\(force ? 1 : 0)"
        )
#endif
        ghostty_surface_set_display_id(surface, displayID)
    }

    /// Forget the last display id handed to the runtime, so the next `force: false`
    /// push reaches it. For callers that know the renderer's display-link state may
    /// have moved underneath us without the id changing.
    func invalidateDisplayIDMemo() {
        displayIDGate.invalidate()
    }

    private static func mergedNormalizedEnvironment(
        base: [String: String],
        overrides: [String: String]
    ) -> [String: String] {
        var merged: [String: String] = [:]
        merged.reserveCapacity(base.count + overrides.count)
        for (rawKey, value) in base {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            merged[key] = value
        }
        for (rawKey, value) in overrides {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            merged[key] = value
        }
        return merged
    }

    static func mergedStartupEnvironment(
        base: [String: String],
        protectedKeys: Set<String>,
        additionalEnvironment: [String: String],
        initialEnvironmentOverrides: [String: String]
    ) -> [String: String] {
        var merged = base
        for (key, value) in additionalEnvironment where !key.isEmpty && !value.isEmpty && !protectedKeys.contains(key) {
            merged[key] = value
        }
        for (key, value) in initialEnvironmentOverrides where !protectedKeys.contains(key) {
            merged[key] = value
        }
        return merged
    }

    func isAttached(to view: GhosttyNSView) -> Bool {
        attachedView === view && surface != nil
    }

    func portalBindingGeneration() -> UInt64 {
        portalLifecycleGeneration
    }

    func portalBindingStateLabel() -> String {
        portalLifecycleState.rawValue
    }

    private func withDebugMetadataLock<T>(_ body: () -> T) -> T {
        debugMetadataLock.lock()
        defer { debugMetadataLock.unlock() }
        return body()
    }

    func debugCreatedAt() -> Date {
        withDebugMetadataLock { createdAt }
    }

    func debugRuntimeSurfaceCreatedAt() -> Date? {
        withDebugMetadataLock { runtimeSurfaceCreatedAt }
    }

    func debugTeardownRequest() -> (requestedAt: Date?, reason: String?) {
        withDebugMetadataLock { (teardownRequestedAt, teardownRequestReason) }
    }

    func debugLastKnownWorkspaceId() -> UUID {
        workspaceId
    }

    func debugSurfaceContextLabel() -> String {
        cmuxSurfaceContextName(surfaceContext)
    }

    func debugInitialCommand() -> String? {
        initialCommand
    }

    func debugPortalHostLease() -> (hostId: String?, inWindow: Bool?, area: CGFloat?) {
        guard let activePortalHostLease else {
            return (nil, nil, nil)
        }
        return (
            hostId: String(describing: activePortalHostLease.hostId),
            inWindow: activePortalHostLease.inWindow,
            area: activePortalHostLease.area
        )
    }

    func canAcceptPortalBinding(expectedSurfaceId: UUID?, expectedGeneration: UInt64?) -> Bool {
        guard portalLifecycleState == .live else { return false }
        if let expectedSurfaceId, expectedSurfaceId != id {
            return false
        }
        if let expectedGeneration, expectedGeneration != portalLifecycleGeneration {
            return false
        }
        return true
    }

    private static let portalHostAreaThreshold: CGFloat = 4

    private static func portalHostArea(for bounds: CGRect) -> CGFloat {
        max(0, bounds.width) * max(0, bounds.height)
    }

    private static func portalHostIsUsable(_ lease: PortalHostLease) -> Bool {
        lease.inWindow && lease.area > portalHostAreaThreshold
    }

    func claimPortalHost(
        hostId: ObjectIdentifier,
        order: UInt64,
        areaId: UUID? = nil,
        currentAreaId: UUID? = nil,
        inWindow: Bool,
        bounds: CGRect,
        reason: String
    ) -> Bool {
        guard portalLifecycleState == .live, areaId == currentAreaId else { return false }
        // Validate against the model's current area before considering order.
        // Moving back to an older retained host in another area is legitimate;
        // callbacks from the area just left must not rearm their obsolete lease.
        if latestPortalAreaId != currentAreaId {
            activePortalHostLease = nil
            latestPortalHostOrder = 0
            latestPortalAreaId = currentAreaId
        }
        let next = PortalHostLease(
            hostId: hostId,
            order: order,
            areaId: areaId,
            inWindow: inWindow,
            area: Self.portalHostArea(for: bounds)
        )
        if order < latestPortalHostOrder {
            // An older host reclaims only an unheld lease, and only once it is
            // usable, so a stale placeholder cannot take the terminal. A newer
            // host needs no usability check here: the takeover rule below
            // already keeps a usable holder from yielding to a placeholder.
            guard activePortalHostLease == nil, Self.portalHostIsUsable(next) else { return false }
        }
        if let current = activePortalHostLease, current.hostId != hostId {
            // A newly mounted, equally sized host wins as soon as it is usable.
            // A zero-sized placeholder must not displace a working portal yet.
            guard order > current.order else { return false }
            guard !Self.portalHostIsUsable(current) || Self.portalHostIsUsable(next) else { return false }
        }
        activePortalHostLease = next
        latestPortalHostOrder = order
#if DEBUG
        dlog("terminal.portal.host.claim surface=\(id.uuidString.prefix(5)) reason=\(reason) host=\(hostId) order=\(order)")
#endif
        return true
    }

    @discardableResult
    func releasePortalHostIfOwned(hostId: ObjectIdentifier, order: UInt64, reason: String) -> Bool {
        guard let current = activePortalHostLease,
              current.hostId == hostId, current.order == order else { return false }
        activePortalHostLease = nil
        portalHostCandidates.removeValue(forKey: hostId)
#if DEBUG
        dlog("terminal.portal.host.release surface=\(id.uuidString.prefix(5)) reason=\(reason) host=\(hostId) order=\(order)")
#endif
        schedulePortalHostReoffer()
        return true
    }

    /// `reclaim` runs the host's own geometry callback, which claims the lease
    /// and binds the terminal there. It should do nothing unless the host can
    /// show the terminal now.
    func registerPortalHostCandidate(_ host: AnyObject, order: UInt64, reclaim: @escaping () -> Void) {
        guard portalLifecycleState == .live else { return }
        let hostId = ObjectIdentifier(host)
        if portalHostCandidates[hostId] == nil {
            portalHostCandidates = portalHostCandidates.filter { $0.value.host != nil }
        }
        portalHostCandidates[hostId] = PortalHostCandidate(host: host, order: order, reclaim: reclaim)
    }

    /// The stored reclaim reads the host's current callback, so a host needs
    /// registering only once per assignment, not on every SwiftUI update.
    func isPortalHostCandidate(_ host: AnyObject, order: UInt64) -> Bool {
        guard let candidate = portalHostCandidates[ObjectIdentifier(host)] else { return false }
        return candidate.host === host && candidate.order == order
    }

    func unregisterPortalHostCandidate(hostId: ObjectIdentifier) {
        portalHostCandidates.removeValue(forKey: hostId)
    }

    private func schedulePortalHostReoffer() {
        guard !portalHostReofferScheduled else { return }
        portalHostCandidates = portalHostCandidates.filter { $0.value.host != nil }
        guard !portalHostCandidates.isEmpty else { return }
        portalHostReofferScheduled = true
        // On the next main turn, so SwiftUI finishes the transaction first: a
        // successor host it is mounting claims through its own update, and a
        // host it is dismantling has left the candidates.
        DispatchQueue.main.async { [weak self] in
            self?.reofferPortalHostLease()
        }
    }

    private func reofferPortalHostLease() {
        portalHostReofferScheduled = false
        guard portalLifecycleState == .live, activePortalHostLease == nil else { return }
        let candidates = portalHostCandidates.values
            .filter { $0.host != nil }
            .sorted { $0.order > $1.order }
        for candidate in candidates {
            candidate.reclaim()
            if activePortalHostLease != nil {
#if DEBUG
                dlog("terminal.portal.host.reoffer surface=\(id.uuidString.prefix(5)) order=\(candidate.order) candidates=\(candidates.count)")
#endif
                return
            }
        }
    }

    private func recordTeardownRequest(reason: String) {
        withDebugMetadataLock {
            if teardownRequestedAt == nil {
                teardownRequestedAt = Date()
            }
            if let existing = teardownRequestReason, !existing.isEmpty {
                return
            }
            teardownRequestReason = reason
        }
    }

    private func recordRuntimeSurfaceCreation() {
        withDebugMetadataLock {
            runtimeSurfaceCreatedAt = Date()
        }
    }

    func beginPortalCloseLifecycle(reason: String) {
        guard portalLifecycleState != .closed else { return }
        guard portalLifecycleState != .closing else { return }
        recordTeardownRequest(reason: reason)
        portalLifecycleState = .closing
        portalLifecycleGeneration &+= 1
        portalHostCandidates.removeAll()
#if DEBUG
        dlog(
            "surface.lifecycle.close.begin surface=\(id.uuidString.prefix(5)) " +
            "workspace=\(workspaceId.uuidString.prefix(5)) reason=\(reason) " +
            "generation=\(portalLifecycleGeneration)"
        )
#endif
    }

    private func markPortalLifecycleClosed(reason: String) {
        guard portalLifecycleState != .closed else { return }
        portalLifecycleState = .closed
        portalLifecycleGeneration &+= 1
#if DEBUG
        dlog(
            "surface.lifecycle.close.sealed surface=\(id.uuidString.prefix(5)) " +
            "workspace=\(workspaceId.uuidString.prefix(5)) reason=\(reason) " +
            "generation=\(portalLifecycleGeneration)"
        )
#endif
    }

    /// Explicitly free the Ghostty runtime surface. Idempotent — safe to call
    /// before deinit; deinit will skip the free if already torn down.
    @MainActor
    func teardownSurface() {
        HCBackendComposition.shared.cancelDeferredSurfaceStart(panelID: id)
        hcDeferredStart.cancel()
        nativeInputGeneration &+= 1
        let nativeBridge = hcNativeBridge
        hcNativeBridge = nil
        hcHeadlessBridge = nil
        hcHeadlessGraceTask?.cancel()
        hcHeadlessGraceTask = nil
        hcHeadlessRestoreObservation = nil
        hcPendingInput.failAll(.cancelled, runtime: hcSession)
        hcSession?.detachSurface()
        recordTeardownRequest(reason: "surface.teardown")
        markPortalLifecycleClosed(reason: "teardown")
        closeHeadlessStartupWindowIfNeeded()

        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil

        let surfaceToFree = surface
        surface = nil

        if let nativeBridge {
            // Bridge owns both callback contexts and native free. Main never
            // waits for the output queue that may be waiting for main events.
            nativeBridge.release {}
            return
        }

        guard let surfaceToFree else {
            callbackContext?.release()
            return
        }

        Task { @MainActor in
            // Keep free behavior aligned with deinit: perform the runtime teardown on
            // the next main-actor turn so SIGHUP delivery is deterministic but non-reentrant.
            ghostty_surface_free(surfaceToFree)
            callbackContext?.release()
        }
    }

    #if DEBUG
    private static let surfaceLogPath = C11UserRuntime.logPath("cmux-ghostty-surface.log")
    private static let sizeLogPath = C11UserRuntime.logPath("cmux-ghostty-size.log")

    func debugCurrentPixelSize() -> (width: UInt32, height: UInt32) {
        (lastPixelWidth, lastPixelHeight)
    }

    private static func surfaceLog(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        C11UserRuntime.appendLog(Data(line.utf8), to: surfaceLogPath)
    }

    private static func sizeLog(_ message: String) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_SPLIT_CLOSE_RIGHT_VISUAL"] == "1" else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        C11UserRuntime.appendLog(Data(line.utf8), to: sizeLogPath)
    }
    #endif

    /// Match upstream Ghostty AppKit sizing: framebuffer dimensions are derived
    /// from backing-space points and truncated (never rounded up).
    private func pixelDimension(from value: CGFloat) -> UInt32 {
        guard value.isFinite else { return 0 }
        let floored = floor(max(0, value))
        if floored >= CGFloat(UInt32.max) {
            return UInt32.max
        }
        return UInt32(floored)
    }

    private func scaleFactors(for view: GhosttyNSView) -> (x: CGFloat, y: CGFloat, layer: CGFloat) {
        let scale = max(
            1.0,
            view.window?.backingScaleFactor
                ?? view.layer?.contentsScale
                ?? NSScreen.main?.backingScaleFactor
                ?? 1.0
        )
        return (scale, scale, scale)
    }

    private func scaleApproximatelyEqual(_ lhs: CGFloat, _ rhs: CGFloat, epsilon: CGFloat = 0.0001) -> Bool {
        abs(lhs - rhs) <= epsilon
    }

    func attachToView(_ view: GhosttyNSView) {
        guard portalLifecycleState == .live else { return }
#if DEBUG
        dlog(
            "surface.attach surface=\(id.uuidString.prefix(5)) view=\(Unmanaged.passUnretained(view).toOpaque()) " +
            "attached=\(attachedView != nil ? 1 : 0) hasSurface=\(surface != nil ? 1 : 0) inWindow=\(view.window != nil ? 1 : 0)"
        )
#endif

        // If already attached to this view, nothing to do.
        // Still track the display id: during split close tree restructuring, the view can be
        // removed/re-added (or briefly have window/screen nil) without recreating the surface.
        // Ghostty's vsync-driven renderer depends on having a valid display id; if it is missing
        // or stale, the surface can appear visually frozen until a focus/visibility change.
        // SwiftUI also re-enters this path for ordinary state propagation (drag hover, active
        // markers, visibility flags), so avoid forcing a geometry refresh when the attachment
        // itself is unchanged — and route the id through the gate rather than re-pushing it on
        // every update. The focus/topology sites below still re-assert unconditionally, which is
        // what actually restarts a stalled display link.
        if attachedView === view && surface != nil {
            MainActor.assumeIsolated {
                releaseHeadlessStartupWindowIfNeeded(for: view)
                hcStartInputsMayHaveArrived()
            }
#if DEBUG
            dlog("surface.attach.reuse surface=\(id.uuidString.prefix(5)) view=\(Unmanaged.passUnretained(view).toOpaque())")
#endif
            if let screen = view.window?.screen ?? NSScreen.main,
               let displayID = screen.displayID {
                // Hot path: SwiftUI re-enters here on every `updateNSView`.
                applyDisplayID(displayID, force: false)
            }
            return
        }

        if let attachedView, attachedView !== view {
#if DEBUG
            dlog(
                "surface.attach.skip surface=\(id.uuidString.prefix(5)) reason=alreadyAttachedToDifferentView " +
                "current=\(Unmanaged.passUnretained(attachedView).toOpaque()) new=\(Unmanaged.passUnretained(view).toOpaque())"
            )
#endif
            return
        }

        attachedView = view
        MainActor.assumeIsolated {
            releaseHeadlessStartupWindowIfNeeded(for: view)
        }

        // If surface doesn't exist yet, create it once the view is in a real window so
        // content scale and pixel geometry are derived from the actual backing context.
        // Off-window panels (model-only restore, background workspace tabs) stay
        // deferred; the headless bootstrap path above handles the offscreen-but-must-spawn
        // case explicitly via `scheduleHeadlessRuntimeStartIfNeeded`.
        if surface == nil {
            guard view.window != nil else {
#if DEBUG
                dlog(
                    "surface.attach.defer surface=\(id.uuidString.prefix(5)) reason=noWindow " +
                    "bounds=\(String(format: "%.1fx%.1f", view.bounds.width, view.bounds.height))"
                )
#endif
                return
            }
#if DEBUG
            dlog("surface.attach.create surface=\(id.uuidString.prefix(5))")
#endif
            createSurface(for: view)
#if DEBUG
            dlog("surface.attach.create.done surface=\(id.uuidString.prefix(5)) hasSurface=\(surface != nil ? 1 : 0)")
#endif
        } else if let screen = view.window?.screen ?? NSScreen.main,
                  let displayID = screen.displayID {
            // Surface exists but we're (re)attaching after a view hierarchy move; ensure display id.
            // A real attachment change, not a SwiftUI re-entry, so re-assert unconditionally.
            applyDisplayID(displayID, force: true)
#if DEBUG
            dlog("surface.attach.displayId surface=\(id.uuidString.prefix(5)) display=\(displayID)")
#endif
        }
    }

    /// C11H-112: the managed startup environment (panel ids, socket, shell integration, merged overrides),
    /// shared by the native surface start and the headless start, which has no surface to read it from.
    private func managedStartupEnvironment(hcRuntime: HCPanelSession?) -> [String: String] {
        var env = configTemplate?.environment ?? [:]

        var protectedStartupEnvironmentKeys: Set<String> = []
        func setManagedEnvironmentValue(_ managedKey: ManagedTerminalEnvironmentKey, _ value: String) {
            let key = managedKey.rawValue
            env[key] = value
            protectedStartupEnvironmentKeys.insert(key)
            // Export the canonical C11_* twin alongside every managed CMUX_*
            // var so agents inside the surface can rely on the project-convention
            // names ($C11_SURFACE_ID, $C11_TAB_ID, $C11_SHELL_INTEGRATION, …),
            // not just the legacy $CMUX_* aliases. Non-CMUX keys (PATH, ZDOTDIR)
            // are left untouched.
            if let twin = c11TwinKey(forCmuxKey: key) {
                env[twin] = value
                protectedStartupEnvironmentKeys.insert(twin)
            }
        }

        setManagedEnvironmentValue(.surfaceId, id.uuidString)
        setManagedEnvironmentValue(.workspaceId, workspaceId.uuidString)
        // Canonical panel id is C11_PANEL_ID (the C11_ twin of CMUX_PANEL_ID).
        // C11_TAB_ID / CMUX_TAB_ID and C11_SURFACE_ID / CMUX_SURFACE_ID hold the
        // same UUID as hidden aliases, exported forever so older agents and
        // scripts keep resolving their own panel.
        setManagedEnvironmentValue(.panelId, id.uuidString)
        setManagedEnvironmentValue(.tabId, id.uuidString)
        // The integer N of this panel's `panel:N` handle: the number the panel
        // bar displays when panel numbers are shown. C11_-only (no CMUX twin),
        // like C11_SOCKET_PATH. Address yourself as `panel:$C11_PANEL_NUM`; a
        // bare integer is a positional index. `C11_TAB_NUM` and
        // `C11_SURFACE_NUM` carry the same value as hidden aliases. (`C11_AREA_ID`
        // is deliberately not set: a panel's area changes when it moves, so a
        // launch-time value would go stale.)
        // C11H-23: number and port range come from one durable allocation
        // keyed by this panel's UUID, recorded before the process starts, so
        // they still name this panel after an app restart.
        let launchAllocation = MainActor.assumeIsolated { () -> PanelAllocationRegistry.LaunchAllocation? in
            guard hcRuntime == nil else { return nil }
            return PanelAllocationRegistry.shared.allocationForLaunch(panelId: id, workspaceId: workspaceId)
        }
        let existingAllocation = MainActor.assumeIsolated { PanelAllocationRegistry.shared.record(for: id) }
        if let surfaceNum = launchAllocation?.panelNumber ?? existingAllocation?.number {
            setManagedEnvironmentValue(.panelNum, String(surfaceNum))
            setManagedEnvironmentValue(.tabNum, String(surfaceNum))
            setManagedEnvironmentValue(.surfaceNum, String(surfaceNum))
        }
        // Inject the *actually-bound* socket path (not the recomputed resolution
        // path) so a build that fell back to a safe alternate path (C11-155) still
        // hands its children the correct socket. Set the canonical C11_ key too.
        let boundSocketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        setManagedEnvironmentValue(.socketPath, boundSocketPath)
        setManagedEnvironmentValue(.c11SocketPath, boundSocketPath)
        if let bundledCLIURL = Bundle.main.resourceURL?.appendingPathComponent("bin/c11"),
           FileManager.default.isExecutableFile(atPath: bundledCLIURL.path) {
            setManagedEnvironmentValue(.bundledCLIPath, bundledCLIURL.path)
        }
        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            setManagedEnvironmentValue(.bundleId, bundleId)
        }
        // C11H-439: the CLI in this terminal uses this app's mailbox folder.
        if let mailboxState = try? MailboxLayout.defaultStateURL() {
            setManagedEnvironmentValue(.mailboxStateDir, mailboxState.path)
        }

        // C11_DEFAULT_AGENT_LAUNCH carries the bare launcher command (no
        // operator-configured seed prompt) so callers can append their own
        // positional args without colliding with a baked-in prompt. The seed,
        // when configured, ships as a separate env var; orchestrators that
        // want the operator's A-button shape should call
        // `c11 default-agent launch ...` instead of building the shell line
        // themselves. Resolved per shell at spawn time; preference changes
        // only affect newly-spawned shells.
        do {
            let resolverCwd: String = {
                if let wd = workingDirectory, !wd.isEmpty { return wd }
                return FileManager.default.homeDirectoryForCurrentUser.path
            }()
            let userDefault = DefaultAgentConfigStore.shared.current
            let projectConfig = DefaultAgentProjectConfig.find(from: resolverCwd)
            let resolved = DefaultAgentResolver.resolve(
                explicitAgent: nil,
                userDefault: userDefault,
                projectConfig: projectConfig
            )
            if !resolved.launch.bareCommand.isEmpty {
                setManagedEnvironmentValue(.defaultAgentLaunch, resolved.launch.bareCommand)
            }
            if !resolved.launch.initialPrompt.isEmpty {
                setManagedEnvironmentValue(.defaultAgentSeedPrompt, resolved.launch.initialPrompt)
            }
        }

        // Port range reserved for this workspace. Its exact values are stored,
        // so changed settings or a restart never move a live range. None is
        // set only when every range is taken (reported to the operator).
        if let ports = launchAllocation?.ports ?? existingAllocation?.ports {
            setManagedEnvironmentValue(.port, String(ports.start))
            setManagedEnvironmentValue(.portEnd, String(ports.end))
            setManagedEnvironmentValue(.portRange, String(ports.size))
        }

        let claudeHooksEnabled = ClaudeCodeIntegrationSettings.hooksEnabled()
        if !claudeHooksEnabled {
            setManagedEnvironmentValue(.claudeHooksDisabled, "1")
        }

        if let cliBinPath = Bundle.main.resourceURL?.appendingPathComponent("bin").path {
            let currentPath = env["PATH"]
                ?? getenv("PATH").map { String(cString: $0) }
                ?? ProcessInfo.processInfo.environment["PATH"]
                ?? ""
            if !currentPath.split(separator: ":").contains(Substring(cliBinPath)) {
                let separator = currentPath.isEmpty ? "" : ":"
                setManagedEnvironmentValue(.path, "\(cliBinPath)\(separator)\(currentPath)")
            }
        }

        // Shell integration: inject ZDOTDIR wrapper for zsh shells.
        let shellIntegrationEnabled = UserDefaults.standard.object(forKey: "sidebarShellIntegration") as? Bool ?? true
        if shellIntegrationEnabled,
           let integrationDir = Bundle.main.resourceURL?.appendingPathComponent("shell-integration").path {
            setManagedEnvironmentValue(.shellIntegration, "1")
            setManagedEnvironmentValue(.shellIntegrationDir, integrationDir)

            let shell = (env["SHELL"]?.isEmpty == false ? env["SHELL"] : nil)
                ?? getenv("SHELL").map { String(cString: $0) }
                ?? ProcessInfo.processInfo.environment["SHELL"]
                ?? "/bin/zsh"
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            if shellName == "zsh" {
                if GhosttyApp.shared.shellIntegrationMode() != "none" {
                    setManagedEnvironmentValue(.loadGhosttyZsh, "1")
                }
                let candidateZdotdir = (env["ZDOTDIR"]?.isEmpty == false ? env["ZDOTDIR"] : nil)
                    ?? getenv("ZDOTDIR").map { String(cString: $0) }
                    ?? (ProcessInfo.processInfo.environment["ZDOTDIR"]?.isEmpty == false ? ProcessInfo.processInfo.environment["ZDOTDIR"] : nil)

                if let candidateZdotdir, !candidateZdotdir.isEmpty {
                    var isGhosttyInjected = false
                    let ghosttyResources = (env["GHOSTTY_RESOURCES_DIR"]?.isEmpty == false ? env["GHOSTTY_RESOURCES_DIR"] : nil)
                        ?? getenv("GHOSTTY_RESOURCES_DIR").map { String(cString: $0) }
                        ?? (ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"]?.isEmpty == false ? ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"] : nil)
                    if let ghosttyResources {
                        let ghosttyZdotdir = URL(fileURLWithPath: ghosttyResources)
                            .appendingPathComponent("shell-integration/zsh").path
                        isGhosttyInjected = (candidateZdotdir == ghosttyZdotdir)
                    }
                    if !isGhosttyInjected {
                        setManagedEnvironmentValue(.zshZdotdir, candidateZdotdir)
                    }
                }

                setManagedEnvironmentValue(.zdotdir, integrationDir)
            } else if shellName == "bash" {
                if GhosttyApp.shared.shellIntegrationMode() != "none" {
                    setManagedEnvironmentValue(.loadGhosttyBash, "1")
                }
                // macOS ships /bin/bash 3.2, where Ghostty's automatic bash
                // integration is unsupported and HOME-based wrapper startup is
                // not reliable. Bootstrap cmux bash integration on the first
                // interactive prompt instead.
                setManagedEnvironmentValue(.promptCommand, """
                unset PROMPT_COMMAND; \
                if [[ "${CMUX_LOAD_GHOSTTY_BASH_INTEGRATION:-0}" == "1" && -n "${GHOSTTY_RESOURCES_DIR:-}" ]]; then \
                _cmux_ghostty_bash="$GHOSTTY_RESOURCES_DIR/shell-integration/bash/ghostty.bash"; \
                [[ -r "$_cmux_ghostty_bash" ]] && source "$_cmux_ghostty_bash"; \
                fi; \
                if [[ "${CMUX_SHELL_INTEGRATION:-1}" != "0" && -n "${CMUX_SHELL_INTEGRATION_DIR:-}" ]]; then \
                _cmux_bash_integration="$CMUX_SHELL_INTEGRATION_DIR/cmux-bash-integration.bash"; \
                [[ -r "$_cmux_bash_integration" ]] && source "$_cmux_bash_integration"; \
                fi; \
                unset _cmux_ghostty_bash _cmux_bash_integration; \
                if declare -F _cmux_prompt_command >/dev/null 2>&1; then _cmux_prompt_command; fi
                """)
            }
        }
        env = Self.mergedStartupEnvironment(
            base: env,
            protectedKeys: protectedStartupEnvironmentKeys,
            additionalEnvironment: additionalEnvironment,
            initialEnvironmentOverrides: initialEnvironmentOverrides
        )
        return env
    }

    /// Parks this panel's surface start behind the session-restore gate (true when parked). The release runs
    /// `releaseParkedRestoreStart`. Internal so the gate release is testable through the real deferral.
    @MainActor
    func parkStartBehindRestoreGate(view: GhosttyNSView) -> Bool {
        HCBackendComposition.shared.deferSurfaceStartUntilRestore(panelID: id) { [weak self, weak view] in
            MainActor.assumeIsolated { self?.releaseParkedRestoreStart(view: view) }
        }
    }

    /// What a start parked behind the restore gate does when the gate opens (see `HCInputReadyQueue.parkedStart`).
    @MainActor
    func releaseParkedRestoreStart(view: GhosttyNSView?) {
        #if DEBUG
        dlog("hc.trace restoreDeferral.fire panel=\(id.uuidString.prefix(8)) view=\(view != nil) " +
             "window=\(view?.window != nil) surface=\(surface != nil)")
        #endif
        let needs = hcSession.map { HCInputReadyQueue.needsStart($0, current: hcSession,
            hasNativeSurface: surface != nil) } ?? false
        let action = HCInputReadyQueue.parkedStart(viewAlive: view != nil && portalLifecycleState == .live,
            inWindow: view?.window != nil, needsStart: needs)
        HCInputReadyQueue.logParkedStart(action, panelID: id)
        #if DEBUG
        dlog("hc.trace restoreDeferral.action panel=\(id.uuidString.prefix(8)) action=\(action)")
        #endif
        switch action {
        case .create: if let view { createSurface(for: view) }
        case .startHeadless: requestBackgroundSurfaceStartIfNeeded()
        case .drop: break
        }
    }

    private func createSurface(for view: GhosttyNSView, startHC: Bool = true) {
        #if DEBUG
        if usesPersistentHCInputForTrace {
            dlog("hc.trace createSurface panel=\(id.uuidString.prefix(8)) live=\(portalLifecycleState == .live) " +
                 "surface=\(surface != nil) window=\(view.window != nil) headless=\(isHeadlessStartupWindow(view.window)) startHC=\(startHC)")
        }
        #endif
        guard portalLifecycleState == .live, surface == nil, view.window != nil else { return }
        #if DEBUG
        let creationStarted = CACurrentMediaTime()
        defer {
            dlog("surface.create.total panel=\(id.uuidString) elapsedMs=\((CACurrentMediaTime() - creationStarted) * 1000) created=\(surface != nil)")
        }
        #endif
        nativeInputGeneration &+= 1
        let hcRuntime = MainActor.assumeIsolated { () -> HCPanelSession? in
            configureHCSessionIfNeeded()
            // The single exec-path decision: a persistent identity is never an exec shell.
            return HCPanelNativeLaunchPolicy.permitsExec(identity: hcSession?.identity) ? nil : hcSession
        }
        if hcRuntime != nil, MainActor.assumeIsolated({ parkStartBehindRestoreGate(view: view) }) {
            #if DEBUG
            dlog("hc.trace restoreDeferral.park panel=\(id.uuidString.prefix(8))")
            #endif
            return
        }
        #if DEBUG
        if let expiry = debugRuntimeStartHoldUntil, expiry > ProcessInfo.processInfo.systemUptime { return }
        let resourcesDir = getenv("GHOSTTY_RESOURCES_DIR").flatMap { String(cString: $0) } ?? "(unset)"
        let terminfo = getenv("TERMINFO").flatMap { String(cString: $0) } ?? "(unset)"
        let xdg = getenv("XDG_DATA_DIRS").flatMap { String(cString: $0) } ?? "(unset)"
        let manpath = getenv("MANPATH").flatMap { String(cString: $0) } ?? "(unset)"
        Self.surfaceLog("createSurface start surface=\(id.uuidString) tab=\(workspaceId.uuidString) bounds=\(view.bounds) inWindow=\(view.window != nil) resources=\(resourcesDir) terminfo=\(terminfo) xdg=\(xdg) manpath=\(manpath)")
        #endif

        guard let app = GhosttyApp.shared.app else {
            print("Ghostty app not initialized")
            #if DEBUG
            Self.surfaceLog("createSurface FAILED surface=\(id.uuidString): ghostty app not initialized")
            #endif
            return
        }

        let scaleFactors = scaleFactors(for: view)

        var surfaceConfig = configTemplate?.scalars ?? ghostty_surface_config_new()
        // Rebuild pointer fields only for this synchronous native create call.
        let inheritedWorkingDirectory = configTemplate?.workingDirectory.flatMap { strdup($0) }
        let inheritedCommand = configTemplate?.command.flatMap { strdup($0) }
        let inheritedInitialInput = configTemplate?.initialInput.flatMap { strdup($0) }
        defer {
            free(inheritedWorkingDirectory)
            free(inheritedCommand)
            free(inheritedInitialInput)
        }
        surfaceConfig.working_directory = inheritedWorkingDirectory.map { UnsafePointer($0) }
        surfaceConfig.command = inheritedCommand.map { UnsafePointer($0) }
        surfaceConfig.initial_input = inheritedInitialInput.map { UnsafePointer($0) }
        surfaceConfig.platform_tag = GHOSTTY_PLATFORM_MACOS
        surfaceConfig.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(view).toOpaque()
        ))
        let callbackContext = Unmanaged.passRetained(GhosttySurfaceCallbackContext(surfaceView: view, terminalSurface: self))
        surfaceConfig.userdata = callbackContext.toOpaque()
        surfaceCallbackContext?.release()
        surfaceCallbackContext = callbackContext
        surfaceConfig.scale_factor = scaleFactors.layer
        surfaceConfig.context = surfaceContext
        let nativeBridge: HCNativeBridge? = MainActor.assumeIsolated {
            guard let hcRuntime else { return nil }
            return HCNativeBridge.reporting(to: hcRuntime, panelID: id,
                rendering: HCBackendComposition.shared.makeRenderingAdapter(self),
                encoder: HCBackendComposition.shared.makeInputEncoder(self))
        }
        // Splits inherit native config, including callback pointers. Every new
        // surface overwrites the complete IO tuple before native creation.
        HCSurfaceNativeIO.apply(to: &surfaceConfig,
                                hcInput: nativeBridge.map { Unmanaged.passUnretained($0.context).toOpaque() })
#if DEBUG
        let templateFontText = String(format: "%.2f", surfaceConfig.font_size)
        dlog(
            "zoom.create surface=\(id.uuidString.prefix(5)) context=\(cmuxSurfaceContextName(surfaceContext)) " +
            "templateFont=\(templateFontText)"
        )
#endif
        var envVars: [ghostty_env_var_s] = []
        var envStorage: [(UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>)] = []
        defer {
            for (key, value) in envStorage {
                free(key)
                free(value)
            }
        }

        let env = managedStartupEnvironment(hcRuntime: hcRuntime)

        if !env.isEmpty {
            envVars.reserveCapacity(env.count)
            envStorage.reserveCapacity(env.count)
            for (key, value) in env {
                guard let keyPtr = strdup(key), let valuePtr = strdup(value) else { continue }
                envStorage.append((keyPtr, valuePtr))
                envVars.append(ghostty_env_var_s(key: keyPtr, value: valuePtr))
            }
        }

        let createSurface = { [self] in
            if !envVars.isEmpty {
                let envVarsCount = envVars.count
                envVars.withUnsafeMutableBufferPointer { buffer in
                    surfaceConfig.env_vars = buffer.baseAddress
                    surfaceConfig.env_var_count = envVarsCount
                    self.surface = ghostty_surface_new(app, &surfaceConfig)
                }
            } else {
                self.surface = ghostty_surface_new(app, &surfaceConfig)
            }
        }

        // Ghostty copies initial_input during native creation. Keep its UTF-8
        // pointer alive alongside command/cwd, and never inherit a prior input.
        let createWithInitialInput = { [self] in
            if nativeBridge == nil, let initialInput {
                initialInput.withCString { input in
                    surfaceConfig.initial_input = input
                    createSurface()
                }
            } else {
                surfaceConfig.initial_input = nil
                createSurface()
            }
        }

        let createWithCommandAndWorkingDirectory = { [self] in
            if let initialCommand, !initialCommand.isEmpty {
                initialCommand.withCString { cCommand in
                    surfaceConfig.command = cCommand
                    if let workingDirectory, !workingDirectory.isEmpty {
                        workingDirectory.withCString { cWorkingDir in
                            surfaceConfig.working_directory = cWorkingDir
                            createWithInitialInput()
                        }
                    } else {
                        createWithInitialInput()
                    }
                }
            } else if let workingDirectory, !workingDirectory.isEmpty {
                workingDirectory.withCString { cWorkingDir in
                    surfaceConfig.working_directory = cWorkingDir
                    createWithInitialInput()
                }
            } else {
                createWithInitialInput()
            }
        }

        let hcInitialInput = initialInput ?? configTemplate?.initialInput
        #if DEBUG
        let nativeCreationStarted = CACurrentMediaTime()
        #endif
        createWithCommandAndWorkingDirectory()
        #if DEBUG
        dlog("surface.create.native panel=\(id.uuidString) elapsedMs=\((CACurrentMediaTime() - nativeCreationStarted) * 1000) created=\(surface != nil)")
        #endif

        if surface == nil {
            surfaceCallbackContext?.release()
            surfaceCallbackContext = nil
            print("Failed to create ghostty surface")
            // C11H-112: no surface (a locked screen refuses them): the terminal still starts, headless.
            MainActor.assumeIsolated { requestHCHeadlessStart(restoring: false) }
            #if DEBUG
            Self.surfaceLog("createSurface FAILED surface=\(id.uuidString): ghostty_surface_new returned nil")
            if let cfg = GhosttyApp.shared.config {
                let count = Int(ghostty_config_diagnostics_count(cfg))
                Self.surfaceLog("createSurface diagnostics count=\(count)")
                for i in 0..<count {
                    let diag = ghostty_config_get_diagnostic(cfg, UInt32(i))
                    let msg = diag.message.flatMap { String(cString: $0) } ?? "(null)"
                    Self.surfaceLog("  [\(i)] \(msg)")
                }
            } else {
                Self.surfaceLog("createSurface diagnostics: config=nil")
            }
            #endif
            return
        }
        guard let createdSurface = surface else { return }
        if let nativeBridge {
            hcNativeBridge = nativeBridge
            MainActor.assumeIsolated {
                nativeBridge.installSurface(createdSurface, removeFromUse: { [weak self, weak nativeBridge] in
                    self?.nativeSurfaceRemovedFromUse(createdSurface, bridge: nativeBridge)
                }, keepsSurface: hcKeepsSurface(createdSurface),
                releaseCallbackContext: { callbackContext.release() })
            }
        }
        EventEmitter.shared.noteWorkspaceRuntimeSurfaceCreated(workspaceId)
        // One native creation consumes this request. Runtime reconstruction and
        // reparenting must never execute the caller's command a second time.
        initialInput = nil
        recordRuntimeSurfaceCreation()

        // Session scrollback replay must be one-shot. Reusing it on a later runtime
        // surface recreation would inject stale restored output into a live shell.
        additionalEnvironment.removeValue(forKey: SessionScrollbackReplayStore.environmentKey)

        // For vsync-driven rendering, Ghostty needs to know which display we're on so it can
        // start a CVDisplayLink with the right refresh rate. If we don't set this early, the
        // renderer can believe vsync is "running" but never deliver frames, which looks like a
        // frozen terminal until focus/visibility changes force a synchronous draw.
        //
        // `view.window?.screen` can be transiently nil during early attachment; fall back to the
        // primary screen so we always set *some* display ID, then update again on screen changes.
        if let screen = view.window?.screen ?? NSScreen.main,
           let displayID = screen.displayID {
            applyDisplayID(displayID, force: true)
        }

        ghostty_surface_set_content_scale(createdSurface, scaleFactors.x, scaleFactors.y)
            MainActor.assumeIsolated { hcNativeBridge?.rendering.surfaceSizeChanged() }
        let backingSize = view.convertToBacking(NSRect(origin: .zero, size: view.bounds.size)).size
        let wpx = pixelDimension(from: backingSize.width)
        let hpx = pixelDimension(from: backingSize.height)
        if wpx > 0, hpx > 0 {
            ghostty_surface_set_size(createdSurface, wpx, hpx)
            MainActor.assumeIsolated { hcNativeBridge?.rendering.surfaceSizeChanged() }
            lastPixelWidth = wpx
            lastPixelHeight = hpx
            lastXScale = scaleFactors.x
            lastYScale = scaleFactors.y
        }

        // Native creation sets points without marking font_size_adjusted. Preserve
        // inherited zoom across appearance/config reloads, but leave default-sized
        // terminals eligible for later operator font-size configuration changes.
        // Compare to config, not quicklook's asynchronously updated renderer grid.
        if let inheritedFontPoints = configTemplate?.scalars.font_size,
           inheritedFontPoints > 0 {
            let configuredFontPoints = GhosttyApp.shared.configuredFontSizePoints()
            let isInheritedZoom = configuredFontPoints.map { abs($0 - inheritedFontPoints) > 0.05 } ?? true
            if isInheritedZoom {
                let action = String(format: "set_font_size:%.3f", inheritedFontPoints)
                _ = performBindingAction(action)
            }
        }

        #if DEBUG
        if hcRuntime != nil {
            dlog("hc.trace createSurface.done panel=\(id.uuidString.prefix(8)) bridge=\(nativeBridge != nil) startHC=\(startHC)")
        }
        #endif
        if let nativeBridge, startHC {
            MainActor.assumeIsolated { handOffHeadlessHC(to: nativeBridge) }
        }
        if let nativeBridge, let hcRuntime, startHC {
            MainActor.assumeIsolated {
                startHCSession(hcRuntime, bridge: nativeBridge, managed: env,
                    command: initialCommand ?? configTemplate?.command,
                    cwd: workingDirectory ?? configTemplate?.workingDirectory, initial: hcInitialInput)
            }
        }
        MainActor.assumeIsolated { HCBackendComposition.shared.hasCreatedNativeSurface = true }

        // Ready means queued bytes reached Ghostty, not that the shell executed
        // them. The existing delayed submit-on-flush remains asynchronous.
        ghostty_surface_set_focus(createdSurface, desiredFocusState)
        lastFocusState = desiredFocusState
        if nativeBridge == nil { flushPendingTextIfNeeded() }

        if nativeBridge == nil { NotificationCenter.default.post(
            name: .terminalSurfaceDidBecomeReady,
            object: self,
            userInfo: [
                "surfaceId": id,
                "workspaceId": workspaceId
            ]
        )

        }

        // A ready observer may synchronously close the tab.
        guard portalLifecycleState == .live, surface == createdSurface else { return }

        // Kick an initial draw after creation/size setup. On some startup paths Ghostty can
        // miss the first vsync callback and sit on a blank frame until another focus/visibility
        // transition nudges the renderer.
        view.forceRefreshSurface()
        ghostty_surface_refresh(createdSurface)

#if DEBUG
        // The quicklook font accessor takes the shared font-grid lock. Logging
        // must not make attachment wait for another terminal's font rasterizer.
        dlog(
            "zoom.create.done surface=\(id.uuidString.prefix(5)) context=\(cmuxSurfaceContextName(surfaceContext))"
        )
#endif
    }

    /// hc is told of the new grid once it settles.
    @MainActor func gridMayHaveChanged() { hcNativeBridge?.rendering.surfaceSizeChanged() }

    @discardableResult
    func updateSize(
        width: CGFloat,
        height: CGFloat,
        xScale: CGFloat,
        yScale: CGFloat,
        layerScale: CGFloat,
        backingSize: CGSize? = nil
    ) -> Bool {
        guard let surface = surface else { return false }
        _ = layerScale

        let resolvedBackingWidth = backingSize?.width ?? (width * xScale)
        let resolvedBackingHeight = backingSize?.height ?? (height * yScale)
        let wpx = pixelDimension(from: resolvedBackingWidth)
        let hpx = pixelDimension(from: resolvedBackingHeight)
        guard wpx > 0, hpx > 0 else { return false }

        let scaleChanged = !scaleApproximatelyEqual(xScale, lastXScale) || !scaleApproximatelyEqual(yScale, lastYScale)
        let sizeChanged = wpx != lastPixelWidth || hpx != lastPixelHeight

        #if DEBUG
        Self.sizeLog("updateSize-call surface=\(id.uuidString.prefix(8)) size=\(wpx)x\(hpx) prev=\(lastPixelWidth)x\(lastPixelHeight) changed=\((scaleChanged || sizeChanged) ? 1 : 0)")
        #endif

        guard scaleChanged || sizeChanged else { return false }

        #if DEBUG
        if sizeChanged {
            let win = attachedView?.window != nil ? "1" : "0"
            Self.sizeLog("updateSize surface=\(id.uuidString.prefix(8)) size=\(wpx)x\(hpx) prev=\(lastPixelWidth)x\(lastPixelHeight) win=\(win)")
        }
        #endif

        if scaleChanged {
            ghostty_surface_set_content_scale(surface, xScale, yScale)
            MainActor.assumeIsolated { hcNativeBridge?.rendering.surfaceSizeChanged() }
            lastXScale = xScale
            lastYScale = yScale
        }

        if sizeChanged {
            ghostty_surface_set_size(surface, wpx, hpx)
            MainActor.assumeIsolated {
                hcNativeBridge?.rendering.surfaceSizeChanged()
                hcStartInputsMayHaveArrived()
            }
            lastPixelWidth = wpx
            lastPixelHeight = hpx
            scrollbackGrowth.noteResized()
        }

        // Let Ghostty continue rendering on its own wakeups for steady-state frames.
        return true
    }

    /// Force a full size recalculation and surface redraw.
    ///
    /// `uiWindow` is used instead of `view.window` so the headless bootstrap window
    /// does not trigger refresh work — that window is invisible and unfocusable, so
    /// draws into it are wasted wakeups on the typing hot path.
    func forceRefresh(reason: String = "unspecified") {
#if DEBUG
        let hasSurface = surface != nil
        let viewState: String
        if let view = attachedView {
            let inWindow = uiWindow != nil
            let bounds = view.bounds
            let metalOK = (view.layer as? CAMetalLayer) != nil
            viewState = "inWindow=\(inWindow) bounds=\(bounds) metalOK=\(metalOK) hasSurface=\(hasSurface)"
        } else {
            viewState = "NO_ATTACHED_VIEW hasSurface=\(hasSurface)"
        }
        dlog("forceRefresh: \(id) reason=\(reason) \(viewState)")
#endif
        guard let view = attachedView,
              let window = uiWindow,
              view.bounds.width > 0,
              view.bounds.height > 0 else {
            return
        }
        guard self.surface != nil else { return }

        // Re-read self.surface before each ghostty call to guard against the surface
        // being freed during wake-from-sleep geometry reconciliation (issue #432).
        // The surface can be invalidated between calls when AppKit layout triggers
        // view lifecycle changes (e.g., forceRefreshSurface → layout → deinit → free).

        // Reassert display id on topology churn (split close/reparent) before forcing a refresh.
        // This avoids a first-run stuck-vsync state where Ghostty believes vsync is active
        // but callbacks have not resumed for the current display.
        if let displayID = (window.screen ?? NSScreen.main)?.displayID {
            applyDisplayID(displayID, force: true)
        }

        view.forceRefreshSurface()
        guard let surface = self.surface else { return }
        ghostty_surface_refresh(surface)
    }

    func applyWindowBackgroundIfActive() {
        surfaceView.applyWindowBackgroundIfActive()
    }

    func setFocus(_ focused: Bool) {
        desiredFocusState = focused
        guard portalLifecycleState == .live, let surface else { return }
        // Only send focus events when the state changes to avoid redundant
        // prompt redraws with zsh themes like Powerlevel10k.
        guard focused != lastFocusState else { return }
        lastFocusState = focused
        ghostty_surface_set_focus(surface, focused)
        MainActor.assumeIsolated { hcNativeBridge?.rendering.focusChanged(focused) }

        // If we focus a surface while it is being rapidly reparented (closing splits, etc),
        // Ghostty's CVDisplayLink can end up started before the display id is valid, leaving
        // hasVsync() true but with no callbacks ("stuck-vsync-no-frames"). Reasserting the
        // display id *after* focusing lets Ghostty restart the display link when needed.
        if focused {
            if let view = attachedView,
               let displayID = (view.window?.screen ?? NSScreen.main)?.displayID {
                applyDisplayID(displayID, force: true)
            }
        }
    }

    func setOcclusion(_ visible: Bool) {
        guard let surface = surface else { return }
        ghostty_surface_set_occlusion(surface, visible)
        scrollbackGrowth.noteVisibilityChanged()
    }

    // MARK: Tab sheet signals (plain stores; see TabActivitySignals.swift)

    /// When the operator last pressed a key in this terminal. Deliberately not
    /// `@Published`: it changes per keystroke and must never invalidate SwiftUI.
    var lastOperatorInputAt: Date?
    /// Last input that may have left an unsent draft in the PTY's input
    /// line: an operator keystroke (not a click, not the text box), or text
    /// sent with `c11 send --no-submit`. The mailbox push reads it to avoid
    /// splicing onto that draft.
    var lastOperatorKeyAt: Date?
    /// C11-748: keys written to this terminal over the socket (`c11 send-key` and the sends that end in a
    /// key), ever. A control key such as Ctrl+U moves no operator stamp and is no hc write, so the mailbox
    /// reads this to know that someone else has put input in since its own line.
    var socketKeyWrites: UInt64 = 0
    /// C11H-443: when the operator last pressed a key here, from the two stamps above and no
    /// new store. keyDown sets both to one time; a click sets only the input stamp and a
    /// program's draft only the key stamp, so the earlier of the two is the last key the
    /// operator pressed, unless both a click and a draft came after it. Read on the refused-
    /// input path only, never per keystroke.
    var lastOperatorKeystrokeAt: Date? {
        guard let key = lastOperatorKeyAt, let input = lastOperatorInputAt else { return nil }
        return min(key, input)
    }
    /// When the scrollback last grew while the surface was visible: real output,
    /// not an in-place repaint. Not `@Published`.
    var lastOutputGrowthAt: Date?
    private var scrollbackGrowth = ScrollbackGrowthTracker()

    /// One `GHOSTTY_ACTION_SCROLLBAR` event (main thread, only when the value
    /// changed). Cost: a subtraction, a compare and at most one `Date()`.
    func noteScrollbar(total: UInt64, len: UInt64) {
        if scrollbackGrowth.observe(total: total, len: len) {
            lastOutputGrowthAt = Date()
        }
    }

    /// Process liveness does not inspect prompt state or acquire the renderer lock.
    /// Cold and closed terminals deliberately cannot supply replayable scrollback.
    func hasLiveProcess() -> Bool {
#if DEBUG
        if let hasLiveProcessOverrideForTesting { return hasLiveProcessOverrideForTesting }
#endif
        guard portalLifecycleState == .live, let surface else { return false }
        return !ghostty_surface_process_exited(surface)
    }

    func needsConfirmClose() -> Bool {
#if DEBUG
        if let needsConfirmCloseOverrideForTesting {
            return needsConfirmCloseOverrideForTesting
        }
#endif
        guard let surface = surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    @MainActor
    var usesPersistentHCInput: Bool { hcSession?.identity.persistence == .persistent }

    /// Native paste requests are completed empty to retire their allocation;
    /// the real payload enters the reserved synchronous encoder separately.
    /// OSC 52 reads retain the existing native completion path.
    func consumeHCClipboardPaste(_ text: String, native: ghostty_surface_t,
                                 request: UnsafeMutableRawPointer?) -> Bool {
        MainActor.assumeIsolated {
            guard usesPersistentHCInput else { return false }
            var kind = GHOSTTY_CLIPBOARD_REQUEST_PASTE
            guard ghostty_clipboard_request_get_type(request, &kind) else {
                hcSession?.recordInputOutcome(.refused(.unavailable), from: .operatorInput)
                return true
            }
            guard kind == GHOSTTY_CLIPBOARD_REQUEST_PASTE else { return false }
            "".withCString { ghostty_surface_complete_clipboard_request(native, $0, request, false) }
            guard surface == native else {
                hcSession?.recordInputOutcome(.refused(.staleIdentity), from: .operatorInput); return true
            }
            guard !text.isEmpty else { return true }
            return enqueueHCInput(text, submit: false, source: .filePaste)
        }
    }

    /// Captures the exact port when this submission's turn comes. Awaiting or
    /// queued work cannot silently migrate onto a replacement terminal. A
    /// refused request retains no bytes.
    ///
    /// `waitSeconds` > 0 (contract L2): a panel still attaching or reattaching,
    /// or a guarded send whose screen is not current yet, waits in order up to
    /// that bound instead of being refused; zero answers at once.
    @MainActor
    func submitHCInput(_ text: String, submit: Bool, source: HCInputSource,
                       screenGuard: HCInputGuard? = nil,
                       returnGuard: HCInputGuard? = nil,
                       waitSeconds: TimeInterval = 0,
                       eligibility: (@Sendable () async -> Bool)? = nil,
                       returnGuardLooks: Int = 1,
                       returnGuardLooksAgain: (@Sendable () async -> Bool)? = nil) async -> HCInputOutcome {
        guard let runtime = hcSession, runtime.identity.persistence == .persistent else { return .refused(.unavailable) }
        guard text.utf8.count <= HCLimits.transactionBytes else {
            let result = HCInputOutcome.refused(.tooLarge)
            runtime.recordInputOutcome(result, from: HCInputAttribution(source))
            return result
        }
        let panelID = id
        var submitted = false
        let readiness: @MainActor () -> HCInputReadyQueue.Readiness = { [weak self] in
            guard let self else { return .failed(.unavailable) }
            return self.hcInputReadiness(runtime)
        }
        var screenReady: (@MainActor (any HCAttachment, UInt64) async -> Bool)?
        if screenGuard != nil {
            screenReady = { attachment, nanoseconds in
                await HCInputReadyQueue.screenCurrent(attachment, after: runtime.currentDisplayRevision,
                                                      within: nanoseconds)
            }
        }
        let demandStart: @MainActor () -> Void = { [weak self] in self?.demandHCStart(runtime) }
        let outcome: HCInputOutcome = await hcInputQueue.submit(waitSeconds: waitSeconds, readiness: readiness,
                                                                screenReady: screenReady,
                                                                demandStart: demandStart) { attachment in
            submitted = true
            let request = HCInputRequest(operationID: UUID(), panelID: panelID, key: attachment.key,
                attachmentGeneration: attachment.generation, source: source, payload: Data(text.utf8),
                submitReturn: submit, screenGuard: screenGuard, returnGuard: returnGuard,
                // C11H-306: a screen-free check for a terminal with no screen, asked before the text and again
                // before the Return; a no cuts the write.
                eligibility: eligibility,
                returnGuardLooks: returnGuardLooks, returnGuardLooksAgain: returnGuardLooksAgain)
            return await runtime.submitInput(request)
        }
        // A submission that never reached the port is recorded here, once.
        if !submitted { runtime.recordInputOutcome(outcome, from: HCInputAttribution(source)) }
        #if DEBUG
        if case .refused(let reason) = outcome {
            let attachment = runtime.attachment
            dlog("hc.trace input.refused panel=\(panelID.uuidString.prefix(8)) reason=\(reason.rawValue) submitted=\(submitted) " +
                 "attachment=\(attachment != nil) idKey=\(runtime.identity.key?.localAddress ?? "nil") " +
                 "attKey=\(attachment?.key.localAddress ?? "nil") bound=\(attachment.map { runtime.disconnectedInput?.isBound(to: $0) == true } ?? false) " +
                 "pendingBusy=\(hcPendingInput.isBusy) surface=\(surface != nil) lifecycle=\(runtime.lifecycle) everBound=\(!runtime.isAwaitingFirstAttachment)")
        }
        #endif
        hcTextLeftUnsubmitted = HCHeadless.textLeftUnsubmitted(before: hcTextLeftUnsubmitted, text: text, outcome: outcome)
        return outcome
    }

    /// Input is an explicit runtime demand (as for a native terminal's send):
    /// a hidden tab's deferred surface starts in the headless window, and its
    /// hc terminal attaches without the view being shown.
    @MainActor
    private func demandHCStart(_ runtime: HCPanelSession) {
        #if DEBUG
        dlog("hc.trace demandStart panel=\(id.uuidString.prefix(8)) needs=\(HCInputReadyQueue.needsStart(runtime, current: hcSession, hasNativeSurface: surface != nil)) " +
             "surface=\(surface != nil) awaitingFirst=\(runtime.isAwaitingFirstAttachment) view=\(attachedView != nil) window=\(attachedView?.window != nil)")
        #endif
        // A start that exists but is blocked (no grid yet) retries through
        // #61's deferred start; asking again only nudges it.
        if surface != nil, hcSession === runtime { hcStartInputsMayHaveArrived(); return }
        guard HCInputReadyQueue.needsStart(runtime, current: hcSession, hasNativeSurface: surface != nil) else { return }
        requestBackgroundSurfaceStartIfNeeded()
        // C11H-112: input is a demand for the terminal, not for a surface; where no surface can be made (a
        // locked screen) the terminal starts headless and the input goes through hc.
        requestHCHeadlessStart(restoring: false)
    }

    #if DEBUG
    private var usesPersistentHCInputForTrace: Bool { MainActor.assumeIsolated { hcSession != nil } }
    #endif

    @MainActor
    private func hcInputReadiness(_ runtime: HCPanelSession) -> HCInputReadyQueue.Readiness {
        HCInputReadyQueue.readiness(of: runtime, current: hcSession, pendingBusy: hcPendingInput.isBusy)
    }

    /// Ordered, bounded waits for awaited programmatic input (contract L2).
    @MainActor private let hcInputQueue = HCInputReadyQueue()
    /// C11-722: a programmatic write is holding or waiting for its turn at this panel's input port. One that
    /// is waiting has not been counted by the pause policy yet (`HCDisconnectedInput.submitsStarted`).
    @MainActor var hasHCInputWaiting: Bool { hcInputQueue.count > 0 }

    /// Held launch input for the creation that has not attached yet.
    @MainActor private let hcPendingInput = HCPendingInput()

    /// True when this terminal can take input now: always for exec terminals,
    /// and for hc terminals once an attachment is bound. Launch rails wait on it.
    var isHCInputReady: Bool {
        MainActor.assumeIsolated {
            guard usesPersistentHCInput else { return true }
            return hcSession?.attachment != nil
        }
    }

    @discardableResult
    private func enqueueHCInput(_ text: String, submit: Bool, source: HCInputSource,
                                screenGuard: HCInputGuard? = nil,
                                returnGuard: HCInputGuard? = nil,
                                queueUntilAttached: Bool = true,
                                marksDraft: Bool = false,
                                completion: ((HCInputOutcome) -> Void)? = nil) -> Bool {
        MainActor.assumeIsolated {
            guard usesPersistentHCInput, let runtime = hcSession else { return false }
            // C11H-203: text left at the prompt without a Return is a draft,
            // stamped once its bytes arrive, as on the PTY path.
            let finished: ((HCInputOutcome) -> Void)? = marksDraft
                ? { [weak self] outcome in
                    if case .refused = outcome {} else { self?.lastOperatorKeyAt = Date() }
                    completion?(outcome)
                }
                : completion
            hcPendingInput.submit(HCPendingInput.Item(text: text, submit: submit, source: source,
                screenGuard: screenGuard, returnGuard: returnGuard, completion: finished),
                runtime: runtime, panelID: id, allowQueue: queueUntilAttached,
                demandStart: { [weak self] in self?.demandHCStart(runtime) })
            return true
        }
    }

    /// C11H-203: `c11 send --no-submit` into an hc terminal leaves its text at
    /// the prompt as a draft, the rule `deliverSocketSendText` applies on the
    /// PTY path. Keys (`send-key`) are not text and never come here.
    @MainActor
    func noteHCSocketSend(body: String, wantsReturn: Bool, outcome: HCInputOutcome) {
        guard !wantsReturn, !body.isEmpty else { return }
        if case .refused = outcome { return }
        lastOperatorKeyAt = Date()
    }

    /// Programmatic text into the PTY. While another writer's input
    /// transaction is in flight (between its paste and its Return), this
    /// waits its turn instead of splicing into that writer's input line.
    /// Text left without a trailing newline is a draft for the mailbox push.
    ///
    /// `source: .drop` is the operator's drop (C11H-362): over hc it is always
    /// a paste, never keys. Off hc, `ghostty_surface_text` is already Ghostty's
    /// own paste path.
    func sendText(_ text: String, source: HCInputSource = .socket) {
        guard !text.isEmpty else { return }
        let draft = text.unicodeScalars.last.map { $0.value != 0x0A && $0.value != 0x0D } ?? false
        if enqueueHCInput(text, submit: false, source: source, marksDraft: draft) { return }
        writeOrDefer { [weak self] in self?.writeProgrammaticText(text, source: source) }
    }

    /// Queue fallback for socket sends, using the same newline policy as the
    /// attached path. A raw draft ending in a newline is still a draft for
    /// mailbox admission; it must not look like a submitted line on attach.
    func sendQueuedSocketText(_ text: String, submit: Bool, preserveNewlines: Bool) {
        let delivery = SendTextDelivery(text, submit: submit, preserveNewlines: preserveNewlines)
        if enqueueHCInput(delivery.body, submit: delivery.wantsReturn, source: .socket,
                          marksDraft: !delivery.wantsReturn && !delivery.body.isEmpty) { return }
        if delivery.wantsReturn {
            sendSubmitFormText(text, preserveNewlines: preserveNewlines)
        } else if preserveNewlines {
            guard !text.isEmpty else { return }
            writeOrDefer { [weak self] in
                self?.writeProgrammaticText(text)
                self?.lastOperatorKeyAt = Date()
            }
        } else {
            sendText(text)
        }
    }

    /// Preserve a socket send that waited behind another transaction if the
    /// native surface detached before its queued turn began.
    @discardableResult
    func queueSocketSendIfDetached(_ text: String, submit: Bool, preserveNewlines: Bool) -> Bool {
        guard surface == nil else { return false }
        sendQueuedSocketText(text, submit: submit, preserveNewlines: preserveNewlines)
        return true
    }

    /// Run an instantaneous write now, unless another writer's transaction
    /// is in flight and this is not that transaction's own work; then run it
    /// as the next transaction, in order.
    func writeOrDefer(_ work: @escaping () -> Void) {
        if inputTransactionActive, !isRunningInputTransactionBody {
            performInputTransaction { finish in
                work()
                finish()
            }
            return
        }
        work()
    }

    /// Write now, inside the current transaction (or with none active).
    /// `marksDraft: false` is for the mailbox push's own paste.
    func writeProgrammaticText(_ text: String, marksDraft: Bool = true, source: HCInputSource = .socket) {
        writeTextNow(text, source: source)
        if marksDraft, let last = text.unicodeScalars.last, last.value != 0x0A, last.value != 0x0D {
            lastOperatorKeyAt = Date()
        }
    }

    private func writeTextNow(_ text: String, source: HCInputSource) {
        if enqueueHCInput(text, submit: false, source: source) { return }
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        // C11-24: bump the per-surface activity timestamp. Off-main and
        // debounced; safe to call from this entry point because sendText
        // itself is not the per-keystroke typing-hot path
        // (`forceRefresh`/`hitTest`/`TabItemView` are — sendText handles
        // bigger composed input and synthesised pastes).
        PanelActivityTracker.shared.recordActivity(surfaceId: id.uuidString)
        guard let surface = surface else {
            enqueuePendingText(data)
            return
        }
        writeTextData(data, to: surface)
    }

    /// Type `text` and submit it by dispatching a synthetic Return key
    /// once the bytes have actually reached the surface.
    ///
    /// `sendText` writes through `ghostty_surface_text`, which wraps every
    /// call in bracketed-paste markers (`ESC[200~ … ESC[201~`). Bracketed
    /// paste is specifically designed so embedded `\n`/`\r` do NOT
    /// auto-execute — shell line discipline (zsh ZLE, bash readline) and
    /// TUI raw-mode handlers (Claude CLI, codex) only submit when a real
    /// Return arrives outside the paste sequence. So this helper types
    /// the trimmed text and then dispatches `sendKey(.returnKey)` to
    /// actually submit.
    ///
    /// Readiness matters: `sendKey` requires `view.window` to be non-nil
    /// (see `sendSyntheticKey`). For a freshly-created surface — the
    /// agent-restart-on-restore case — the view is not yet in a window,
    /// so a fixed timer would silently drop the Return. This method
    /// instead:
    ///   * dispatches Return after a paste-processing delay when the
    ///     surface is already up, and
    ///   * defers the Return until the pending-text queue flushes (which
    ///     happens on surface attach, when `view.window` is guaranteed
    ///     non-nil) when the surface is not yet ready.
    /// A launcher line queued like `sendSubmitFormText`, with a completion that reports whether its Return was
    /// written, so a launch stays pending until it is actually delivered (C11H-116).
    func sendLaunchLine(_ text: String, completion: @escaping (Bool) -> Void) {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { completion(false); return }
        if enqueueHCInput(trimmed, submit: true, source: .textBox, completion: { outcome in
            if case .written(let receipt) = outcome { completion(receipt.returnWritten) } else { completion(false) }
        }) { return }
        sendSubmitFormText(text)
        completion(true)
    }

    func sendSubmitFormText(_ text: String, preserveNewlines: Bool = false) {
        let trimmed = preserveNewlines ? text : text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return }
        if enqueueHCInput(trimmed, submit: true, source: .textBox) { return }
        performInputTransaction { [weak self] finish in
            guard let self else { return finish() }
            self.writeProgrammaticText(trimmed)
            if self.surface == nil {
                // Submitted on attach (`flushPendingTextIfNeeded`), which
                // runs its own transaction.
                self.pendingSubmitOnFlush = true
                finish()
            } else {
                self.scheduleSubmitReturnAfterPasteDelay(then: finish)
            }
        }
    }

    /// Mailbox push: the same paste + delayed Return as `sendSubmitFormText`,
    /// but it never queues for a later attach and it reports whether the
    /// Return was dispatched. `false` means nothing was submitted: the
    /// surface was not attached at paste time, it was torn down before the
    /// Return, or `shouldSubmit` (checked just before the Return) said no.
    /// The caller undoes its claim on `false`.
    func sendSubmitFormText(
        _ text: String,
        shouldSubmit: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .newlines)
        // C11H-116: with no Ghostty surface the launch sequence has already gated the prompt on hc's own agent
        // status (idle at its prompt), which is what the screen receipt would have shown; it is delivered through
        // hc after one last liveness/generation check.
        let headless = MainActor.assumeIsolated { surface == nil && hcHeadlessBridge != nil }
        guard !trimmed.isEmpty, surface != nil || headless else {
            completion(false)
            return
        }
        if headless, !shouldSubmit() { completion(false); return }
        var launchGuard: HCInputGuard?
        if !headless { launchGuard = { _ in shouldSubmit() } }
        if enqueueHCInput(trimmed, submit: true, source: .launchPrompt,
            screenGuard: launchGuard, returnGuard: launchGuard,
            queueUntilAttached: false, completion: { outcome in
                if case .written(let receipt) = outcome { completion(receipt.returnWritten) }
                else { completion(false) }
            }) { return }
        // Only into an idle input slot: the push never queues behind (or
        // splices into) another writer's paste-then-Return.
        let started = tryInputTransaction { [weak self] finish in
            guard let self else { finish(); completion(false); return }
            let inputGeneration = self.captureInputGeneration()
            self.writeProgrammaticText(trimmed, marksDraft: false)
            let delay = TimeInterval(max(0, TextBoxBehavior.returnKeyDelayMs)) / 1000.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isInputGenerationCurrent(inputGeneration), shouldSubmit() else {
                    finish()
                    completion(false)
                    return
                }
                self.sendKeyNow(.returnKey)
                finish()
                completion(true)
            }
        }
        if !started { completion(false) }
    }

    /// Dispatch a synthetic Return as a distinct key event after the
    /// paste-settle delay. Used by the interactive text box submit and by the
    /// socket `send` submit path, both of which type text first and must let a
    /// paste-detecting TUI finish ingesting before the Return lands (a Return
    /// inside the input burst is silently swallowed).
    /// Call from inside an input transaction; `then` (the transaction's
    /// finish) runs once the Return has gone out.
    func scheduleSubmitReturnAfterPasteDelay(
        then finish: @escaping () -> Void = {},
        feedAnswerGate: FailClosedCommitGate<FeedAnswerSubmitOutcome>? = nil,
        beforeReturn: (@MainActor () -> Bool)? = nil,
        onReturnDispatched: ((Bool) -> Void)? = nil
    ) {
        let inputGeneration = captureInputGeneration()
        let delayMs: Int
#if DEBUG
        let feedAnswerHoldMs = feedAnswerGate == nil ? 0 : FeedAnswerDebugHold.shared.consume(panelID: id) ?? 0
        if feedAnswerGate != nil {
            delayMs = FeedAnswerTiming.returnDelayMilliseconds(
                baseDelayMs: TextBoxBehavior.returnKeyDelayMs,
                debugHoldMs: feedAnswerHoldMs
            )
        } else {
            delayMs = max(0, TextBoxBehavior.returnKeyDelayMs)
        }
#else
        if feedAnswerGate != nil {
            delayMs = FeedAnswerTiming.returnDelayMilliseconds(
                baseDelayMs: TextBoxBehavior.returnKeyDelayMs,
                debugHoldMs: 0
            )
        } else {
            delayMs = TextBoxBehavior.returnKeyDelayMs
        }
#endif
        if delayMs <= 0 {
            guard isInputGenerationCurrent(inputGeneration) else {
                finish()
                onReturnDispatched?(false)
                return
            }
            if let feedAnswerGate {
                feedAnswerGate.enqueue { work in work() }
            } else {
                let allowed = MainActor.assumeIsolated { beforeReturn?() ?? true }
                let dispatched = allowed && sendKeyNow(.returnKey)
                finish()
                onReturnDispatched?(dispatched)
                return
            }
            finish()
            return
        }
        let delay = TimeInterval(delayMs) / 1000.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isInputGenerationCurrent(inputGeneration) else {
                finish()
                onReturnDispatched?(false)
                return
            }
            if let feedAnswerGate {
                // Run inline on the main actor inside this transaction. The
                // worker may cancel while this is still pending; enqueue then
                // becomes a no-op before any validation or key side effect.
                feedAnswerGate.enqueue { work in work() }
            } else {
                let allowed = MainActor.assumeIsolated { beforeReturn?() ?? true }
                let dispatched = allowed && self.sendKeyNow(.returnKey)
                finish()
                onReturnDispatched?(dispatched)
                return
            }
            finish()
        }
    }

    // MARK: - Programmatic input transactions
    //
    // One programmatic writer at a time per tab. A transaction spans from a
    // writer's first byte to its Return (or the end of a no-submit write):
    // `c11 send`/`send-key`, the text box submit, layout/launch submits, the
    // attach-time flush, and the mailbox push all run inside one. Anything
    // else that writes while one is in flight waits its turn, so no writer
    // ever lands inside another's paste-then-Return window. Main thread only.

    private var inputTransactionActive = false
    private var isRunningInputTransactionBody = false
    private var isDrainingInputTransactions = false
    private var pendingInputTransactions: [(body: (_ finish: @escaping () -> Void) -> Void, watchdogTimeout: TimeInterval)] = []
    private var nextPendingInputTransaction = 0
    /// Bumped when a transaction starts. The mailbox push compares it across
    /// its claim hop: any other writer in between means requeue.
    private(set) var inputTransactionEpoch: UInt64 = 0
    /// A writer that never finishes cannot wedge the tab's input.
    static let inputTransactionWatchdog: TimeInterval = 3

    var isInputTransactionActive: Bool { inputTransactionActive }

    /// Run `body` as the tab's next input transaction: now if the slot is
    /// free, else after the transactions ahead of it. `body` must call
    /// `finish` once its last byte (or its Return) is out.
    func performInputTransaction(
        _ body: @escaping (_ finish: @escaping () -> Void) -> Void,
        watchdogTimeout: TimeInterval = TerminalSurface.inputTransactionWatchdog
    ) {
        if inputTransactionActive || isRunningInputTransactionBody {
            pendingInputTransactions.append((body, watchdogTimeout))
            return
        }
        beginInputTransaction(body, watchdogTimeout: watchdogTimeout)
    }

    /// Run `body` only if the slot is free right now. Returns whether it ran.
    @discardableResult
    func tryInputTransaction(_ body: @escaping (_ finish: @escaping () -> Void) -> Void) -> Bool {
        guard !inputTransactionActive, !isRunningInputTransactionBody else { return false }
        beginInputTransaction(body, watchdogTimeout: Self.inputTransactionWatchdog)
        return true
    }

    private func beginInputTransaction(
        _ body: @escaping (_ finish: @escaping () -> Void) -> Void,
        watchdogTimeout: TimeInterval
    ) {
        inputTransactionActive = true
        inputTransactionEpoch &+= 1
        let epoch = inputTransactionEpoch
        var finished = false
        let finish: () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            self?.endInputTransaction(epoch: epoch)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdogTimeout) { finish() }
        let wasRunning = isRunningInputTransactionBody
        isRunningInputTransactionBody = true
        body(finish)
        isRunningInputTransactionBody = wasRunning
        drainPendingInputTransactions()
    }

    private func endInputTransaction(epoch: UInt64) {
        guard inputTransactionActive, inputTransactionEpoch == epoch else { return }
        inputTransactionActive = false
        drainPendingInputTransactions()
    }

    /// Drain synchronously finishing writers iteratively. A scheduled paste
    /// leaves the slot active and resumes this loop from its finish callback.
    private func drainPendingInputTransactions() {
        guard !isRunningInputTransactionBody, !isDrainingInputTransactions else { return }
        isDrainingInputTransactions = true
        defer {
            isDrainingInputTransactions = false
            if nextPendingInputTransaction == pendingInputTransactions.count {
                pendingInputTransactions.removeAll(keepingCapacity: true)
                nextPendingInputTransaction = 0
            } else if nextPendingInputTransaction >= 64 {
                pendingInputTransactions.removeFirst(nextPendingInputTransaction)
                nextPendingInputTransaction = 0
            }
        }
        while !inputTransactionActive, nextPendingInputTransaction < pendingInputTransactions.count {
            let next = pendingInputTransactions[nextPendingInputTransaction]
            nextPendingInputTransaction += 1
            beginInputTransaction(next.body, watchdogTimeout: next.watchdogTimeout)
        }
    }

    // MARK: - [TextBox] TextBoxInput integration helpers
    //
    // The TextBoxInputContainer needs to move first-responder back to the
    // terminal view, forward raw NSEvents, and send synthetic key events
    // (Return, arrows, Tab, Backspace, Escape) when key routing decides
    // the keystroke belongs to the terminal instead of the TextBox. These
    // helpers are additive — they do not touch `forceRefresh` or any
    // other typing-latency-sensitive hot path.

    /// Move keyboard focus back to the terminal surface view.
    func focusTerminalView() {
        let view = surfaceView
        guard let window = view.window else { return }
        DispatchQueue.main.async {
            window.makeFirstResponder(view)
        }
    }

#if DEBUG
    /// Test seam (`debug.terminal.operator_keys`): feed `text` through the real
    /// `keyDown` handling as if the operator typed it: the touched/key clocks,
    /// Return classification and the lifecycle edge all run exactly as for a
    /// physical key. Unlike `debug.type` it does not activate the app or move
    /// focus. Covers lowercase US letters, space and `\r` (Return). Returns
    /// the number of keys delivered; 0 when the view has no window.
    func debugSimulateOperatorKeys(_ text: String) -> Int {
        let keyCodes: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8,
            "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
            "m": 46, " ": 49, "\r": 36,
        ]
        let view = surfaceView
        guard let window = view.window else { return 0 }
        var delivered = 0
        for ch in text {
            guard let keyCode = keyCodes[ch] else { continue }
            let characters = String(ch)
            guard let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ) else { continue }
            view.keyDown(with: event)
            delivered += 1
        }
        return delivered
    }
#endif

    /// Build a synthetic `NSEvent` for a named key and deliver it to the
    /// terminal surface the same way AppKit would route a real keystroke.
    @discardableResult
    func sendSyntheticKey(
        characters: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        captureNativeHandoffFor expectedSurface: ghostty_surface_t? = nil
    ) -> Bool {
        let view = surfaceView
        guard let window = view.window else { return false }
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else { return false }
        // Fabricated for socket `send` (and the text box): not the operator's own
        // keystroke, so it must not stamp the "touched" clock.
        if let expectedSurface {
            view.beginSyntheticKeyHandoffCapture(expectedSurface: expectedSurface)
        }
        view.isSynthesizingKey = true
        defer { view.isSynthesizingKey = false }
        view.keyDown(with: event)
        if expectedSurface != nil {
            return view.endSyntheticKeyHandoffCapture()
        }
        return true
    }

    /// Named-key wrapper used by `TextBoxInputContainer` when routing
    /// decides a keystroke belongs to the terminal (Rule 5/9) or when
    /// submitting via bracket-paste (`TextBoxSubmit`), and by the socket
    /// `send` submit path.
    ///
    /// C11-173: `sendSyntheticKey` needs `view.window` to fabricate an
    /// `NSEvent`, and a pane in a *background workspace* is portal-detached —
    /// its view has no window. That made every socket-driven submit into a
    /// background agent a silent no-op: the text landed, the Return did not,
    /// and the message sat in the composer forever while `send` reported OK.
    /// Inject straight into Ghostty when there is no window; every key in
    /// `TerminalKey` is a control key, so the keycode alone encodes it.
    func sendKey(_ key: TextBoxKeyRouting.TerminalKey) {
        writeOrDefer { [weak self] in self?.sendKeyNow(key) }
    }

    /// Send now, inside the current transaction (or with none active).
    @discardableResult
    func sendKeyNow(
        _ key: TextBoxKeyRouting.TerminalKey,
        captureNativeHandoff: Bool = false
    ) -> Bool {
        #if DEBUG
        if case .returnKey = key, let sink = returnKeySinkForTesting { sink(); return true }
        #endif
        if case .returnKey = key {
            PanelLivenessDeriver.onAgentLifecycleChanged(
                surfaceId: id,
                workspaceId: workspaceId,
                activity: .working,
                source: .submit
            )
        }
        let currentSurface = surface
        if captureNativeHandoff, currentSurface == nil { return false }
        if surfaceView.window == nil, let currentSurface {
            return sendKeyDirectlyToSurface(keyCode: key.keyCode, surface: currentSurface)
        }
        return sendSyntheticKey(
            characters: key.characters,
            keyCode: key.keyCode,
            captureNativeHandoffFor: captureNativeHandoff ? currentSurface : nil
        )
    }

    func armFeedAnswerFlagLowerSuppression() {
        surfaceView.suppressNextSyntheticFlagLower = true
    }

    func clearFeedAnswerFlagLowerSuppression() {
        surfaceView.suppressNextSyntheticFlagLower = false
    }

    /// Window-independent key injection: hand Ghostty the key event directly
    /// rather than routing a synthesized `NSEvent` through AppKit. Ghostty owns
    /// the keycode → PTY-bytes translation, so this produces the same bytes a
    /// real keypress would.
    @discardableResult
    private func sendKeyDirectlyToSurface(keyCode: UInt16, surface: ghostty_surface_t) -> Bool {
        var event = ghostty_input_key_s()
        event.action = GHOSTTY_ACTION_PRESS
        event.keycode = UInt32(keyCode)
        event.mods = GHOSTTY_MODS_NONE
        event.consumed_mods = GHOSTTY_MODS_NONE
        event.unshifted_codepoint = 0
        event.composing = false
        event.text = nil
        return ghostty_surface_key(surface, event)
    }

    /// Pass-through for a fully-formed NSEvent (Rule 2 `forwardControl`).
    func forwardKeyEvent(_ event: NSEvent) {
        surfaceView.keyDown(with: event)
    }

    /// Whether the user has scrolled up to review scrollback. Used by
    /// `TextBoxInputContainer` to decide whether to restore scroll
    /// position after the TextBox resizes (which triggers SIGWINCH).
    var isScrolledUp: Bool {
        hostedView.isUserScrolledAwayFromBottom
    }

    /// Current scrollbar offset (row index), if Ghostty has reported one.
    var scrollbarOffset: UInt64? {
        hostedView.currentScrollbarOffset
    }

    /// Scroll the terminal back to a saved row. Used to preserve scroll
    /// position across TextBox height changes.
    func scrollToRow(_ row: UInt64) {
        _ = performBindingAction("scroll_to_row:\(row)")
    }

    // Socket / API operations are an explicit runtime demand: they must be able to
    // start a terminal in a background workspace without selecting that workspace.
    // When there is no real window yet, bootstrap Ghostty in a hidden window and
    // reconcile display/window state when the terminal is later presented for real.
    func requestBackgroundSurfaceStartIfNeeded() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.requestBackgroundSurfaceStartIfNeeded()
            }
            return
        }

        guard portalLifecycleState == .live, surface == nil else { return }
        guard !backgroundSurfaceStartQueued else { return }
        backgroundSurfaceStartQueued = true
        if let sink = Self.backgroundStartSink {
            sink(self) { [weak self] in self?.backgroundSurfaceStartQueued = false }
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.backgroundSurfaceStartQueued = false
                guard self.portalLifecycleState == .live, self.surface == nil else { return }
                #if DEBUG
                let startedAt = ProcessInfo.processInfo.systemUptime
                #endif
                if let view = self.attachedView, view.window != nil {
                    // The view is in a real window already — straightforward create.
                    self.createSurface(for: view)
                } else {
                    // Offscreen surface. Install the view in a hidden bootstrap window
                    // so `ghostty_surface_new` has a non-nil `view.window`; the real
                    // window will swap in via `reconcileAttachedWindowIfNeeded`.
                    self.scheduleHeadlessRuntimeStartIfNeeded(reason: "background-input")
                }
                #if DEBUG
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
                let inWindow = (self.attachedView?.window != nil) ? 1 : 0
                dlog(
                    "surface.background_start surface=\(self.id.uuidString.prefix(8)) inWindow=\(inWindow) ready=\(self.surface != nil ? 1 : 0) ms=\(String(format: "%.2f", elapsedMs))"
                )
                #endif
            }
        }
    }

    private func writeTextData(_ data: Data, to surface: ghostty_surface_t) {
        #if DEBUG
        if let sink = textSinkForTesting { sink(data); return }
        #endif
        if MainActor.assumeIsolated({ usesPersistentHCInput }) {
            MainActor.assumeIsolated { hcSession?.recordInputOutcome(.refused(.unavailable)) }
            return
        }
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_text(surface, baseAddress, UInt(rawBuffer.count))
        }
    }

    private func enqueuePendingText(_ data: Data) {
        let incomingBytes = data.count
        while !pendingTextQueue.isEmpty && pendingTextBytes + incomingBytes > maxPendingTextBytes {
            let dropped = pendingTextQueue.removeFirst()
            pendingTextBytes -= dropped.count
        }

        pendingTextQueue.append(data)
        pendingTextBytes += incomingBytes
        #if DEBUG
        dlog(
            "surface.send_text.queue surface=\(id.uuidString.prefix(8)) chunks=\(pendingTextQueue.count) bytes=\(pendingTextBytes)"
        )
        #endif
    }

    private func flushPendingTextIfNeeded() {
        #if DEBUG
        if let expiry = debugPendingFlushHoldUntil,
           ProcessInfo.processInfo.systemUptime < expiry { return }
        #endif
        guard let surface = surface, !pendingTextQueue.isEmpty else { return }
        let queued = pendingTextQueue
        let queuedBytes = pendingTextBytes
        pendingTextQueue.removeAll(keepingCapacity: false)
        pendingTextBytes = 0

        for chunk in queued {
            writeTextData(chunk, to: surface)
        }
        // If `sendSubmitFormText` was called before the surface attached, it
        // set this flag so submission is deferred until the queued bytes have
        // actually reached the surface. `view.window` is guaranteed non-nil
        // here because surface creation gates on it (createSurface(for:)).
        if pendingSubmitOnFlush {
            pendingSubmitOnFlush = false
            performInputTransaction { [weak self] finish in
                guard let self else { return finish() }
                self.scheduleSubmitReturnAfterPasteDelay(then: finish)
            }
        }
        #if DEBUG
        dlog(
            "surface.send_text.flush surface=\(id.uuidString.prefix(8)) chunks=\(queued.count) bytes=\(queuedBytes)"
        )
        #endif
    }

    /// Run a Ghostty binding action (AppleScript `perform action`, the
    /// command palette). An action that writes into the input line (`text:`,
    /// `csi:`, `esc:`, a paste) is a programmatic writer like any other: it
    /// waits behind an in-flight input transaction and leaves a draft unless
    /// it ends in a Return.
    func performBindingAction(_ action: String) -> Bool {
        guard surface != nil else { return false }
        guard Self.bindingActionWritesInput(action) else { return runBindingAction(action) }
        var result = true
        writeOrDefer { [weak self] in
            guard let self else { return }
            result = self.runBindingAction(action)
            if result, !(action.hasSuffix("\\r") || action.hasSuffix("\\n")) {
                self.lastOperatorKeyAt = Date()
            }
        }
        return result
    }

    static func bindingActionWritesInput(_ action: String) -> Bool {
        let name = action.split(separator: ":", maxSplits: 1).first.map(String.init) ?? action
        return ["text", "csi", "esc", "paste_from_clipboard", "paste_from_selection"].contains(name)
    }

    private func runBindingAction(_ action: String) -> Bool {
        guard let surface = surface else { return false }
        return action.withCString { cString in
            ghostty_surface_binding_action(surface, cString, UInt(strlen(cString)))
        }
    }

    @discardableResult
    func toggleKeyboardCopyMode() -> Bool {
        let handled = surfaceView.toggleKeyboardCopyMode()
        if handled {
            setKeyboardCopyModeActive(surfaceView.isKeyboardCopyModeActive)
        }
        return handled
    }

    func setKeyboardCopyModeActive(_ active: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setKeyboardCopyModeActive(active)
            }
            return
        }

        if keyboardCopyModeActive != active {
            keyboardCopyModeActive = active
        }
        hostedView.syncKeyStateIndicator(text: surfaceView.currentKeyStateIndicatorText)
    }

    func hasSelection() -> Bool {
        guard let surface = surface else { return false }
        return ghostty_surface_has_selection(surface)
    }

#if DEBUG
    var debugCallbackContext: GhosttySurfaceCallbackContext? {
        surfaceCallbackContext?.takeUnretainedValue()
    }

    @MainActor
    func setNeedsConfirmCloseOverrideForTesting(_ value: Bool?) {
        needsConfirmCloseOverrideForTesting = value
    }

    /// Test-only helper to deterministically simulate a released runtime surface.
    @MainActor
    func releaseSurfaceForTesting() {
        nativeInputGeneration &+= 1
        let nativeBridge = hcNativeBridge
        hcNativeBridge = nil
        hcSession?.detachSurface()
        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil

        guard let surfaceToFree = surface else {
            callbackContext?.release()
            return
        }

        surface = nil
        if let nativeBridge { nativeBridge.release {}; return }
        ghostty_surface_free(surfaceToFree)
        callbackContext?.release()
    }
#endif

    deinit {
        let runtime = hcSession
        Task { @MainActor in runtime?.detachSurface() }
        let nativeBridge = hcNativeBridge
        hcNativeBridge = nil
        markPortalLifecycleClosed(reason: "deinit")
        closeHeadlessStartupWindowIfNeeded()

        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil

        // Nil out the surface pointer so any in-flight closures (e.g. geometry
        // reconcile dispatched via DispatchQueue.main.async) that read self.surface
        // before this object is fully deallocated will see nil and bail out,
        // rather than passing a freed pointer to ghostty_surface_refresh (#432).
        let surfaceToFree = surface
        surface = nil

        if let nativeBridge {
            nativeBridge.release {}
            return
        }

        guard let surfaceToFree else {
#if DEBUG
            dlog(
                "surface.lifecycle.deinit.skip surface=\(id.uuidString.prefix(5)) " +
                "workspace=\(workspaceId.uuidString.prefix(5)) reason=noRuntimeSurface"
            )
#endif
            callbackContext?.release()
            return
        }

#if DEBUG
        let surfaceToken = String(id.uuidString.prefix(5))
        let workspaceToken = String(workspaceId.uuidString.prefix(5))
        dlog(
            "surface.lifecycle.deinit.begin surface=\(surfaceToken) " +
            "workspace=\(workspaceToken) hasAttachedView=\(attachedView != nil ? 1 : 0) " +
            "hostedInWindow=\(hostedView.window != nil ? 1 : 0)"
        )
#endif

        // Keep teardown asynchronous to avoid re-entrant close/deinit loops, but retain
        // callback userdata until surface free completes so callbacks never dereference
        // a deallocated view pointer.
        Task { @MainActor in
            ghostty_surface_free(surfaceToFree)
            callbackContext?.release()
#if DEBUG
            dlog(
                "surface.lifecycle.deinit.end surface=\(surfaceToken) " +
                "workspace=\(workspaceToken) freed=1"
            )
#endif
        }
    }
}

// MARK: - Ghostty Surface View

class GhosttyNSView: NSView, NSUserInterfaceValidations {
    private static let focusDebugEnabled: Bool = {
        if ProcessInfo.processInfo.environment["CMUX_FOCUS_DEBUG"] == "1" {
            return true
        }
        return UserDefaults.standard.bool(forKey: "cmuxFocusDebug")
    }()
    private static let dropTypes: Set<NSPasteboard.PasteboardType> = [
        .string,
        .fileURL,
        .URL
    ]
    private static let panelTransferPasteboardType = DragOverlayRoutingPolicy.bonsplitTabTransferType
    private static let sidebarWorkspaceReorderPasteboardType = NSPasteboard.PasteboardType("com.stage11.c11.sidebar-tab-reorder")
    private static let shellEscapeCharacters = "\\ ()[]{}<>\"'`!#$&;|*?\t"

    fileprivate static func focusLog(_ message: String) {
        guard focusDebugEnabled else { return }
        FocusLogStore.shared.append(message)
        NSLog("[FOCUSDBG] %@", message)
    }

    weak var terminalSurface: TerminalSurface?
    var scrollbar: GhosttyScrollbar?
    /// True only while `TerminalSurface.sendSyntheticKey` drives `keyDown`.
    var isSynthesizingKey = false
    var suppressNextSyntheticFlagLower = false
    private var handoffCaptureExpectedSurface: ghostty_surface_t?
    private var handoffCaptureObserved: (surface: ghostty_surface_t, handled: Bool)?
    var cellSize: CGSize = .zero
    var desiredFocus: Bool = false
    var suppressingReparentFocus: Bool = false
    var workspaceId: UUID?
    var onFocus: (() -> Void)?
    var onTriggerFlash: (() -> Void)?
    var backgroundColor: NSColor?
    private var appliedColorScheme: ghostty_color_scheme_e?
    private var lastLoggedSurfaceBackgroundSignature: String?
    private var lastLoggedWindowBackgroundSignature: String?
    private var keySequence: [ghostty_input_trigger_s] = []
    private var keyTables: [String] = []
    fileprivate private(set) var keyboardCopyModeActive = false
    private var keyboardCopyModeConsumedKeyUps: Set<UInt16> = []
    private var keyboardCopyModeInputState = TerminalKeyboardCopyModeInputState()
    private var dispatchingPanelLinkClick = false
    /// A click on a c11 link held back from a program that holds the mouse
    /// (C11H-325), or held back from Ghostty as a plain click with the mouse
    /// uncaptured (C11H-427, `capturedPanelLinkClickIsPlain`), and the
    /// press's modifiers for its replay.
    private var capturedPanelLinkClick: CapturedPanelLinkClick?
    private var capturedPanelLinkClickIsPlain = false
    private var capturedPanelLinkPressMods = GHOSTTY_MODS_NONE
    /// A held plain click's navigation, waiting out Ghostty's repeat interval,
    /// with the click for its replay. A press in the view that continues the
    /// click's sequence replays it to Ghostty first (a double or triple click
    /// selects); any other press, a key after the release, focus leaving the
    /// view, another button, a window move or teardown drops it unseen.
    private var pendingPanelLinkOpen: PendingPanelLinkOpen?
    private struct PendingPanelLinkOpen {
        let item: DispatchWorkItem
        let href: String
        let click: CapturedPanelLinkClick
        let mods: ghostty_input_mods_e
        let intent: PendingPanelLinkOpenIntent
        /// The mirrored count before the held press, for when Ghostty never sees it.
        let sequenceBefore: TerminalClickSequence
    }
    /// Ghostty's click count as c11 mirrors it, for every left press here.
    private var panelLinkClickSequence = TerminalClickSequence()
    /// The mirrored count before the held press now in `capturedPanelLinkClick`.
    private var panelLinkSequenceBeforeHeld = TerminalClickSequence()
    /// The captured Cmd-hover's last read; nil when it is not running.
    private var capturedPanelLinkHover: CapturedPanelLinkHover?
    private let panelLinkNotice = PanelLinkNoticePresenter()
    /// The drag whose in-app file refusal has been explained (C11H-363).
    private var inAppDropNoticeSequence: Int?
    private let panelLinkPreview = TerminalPanelLinkPreview()
    private var keyboardCopyModeViewportRow: Int?

    func beginSyntheticKeyHandoffCapture(expectedSurface: ghostty_surface_t) {
        handoffCaptureExpectedSurface = expectedSurface
        handoffCaptureObserved = nil
    }

    func endSyntheticKeyHandoffCapture() -> Bool {
        defer {
            handoffCaptureExpectedSurface = nil
            handoffCaptureObserved = nil
        }
        guard let expected = handoffCaptureExpectedSurface,
              let observed = handoffCaptureObserved,
              observed.surface == expected else { return false }
        return observed.handled
    }
    /// Tracks whether the user has explicitly entered visual selection mode (v).
    /// Separate from Ghostty's `has_selection` because copy mode always maintains
    /// a 1-cell selection as a visible cursor. This flag determines whether
    /// movements should extend the selection (visual) or scroll the viewport.
    private var keyboardCopyModeVisualActive = false
    fileprivate var isKeyboardCopyModeActive: Bool { keyboardCopyModeActive }
    fileprivate var currentKeyStateIndicatorText: String? {
        if let name = keyTables.last {
            return terminalKeyTableIndicatorText(name)
        }

        if keyboardCopyModeActive {
            return terminalKeyboardCopyModeIndicatorText
        }

        return nil
    }
#if DEBUG
    private static let keyLatencyProbeEnabled: Bool = {
        if ProcessInfo.processInfo.environment["CMUX_KEY_LATENCY_PROBE"] == "1" {
            return true
        }
        return UserDefaults.standard.bool(forKey: "cmuxKeyLatencyProbe")
    }()
    static var debugGhosttySurfaceKeyEventObserver: ((ghostty_input_key_s) -> Void)?
#endif
    private var eventMonitor: Any?
    private var trackingArea: NSTrackingArea?
    private var windowObserver: NSObjectProtocol?
    private var lastScrollEventTime: CFTimeInterval = 0
    private var visibleInUI: Bool = true
    private var pendingSurfaceSize: CGSize?
#if DEBUG
    /// Every size asked for since a test set this to an empty list. Nil, and free, otherwise.
    var debugSurfaceSizeRequests: [CGSize]?
#endif
    private var deferredSurfaceSizeRetryQueued = false
    private var lastDrawableSize: CGSize = .zero
    private var isFindEscapeSuppressionArmed = false
#if DEBUG
    private var lastSizeSkipSignature: String?
#endif

    private var hasUsableFocusGeometry: Bool {
        bounds.width > 1 && bounds.height > 1
    }

    static func shouldRequestFirstResponderForMouseFocus(
        focusFollowsMouseEnabled: Bool,
        pressedMouseButtons: Int,
        appIsActive: Bool,
        windowIsKey: Bool,
        alreadyFirstResponder: Bool,
        visibleInUI: Bool,
        hasUsableGeometry: Bool,
        hiddenInHierarchy: Bool
    ) -> Bool {
        guard focusFollowsMouseEnabled else { return false }
        guard pressedMouseButtons == 0 else { return false }
        guard appIsActive, windowIsKey else { return false }
        guard !alreadyFirstResponder else { return false }
        guard visibleInUI, hasUsableGeometry, !hiddenInHierarchy else { return false }
        return true
    }

        // Visibility is used for focus gating, not for libghostty occlusion.
        fileprivate var isVisibleInUI: Bool { visibleInUI }
        fileprivate func setVisibleInUI(_ visible: Bool) {
            visibleInUI = visible
            if !visible { panelLinkPreview.clear() }
        }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        // Only enable our instrumented CAMetalLayer in targeted debug/test scenarios.
        // The lock in GhosttyMetalLayer.nextDrawable() adds overhead we don't want in normal runs.
        wantsLayer = true
        layer?.masksToBounds = true
        installEventMonitor()
        updateTrackingAreas()
        registerForDraggedTypes(Array(Self.dropTypes))
    }

    private func effectiveBackgroundColor() -> NSColor {
        let base = backgroundColor ?? GhosttyApp.shared.defaultBackgroundColor
        let opacity = GhosttyApp.shared.defaultBackgroundOpacity
        return base.withAlphaComponent(opacity)
    }

    func applySurfaceBackground() {
        let color = effectiveBackgroundColor()
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // GhosttySurfaceScrollView owns the panel background fill. Keeping this layer clear
            // avoids stacking multiple identical translucent backgrounds (which looks opaque).
            layer.backgroundColor = NSColor.clear.cgColor
            layer.isOpaque = false
            CATransaction.commit()
        }
        terminalSurface?.hostedView.setBackgroundColor(color)
        if GhosttyApp.shared.backgroundLogEnabled {
            let signature = "\(color.hexString()):\(String(format: "%.3f", color.alphaComponent))"
            if signature != lastLoggedSurfaceBackgroundSignature {
                lastLoggedSurfaceBackgroundSignature = signature
                let hasOverride = backgroundColor != nil
                let overrideHex = backgroundColor?.hexString() ?? "nil"
                let defaultHex = GhosttyApp.shared.defaultBackgroundColor.hexString()
                let source = hasOverride ? "surfaceOverride" : "defaultBackground"
                GhosttyApp.shared.logBackground(
                    "surface background applied tab=\(workspaceId?.uuidString ?? "unknown") surface=\(terminalSurface?.id.uuidString ?? "unknown") source=\(source) override=\(overrideHex) default=\(defaultHex) color=\(color.hexString()) opacity=\(String(format: "%.3f", color.alphaComponent))"
                )
            }
        }
    }

    // Theme/background application is window-local. During cross-window workspace
    // switches (e.g. jump-to-unread), the global active tab manager can lag behind.
    // Prefer the owning window's selected workspace when available.
    static func shouldApplyWindowBackground(
        surfaceWorkspaceId: UUID?,
        owningManagerExists: Bool,
        owningSelectedWorkspaceId: UUID?,
        activeSelectedWorkspaceId: UUID?
    ) -> Bool {
        guard let surfaceWorkspaceId else { return true }
        if owningManagerExists {
            guard let owningSelectedWorkspaceId else { return true }
            return owningSelectedWorkspaceId == surfaceWorkspaceId
        }
        if let activeSelectedWorkspaceId {
            return activeSelectedWorkspaceId == surfaceWorkspaceId
        }
        return true
    }

    func applyWindowBackgroundIfActive() {
        guard let window else { return }
        let appDelegate = AppDelegate.shared
        let owningManager = workspaceId.flatMap { appDelegate?.workspaceManagerFor(workspaceId: $0) }
        let owningSelectedWorkspaceId = owningManager?.selectedWorkspaceId
        let activeSelectedWorkspaceId = owningManager == nil ? appDelegate?.workspaceManager?.selectedWorkspaceId : nil
        guard Self.shouldApplyWindowBackground(
            surfaceWorkspaceId: workspaceId,
            owningManagerExists: owningManager != nil,
            owningSelectedWorkspaceId: owningSelectedWorkspaceId,
            activeSelectedWorkspaceId: activeSelectedWorkspaceId
        ) else {
            return
        }
        applySurfaceBackground()
        let color = effectiveBackgroundColor()
        if cmuxShouldUseClearWindowBackground(for: color.alphaComponent) {
            window.backgroundColor = cmuxTransparentWindowBaseColor()
            window.isOpaque = false
        } else {
            window.backgroundColor = color
            window.isOpaque = color.alphaComponent >= 1.0
        }
        if GhosttyApp.shared.backgroundLogEnabled {
            let signature = "\(cmuxShouldUseClearWindowBackground(for: color.alphaComponent) ? "transparent" : color.hexString()):\(String(format: "%.3f", color.alphaComponent))"
            if signature != lastLoggedWindowBackgroundSignature {
                lastLoggedWindowBackgroundSignature = signature
                let hasOverride = backgroundColor != nil
                let overrideHex = backgroundColor?.hexString() ?? "nil"
                let defaultHex = GhosttyApp.shared.defaultBackgroundColor.hexString()
                let source = hasOverride ? "surfaceOverride" : "defaultBackground"
                GhosttyApp.shared.logBackground(
                    "window background applied tab=\(workspaceId?.uuidString ?? "unknown") surface=\(terminalSurface?.id.uuidString ?? "unknown") source=\(source) override=\(overrideHex) default=\(defaultHex) transparent=\(cmuxShouldUseClearWindowBackground(for: color.alphaComponent)) color=\(color.hexString()) opacity=\(String(format: "%.3f", color.alphaComponent))"
                )
            }
        }
    }

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            return self?.localEventHandler(event) ?? event
        }
    }

    private func localEventHandler(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .scrollWheel:
            return localEventScrollWheel(event)
        default:
            return event
        }
    }

    private func localEventScrollWheel(_ event: NSEvent) -> NSEvent? {
        guard let window,
              let eventWindow = event.window,
              window == eventWindow else { return event }

        let location = convert(event.locationInWindow, from: nil)
        guard hitTest(location) == self else { return event }

        Self.focusLog("localEventScrollWheel: window=\(ObjectIdentifier(window)) firstResponder=\(String(describing: window.firstResponder))")
        return event
    }

    func attachSurface(_ surface: TerminalSurface) {
        let isSameSurface = terminalSurface === surface
        let isAlreadyAttached = surface.isAttached(to: self)
        if !isSameSurface {
            appliedColorScheme = nil
        }
        terminalSurface = surface
        workspaceId = surface.workspaceId
        if !isAlreadyAttached {
            surface.attachToView(self)
        } else {
            // The surface is already attached (typically created in the headless
            // bootstrap window). The view is now being mounted into the real
            // portal; swap windows and re-assert display id so vsync resumes on
            // the correct screen.
            surface.reconcileAttachedWindowIfNeeded(for: self)
        }
        surface.setKeyboardCopyModeActive(keyboardCopyModeActive)
        if !isAlreadyAttached {
            updateSurfaceSize()
        }
        applySurfaceBackground()
        applySurfaceColorScheme(force: !isSameSurface || !isAlreadyAttached)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        panelLinkPreview.clear()
        cancelPendingPanelLinkOpen()
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
#if DEBUG
        dlog(
            "surface.view.windowMove surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "inWindow=\(window != nil ? 1 : 0) bounds=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
            "pending=\(String(format: "%.1fx%.1f", pendingSurfaceSize?.width ?? 0, pendingSurfaceSize?.height ?? 0))"
        )
#endif
        guard let window else {
            // The view just left its window — split-close restructuring, workspace
            // teardown, a portal handoff. Ghostty's display link can be left stopped
            // by that, and the recovery is a display-id re-assert. Drop the memo so
            // the next one gets through even if the view comes back to the same
            // screen and no `force: true` site fires.
            terminalSurface?.invalidateDisplayIDMemo()
            return
        }

        // If the surface creation was deferred while detached, create/attach it now.
        terminalSurface?.attachToView(self)
        if let terminalSurface {
            NotificationCenter.default.post(
                name: .terminalSurfaceHostedViewDidMoveToWindow,
                object: terminalSurface,
                userInfo: [
                    "surfaceId": terminalSurface.id,
                    "workspaceId": terminalSurface.workspaceId
                ]
            )
        }

        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] notification in
            self?.windowDidChangeScreen(notification)
        }

        if let displayID = window.screen?.displayID {
            terminalSurface?.applyDisplayID(displayID, force: true)
        }

        // Recompute from current bounds after layout. Pending size is only a fallback
        // when we don't have usable bounds (e.g. detached/off-window transitions).
        superview?.layoutSubtreeIfNeeded()
        layoutSubtreeIfNeeded()
        updateSurfaceSize()
        applySurfaceBackground()
        applySurfaceColorScheme(force: true)
        GhosttyApp.shared.synchronizeThemeWithAppearance(
            effectiveAppearance,
            source: "surface.viewDidMoveToWindow"
        )
        applyWindowBackgroundIfActive()
        invalidateTextInputCoordinates()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if GhosttyApp.shared.backgroundLogEnabled {
            let bestMatch = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            GhosttyApp.shared.logBackground(
                "surface appearance changed tab=\(workspaceId?.uuidString ?? "nil") surface=\(terminalSurface?.id.uuidString ?? "nil") bestMatch=\(bestMatch?.rawValue ?? "nil")"
            )
        }
        applySurfaceColorScheme()
        GhosttyApp.shared.synchronizeThemeWithAppearance(
            effectiveAppearance,
            source: "surface.viewDidChangeEffectiveAppearance"
        )
    }

    fileprivate func updateOcclusionState() {
        // Intentionally no-op: we don't drive libghostty occlusion from AppKit occlusion state.
        // This avoids transient clears during reparenting and keeps rendering logic minimal.
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        updateSurfaceSize()
        invalidateTextInputCoordinates()
    }

    override func layout() {
        super.layout()
        updateSurfaceSize()
        invalidateTextInputCoordinates()
    }

    override var isOpaque: Bool { false }

    private func resolvedSurfaceSize(preferred size: CGSize?) -> CGSize {
        if let size,
           size.width > 0,
           size.height > 0 {
            return size
        }

        let currentBounds = bounds.size
        if currentBounds.width > 0, currentBounds.height > 0 {
            return currentBounds
        }

        if let pending = pendingSurfaceSize,
           pending.width > 0,
           pending.height > 0 {
            return pending
        }

        return currentBounds
    }

    private static func hasTabDragPasteboardTypes() -> Bool {
        let types = NSPasteboard(name: .drag).types ?? []
        return types.contains(panelTransferPasteboardType) || types.contains(sidebarWorkspaceReorderPasteboardType)
    }

    private static func isDragResizeEvent(_ eventType: NSEvent.EventType?) -> Bool {
        switch eventType {
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private static func shouldDeferSurfaceResizeForActiveDrag() -> Bool {
        // The drag pasteboard can retain tab-transfer UTIs briefly after a split command
        // or other layout churn. Only defer terminal resizes while an actual drag event
        // is in flight; otherwise pre-existing panes can stay stuck at their old size.
        guard hasTabDragPasteboardTypes() else { return false }
        return isDragResizeEvent(NSApp.currentEvent?.type)
    }

    private func activeSurfaceResizeDeferralReason() -> String? {
        return Self.shouldDeferSurfaceResizeForActiveDrag() ? "tabDrag" : nil
    }

    private func scheduleDeferredSurfaceSizeRetryIfNeeded() {
        guard window != nil else { return }
        guard !deferredSurfaceSizeRetryQueued else { return }
        deferredSurfaceSizeRetryQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deferredSurfaceSizeRetryQueued = false
            _ = self.updateSurfaceSize()
        }
    }

    @discardableResult
    private func updateSurfaceSize(size: CGSize? = nil) -> Bool {
        guard let terminalSurface = terminalSurface else { return false }
        let size = resolvedSurfaceSize(preferred: size)
#if DEBUG
        debugSurfaceSizeRequests?.append(size)
#endif
        guard size.width > 0 && size.height > 0 else {
#if DEBUG
            let signature = "nonPositive-\(Int(size.width))x\(Int(size.height))"
            if lastSizeSkipSignature != signature {
                dlog(
                    "surface.size.defer surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                    "reason=nonPositive size=\(String(format: "%.1fx%.1f", size.width, size.height)) " +
                    "inWindow=\(window != nil ? 1 : 0)"
                )
                lastSizeSkipSignature = signature
            }
#endif
            return false
        }
        pendingSurfaceSize = size
        if let deferralReason = activeSurfaceResizeDeferralReason() {
            scheduleDeferredSurfaceSizeRetryIfNeeded()
#if DEBUG
            let signature = "\(deferralReason)-\(Int(size.width.rounded()))x\(Int(size.height.rounded()))"
            if lastSizeSkipSignature != signature {
                dlog(
                    "surface.size.defer surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(deferralReason) " +
                    "size=\(String(format: "%.1fx%.1f", size.width, size.height)) " +
                    "inWindow=\(window != nil ? 1 : 0)"
                )
                lastSizeSkipSignature = signature
            }
#endif
            return false
        }

        guard let window else {
#if DEBUG
            let signature = "noWindow-\(Int(size.width))x\(Int(size.height))"
            if lastSizeSkipSignature != signature {
                dlog(
                    "surface.size.defer surface=\(terminalSurface.id.uuidString.prefix(5)) reason=noWindow " +
                    "size=\(String(format: "%.1fx%.1f", size.width, size.height))"
                )
                lastSizeSkipSignature = signature
            }
#endif
            return false
        }

        // First principles: derive pixel size from AppKit's backing conversion for the current
        // window/screen. Avoid updating Ghostty while detached from a window.
        let backingSize = convertToBacking(NSRect(origin: .zero, size: size)).size
        guard backingSize.width > 0, backingSize.height > 0 else {
#if DEBUG
            let signature = "zeroBacking-\(Int(backingSize.width))x\(Int(backingSize.height))"
            if lastSizeSkipSignature != signature {
                dlog(
                    "surface.size.defer surface=\(terminalSurface.id.uuidString.prefix(5)) reason=zeroBacking " +
                    "size=\(String(format: "%.1fx%.1f", size.width, size.height)) " +
                    "backing=\(String(format: "%.1fx%.1f", backingSize.width, backingSize.height))"
                )
                lastSizeSkipSignature = signature
            }
#endif
            return false
        }
#if DEBUG
        if lastSizeSkipSignature != nil {
            dlog(
                "surface.size.resume surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "size=\(String(format: "%.1fx%.1f", size.width, size.height)) " +
                "backing=\(String(format: "%.1fx%.1f", backingSize.width, backingSize.height))"
            )
            lastSizeSkipSignature = nil
        }
#endif
        let xScale = backingSize.width / size.width
        let yScale = backingSize.height / size.height
        let layerScale = max(1.0, window.backingScaleFactor)
        let drawablePixelSize = CGSize(
            width: floor(max(0, backingSize.width)),
            height: floor(max(0, backingSize.height))
        )
        var didChange = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let layer, !nearlyEqual(layer.contentsScale, layerScale) {
            didChange = true
        }
        layer?.contentsScale = layerScale
        layer?.masksToBounds = true
        if let metalLayer = layer as? CAMetalLayer {
            if drawablePixelSize != lastDrawableSize || metalLayer.drawableSize != drawablePixelSize {
                if metalLayer.drawableSize != drawablePixelSize {
                    didChange = true
                }
                if metalLayer.drawableSize != drawablePixelSize {
                    metalLayer.drawableSize = drawablePixelSize
                }
                lastDrawableSize = drawablePixelSize
            }
        }
        CATransaction.commit()

        let surfaceSizeChanged = terminalSurface.updateSize(
            width: size.width,
            height: size.height,
            xScale: xScale,
            yScale: yScale,
            layerScale: layerScale,
            backingSize: backingSize
        )
        return didChange || surfaceSizeChanged
    }

    @discardableResult
    fileprivate func pushTargetSurfaceSize(_ size: CGSize) -> Bool {
        updateSurfaceSize(size: size)
    }

    /// Force a full size reconciliation for the current bounds.
    /// Keep the drawable-size cache intact so redundant refresh paths do not
    /// reallocate Metal drawables when the pixel size is unchanged.
    @discardableResult
    func forceRefreshSurface() -> Bool {
        updateSurfaceSize()
    }

    private func nearlyEqual(_ lhs: CGFloat, _ rhs: CGFloat, epsilon: CGFloat = 0.0001) -> Bool {
        abs(lhs - rhs) <= epsilon
    }

    func expectedPixelSize(for pointsSize: CGSize) -> CGSize {
        let backing = convertToBacking(NSRect(origin: .zero, size: pointsSize)).size
        if backing.width > 0, backing.height > 0 {
            return backing
        }
        let scale = max(1.0, window?.backingScaleFactor ?? layer?.contentsScale ?? 1.0)
        return CGSize(width: pointsSize.width * scale, height: pointsSize.height * scale)
    }

    // Convenience accessor for the ghostty surface
    private var surface: ghostty_surface_t? {
        terminalSurface?.surface
    }

    private func applySurfaceColorScheme(force: Bool = false) {
        guard let surface else { return }
        let bestMatch = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        let scheme: ghostty_color_scheme_e = bestMatch == .darkAqua
            ? GHOSTTY_COLOR_SCHEME_DARK
            : GHOSTTY_COLOR_SCHEME_LIGHT
        if !force, appliedColorScheme == scheme {
            if GhosttyApp.shared.backgroundLogEnabled {
                let schemeLabel = scheme == GHOSTTY_COLOR_SCHEME_DARK ? "dark" : "light"
                GhosttyApp.shared.logBackground(
                    "surface color scheme tab=\(workspaceId?.uuidString ?? "nil") surface=\(terminalSurface?.id.uuidString ?? "nil") bestMatch=\(bestMatch?.rawValue ?? "nil") scheme=\(schemeLabel) force=\(force) applied=false"
                )
            }
            return
        }
        ghostty_surface_set_color_scheme(surface, scheme)
        appliedColorScheme = scheme
        if GhosttyApp.shared.backgroundLogEnabled {
            let schemeLabel = scheme == GHOSTTY_COLOR_SCHEME_DARK ? "dark" : "light"
            GhosttyApp.shared.logBackground(
                "surface color scheme tab=\(workspaceId?.uuidString ?? "nil") surface=\(terminalSurface?.id.uuidString ?? "nil") bestMatch=\(bestMatch?.rawValue ?? "nil") scheme=\(schemeLabel) force=\(force) applied=true"
            )
        }
    }

    @discardableResult
    private func ensureSurfaceReadyForInput() -> ghostty_surface_t? {
        if let surface = surface {
            return surface
        }
        guard window != nil else { return nil }
        terminalSurface?.attachToView(self)
        updateSurfaceSize(size: bounds.size)
        applySurfaceColorScheme(force: true)
        return surface
    }

    func performBindingAction(_ action: String) -> Bool {
        guard let surface = surface else { return false }
        return action.withCString { cString in
            ghostty_surface_binding_action(surface, cString, UInt(strlen(cString)))
        }
    }

    @discardableResult
    func toggleKeyboardCopyMode() -> Bool {
        guard surface != nil else { return false }
        setKeyboardCopyModeActive(!keyboardCopyModeActive)
        if !keyboardCopyModeActive, let surface {
            _ = ghostty_surface_clear_selection(surface)
        }
        return true
    }

    private func setKeyboardCopyModeActive(_ active: Bool) {
        keyboardCopyModeInputState.reset()
        keyboardCopyModeVisualActive = false
        keyboardCopyModeActive = active
        if active, let surface {
            keyboardCopyModeViewportRow = keyboardCopyModeSelectionAnchor(surface: surface)?.row
            _ = ghostty_surface_clear_selection(surface)
            if keyboardCopyModeViewportRow == nil {
                keyboardCopyModeViewportRow = keyboardCopyModeImeViewportRow(surface: surface)
            }
            // Create a 1-cell selection at the terminal cursor to serve as a
            // visible cursor indicator in copy mode.
            _ = ghostty_surface_select_cursor_cell(surface)
        } else {
            keyboardCopyModeViewportRow = nil
        }
        terminalSurface?.setKeyboardCopyModeActive(active)
    }

    private func performBindingAction(_ action: String, repeatCount: Int) {
        let count = terminalKeyboardCopyModeClampCount(repeatCount)
        for _ in 0 ..< count {
            _ = performBindingAction(action)
        }
    }

    private func currentKeyboardCopyModeViewportRow(surface: ghostty_surface_t) -> Int {
        let rows = max(Int(ghostty_surface_size(surface).rows), 1)
        let fallback = rows - 1
        return max(0, min(rows - 1, keyboardCopyModeViewportRow ?? fallback))
    }

    private func keyboardCopyModeImeViewportRow(surface: ghostty_surface_t) -> Int {
        let rows = max(Int(ghostty_surface_size(surface).rows), 1)
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        return terminalKeyboardCopyModeInitialViewportRow(
            rows: rows,
            imePointY: y,
            imeCellHeight: height
        )
    }

    private func keyboardCopyModeSelectionAnchor(surface: ghostty_surface_t) -> (row: Int, y: Double)? {
        let size = ghostty_surface_size(surface)
        guard size.rows > 0, size.columns > 0 else { return nil }
        guard ghostty_surface_select_cursor_cell(surface) else { return nil }

        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }

        let rows = max(Int(size.rows), 1)
        let cols = max(Int(size.columns), 1)
        let rawRow = Int(text.offset_start) / cols
        let clampedRow = max(0, min(rows - 1, rawRow))
        return (row: clampedRow, y: text.tl_px_y)
    }

    private func refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: ghostty_surface_t) {
        // In visual mode the user owns the selection range; don't disturb it.
        // Outside visual mode we keep a 1-cell cursor selection for visibility,
        // so we still need to refresh the viewport row after scrolling.
        guard !keyboardCopyModeVisualActive else { return }
        guard let anchor = keyboardCopyModeSelectionAnchor(surface: surface) else { return }
        keyboardCopyModeViewportRow = anchor.row
        // Preserve the visible cursor indicator.
        _ = ghostty_surface_select_cursor_cell(surface)
    }

    private func copyCurrentViewportLinesToClipboard(
        surface: ghostty_surface_t,
        startRow: Int,
        lineCount: Int
    ) -> Bool {
        let clampedCount = terminalKeyboardCopyModeClampCount(lineCount)
        let rows = max(Int(ghostty_surface_size(surface).rows), 1)
        let targetRow = max(0, min(rows - 1, startRow))
        let endRow = min(rows - 1, targetRow + clampedCount - 1)
        guard let anchor = keyboardCopyModeSelectionAnchor(surface: surface) else {
            return false
        }
        _ = ghostty_surface_clear_selection(surface)

        var imeX: Double = 0
        var imeY: Double = 0
        var imeWidth: Double = 0
        var imeHeight: Double = 0
        ghostty_surface_ime_point(surface, &imeX, &imeY, &imeWidth, &imeHeight)
        let cellHeight = imeHeight > 0 ? imeHeight : max(bounds.height / Double(rows), 1)
        let yMax = max(bounds.height - 1, 0)

        let startRawY = anchor.y + (Double(targetRow - anchor.row) * cellHeight)
        let endRawY = anchor.y + (Double(endRow - anchor.row) * cellHeight)
        let startY = max(0, min(startRawY, yMax))
        let endY = max(0, min(endRawY, yMax))
        let xMax = max(bounds.width - 1, 0)
        let startX = min(1, xMax)
        let endX = xMax

        let mods = ghostty_input_mods_e(rawValue: GHOSTTY_MODS_NONE.rawValue) ?? GHOSTTY_MODS_NONE
        ghostty_surface_mouse_pos(surface, startX, startY, mods)
        guard ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods) else {
            return false
        }
        defer {
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods)
        }
        ghostty_surface_mouse_pos(surface, endX, endY, mods)
        guard ghostty_surface_has_selection(surface) else { return false }

        return performBindingAction("copy_to_clipboard")
    }

    private func handleKeyboardCopyModeIfNeeded(_ event: NSEvent, surface: ghostty_surface_t) -> Bool {
        guard keyboardCopyModeActive else { return false }

        if terminalKeyboardCopyModeShouldBypassForShortcut(modifierFlags: event.modifierFlags) {
            keyboardCopyModeInputState.reset()
            return false
        }

        // Use the visual-mode flag instead of raw has_selection so that the
        // 1-cell cursor selection doesn't make every motion behave as visual.
        let hasSelection = keyboardCopyModeVisualActive
        let resolution = terminalKeyboardCopyModeResolve(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags,
            hasSelection: hasSelection,
            state: &keyboardCopyModeInputState
        )
        guard case let .perform(action, count) = resolution else {
            return true
        }

        switch action {
        case .exit:
            _ = ghostty_surface_clear_selection(surface)
            setKeyboardCopyModeActive(false)
        case .startSelection:
            keyboardCopyModeVisualActive = true
        case .clearSelection:
            keyboardCopyModeVisualActive = false
            _ = ghostty_surface_clear_selection(surface)
            // Re-create 1-cell cursor at terminal cursor position.
            _ = ghostty_surface_select_cursor_cell(surface)
        case .copyAndExit:
            _ = performBindingAction("copy_to_clipboard")
            _ = ghostty_surface_clear_selection(surface)
            setKeyboardCopyModeActive(false)
        case .copyLineAndExit:
            let startRow = currentKeyboardCopyModeViewportRow(surface: surface)
            _ = copyCurrentViewportLinesToClipboard(
                surface: surface,
                startRow: startRow,
                lineCount: count
            )
            _ = ghostty_surface_clear_selection(surface)
            setKeyboardCopyModeActive(false)
        case let .scrollLines(delta):
            _ = performBindingAction("scroll_page_lines:\(delta * count)")
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case let .scrollPage(delta):
            performBindingAction(delta > 0 ? "scroll_page_down" : "scroll_page_up", repeatCount: count)
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case let .scrollHalfPage(delta):
            let fraction = delta > 0 ? 0.5 : -0.5
            performBindingAction("scroll_page_fractional:\(fraction)", repeatCount: count)
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case .scrollToTop:
            keyboardCopyModeViewportRow = 0
            _ = performBindingAction("scroll_to_top")
        case .scrollToBottom:
            keyboardCopyModeViewportRow = max(Int(ghostty_surface_size(surface).rows) - 1, 0)
            _ = performBindingAction("scroll_to_bottom")
        case let .jumpToPrompt(delta):
            _ = performBindingAction("jump_to_prompt:\(delta * count)")
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case .startSearch:
            _ = performBindingAction("start_search")
        case .searchNext:
            performBindingAction("navigate_search:next", repeatCount: count)
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case .searchPrevious:
            performBindingAction("navigate_search:previous", repeatCount: count)
            refreshKeyboardCopyModeViewportRowFromVisibleAnchor(surface: surface)
        case let .adjustSelection(direction):
            performBindingAction("adjust_selection:\(direction.rawValue)", repeatCount: count)
        }
        return true
    }

    // MARK: - Input Handling

    @IBAction func copy(_ sender: Any?) {
        _ = performBindingAction("copy_to_clipboard")
    }

    // MARK: - Clipboard paste

    @IBAction func paste(_ sender: Any?) {
        _ = performBindingAction("paste_from_clipboard")
    }

    /// Pastes clipboard text as plain text, stripping any rich formatting.
    @IBAction func pasteAsPlainText(_ sender: Any?) {
        _ = performBindingAction("paste_from_clipboard")
    }

    /// Validates whether edit menu items (copy, paste, split) should be enabled.
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            guard let surface = surface else { return false }
            return ghostty_surface_has_selection(surface)
        case #selector(paste(_:)):
            return GhosttyPasteboardHelper.hasString(for: GHOSTTY_CLIPBOARD_STANDARD)
        case #selector(pasteAsPlainText(_:)):
            return GhosttyPasteboardHelper.hasString(for: GHOSTTY_CLIPBOARD_STANDARD)
        case #selector(splitHorizontally(_:)), #selector(splitVertically(_:)):
            return canSplitCurrentSurface()
        default:
            return true
        }
    }

    // MARK: - Accessibility

    /// Expose the terminal surface as an editable accessibility element.
    /// Voice input tools frequently target AX text areas for text insertion.
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .textArea
    }

    override func accessibilityHelp() -> String? {
        "Terminal content area"
    }

    override func accessibilityValue() -> Any? {
        // We don't keep a full terminal text snapshot in this layer.
        // Expose selected text when available; otherwise provide an empty value
        // so AX clients still treat this as an editable text area.
        accessibilitySelectedText() ?? ""
    }

    override func setAccessibilityValue(_ value: Any?) {
        let content: String
        switch value {
        case let v as NSAttributedString:
            content = v.string
        case let v as String:
            content = v
        default:
            return
        }

        guard !content.isEmpty else { return }

#if DEBUG
        dlog("ime.ax.setValue len=\(content.count)")
#endif

        // An accessibility client typing into the terminal is a programmatic
        // writer: it waits behind an in-flight input transaction and leaves a
        // draft for the mailbox push.
        let inject = { [weak self] in
            guard let self else { return }
            let write = { [weak self] in
                guard let self else { return }
                self.insertText(content, replacementRange: NSRange(location: NSNotFound, length: 0))
                self.terminalSurface?.lastOperatorKeyAt = Date()
            }
            if let terminalSurface = self.terminalSurface {
                terminalSurface.writeOrDefer(write)
            } else {
                write()
            }
        }
        if Thread.isMainThread {
            inject()
        } else {
            DispatchQueue.main.async(execute: inject)
        }
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        selectedRange()
    }

    override func accessibilitySelectedText() -> String? {
        guard let snapshot = readSelectionSnapshot() else { return nil }
        return snapshot.string.isEmpty ? nil : snapshot.string
    }

    private func readSelectionSnapshot() -> SelectionSnapshot? {
        guard let surface else { return nil }

        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }

        let selected: String
        if let ptr = text.text, text.text_len > 0 {
            let selectedData = Data(bytes: ptr, count: Int(text.text_len))
            selected = String(decoding: selectedData, as: UTF8.self)
        } else {
            selected = ""
        }

        return SelectionSnapshot(
            range: NSRange(location: Int(text.offset_start), length: Int(text.offset_len)),
            string: selected,
            topLeft: CGPoint(x: text.tl_px_x, y: text.tl_px_y)
        )
    }

    private func visibleDocumentRectInScreenCoordinates() -> NSRect {
        let localRect = visibleRect
        let windowRect = convert(localRect, to: nil)
        guard let window else { return windowRect }
        return window.convertToScreen(windowRect)
    }

    private func invalidateTextInputCoordinates(selectionChanged: Bool = false) {
        guard let inputContext else { return }
        inputContext.invalidateCharacterCoordinates()
        guard selectionChanged else { return }

        // `textInputClientDidUpdateSelection` is absent from the Xcode 16.2 AppKit SDK
        // used by the macOS 14 compatibility lane, so call it dynamically when present.
        let updateSelectionSelector = NSSelectorFromString("textInputClientDidUpdateSelection")
        guard inputContext.responds(to: updateSelectionSelector) else { return }
        _ = inputContext.perform(updateSelectionSelector)
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        var shouldApplySurfaceFocus = false
        if result {
            // If we become first responder before the ghostty surface exists (e.g. during
            // split/tab creation while the surface is still being created), record the desired focus.
            desiredFocus = true
            // Re-snapshot modifier state from the global accessor on focus gain
            // so the next flagsChanged diff is against ground truth, not the
            // stale snapshot from before focus loss. Closes a stuck-modifier
            // window where Option held during focus transitions could
            // misclassify the subsequent press/release.
            lastModifierFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // During programmatic splits, SwiftUI reparents the old NSView which triggers
            // becomeFirstResponder. Suppress onFocus + ghostty_surface_set_focus to prevent
            // the old view from stealing focus and creating model/surface divergence.
            if suppressingReparentFocus {
#if DEBUG
                dlog("focus.firstResponder SUPPRESSED (reparent) surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
#endif
                return result
            }

            // Always notify the host app that this pane became the first responder so bonsplit
            // focus/selection can converge. Previously this was gated on `surface != nil`, which
            // allowed a mismatch where AppKit focus moved but the UI focus indicator (bonsplit)
            // stayed behind.
            let hiddenInHierarchy = isHiddenOrHasHiddenAncestor
            if isVisibleInUI && hasUsableFocusGeometry && !hiddenInHierarchy {
                shouldApplySurfaceFocus = true
                onFocus?()
            } else if isVisibleInUI && (!hasUsableFocusGeometry || hiddenInHierarchy) {
#if DEBUG
                dlog(
                    "focus.firstResponder SUPPRESSED (hidden_or_tiny) surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                    "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) hidden=\(hiddenInHierarchy ? 1 : 0)"
                )
#endif
            }
        }
        if result, shouldApplySurfaceFocus, let surface = ensureSurfaceReadyForInput() {
            let now = CACurrentMediaTime()
            let deltaMs = (now - lastScrollEventTime) * 1000
            Self.focusLog("becomeFirstResponder: surface=\(terminalSurface?.id.uuidString ?? "nil") deltaSinceScrollMs=\(String(format: "%.2f", deltaMs))")
#if DEBUG
            dlog("focus.firstResponder surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
            if let terminalSurface {
                AppDelegate.shared?.recordJumpUnreadFocusIfExpected(
                    workspaceId: terminalSurface.workspaceId,
                    surfaceId: terminalSurface.id
                )
            }
#endif
            if let terminalSurface {
                NotificationCenter.default.post(
                    name: .ghosttyDidBecomeFirstResponderSurface,
                    object: nil,
                    userInfo: [
                        GhosttyNotificationKey.workspaceId: terminalSurface.workspaceId,
                        GhosttyNotificationKey.surfaceId: terminalSurface.id,
                    ]
                )
            }
            ghostty_surface_set_focus(surface, true)

            // Ghostty only restarts its vsync display link on display-id changes while focused.
            // During rapid split close / SwiftUI reparenting, the view can reattach to a window
            // and get its display id set *before* it becomes first responder; in that case, the
            // renderer can remain stuck until some later screen/focus transition. Reassert the
            // display id now that we're focused to ensure the renderer is running.
            if let displayID = window?.screen?.displayID {
                terminalSurface?.applyDisplayID(displayID, force: true)
            }
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            cancelPendingPanelLinkOpen() // C11H-427: focus went elsewhere
            desiredFocus = false
            // Drop the modifier snapshot so we don't diff a future flagsChanged
            // against stale state. While focus lives elsewhere, modifier
            // transitions go to another responder; the next event we see should
            // be treated as a fresh PRESS against an empty baseline (or the
            // baseline re-established in becomeFirstResponder below).
            lastModifierFlags = []
        }
        if result, let surface = surface {
            let now = CACurrentMediaTime()
            let deltaMs = (now - lastScrollEventTime) * 1000
            Self.focusLog("resignFirstResponder: surface=\(terminalSurface?.id.uuidString ?? "nil") deltaSinceScrollMs=\(String(format: "%.2f", deltaMs))")
            ghostty_surface_set_focus(surface, false)
        }
        return result
    }

    // For NSTextInputClient - accumulates text during key events
    private var keyTextAccumulator: [String]? = nil
    private var markedText = NSMutableAttributedString()
    private var lastPerformKeyEvent: TimeInterval?
    // Snapshot of modifier flags from the most recent flagsChanged event so we
    // can compute press/release deltas. AppKit fires flagsChanged on every
    // modifier transition without telling us whether the bit was set or
    // cleared; diffing against this snapshot is how we know which to send.
    // OptionSet operations on NSEvent.ModifierFlags are allocation-free, so
    // updating and diffing this snapshot stays cheap on the typing-latency
    // hot path.
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private struct SelectionSnapshot {
        let range: NSRange
        let string: String
        let topLeft: CGPoint
    }

#if DEBUG
    // Test-only accessors for keyTextAccumulator to verify CJK IME composition behavior.
    func setKeyTextAccumulatorForTesting(_ value: [String]?) {
        keyTextAccumulator = value
    }
    var keyTextAccumulatorForTesting: [String]? {
        keyTextAccumulator
    }
    func shouldSuppressShiftSpaceFallbackTextForTesting(event: NSEvent, markedTextBefore: Bool) -> Bool {
        shouldSuppressShiftSpaceFallbackText(event: event, markedTextBefore: markedTextBefore)
    }

    // Test-only IME point override so firstRect behavior can be regression tested.
    private var imePointOverrideForTesting: (x: Double, y: Double, width: Double, height: Double)?

    func setIMEPointForTesting(x: Double, y: Double, width: Double, height: Double) {
        imePointOverrideForTesting = (x, y, width, height)
    }

    func clearIMEPointForTesting() {
        imePointOverrideForTesting = nil
    }
#endif

#if DEBUG
    private func recordKeyLatency(path: String, event: NSEvent) {
        guard Self.keyLatencyProbeEnabled else { return }
        CmuxTypingTiming.logEventDelay(path: path, event: event)
    }
#endif

    // Prevents NSBeep for unimplemented actions from interpretKeyEvents
    override func doCommand(by selector: Selector) {
        // Intentionally empty - prevents system beep on unhandled key commands
    }

    /// Some third-party voice input apps inject committed text by sending the
    /// responder-chain `insertText:` action (single-argument form).
    /// Route that into our NSTextInputClient path so text lands in the terminal.
    override func insertText(_ insertString: Any) {
        insertText(insertString, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "terminal.performKeyEquivalent",
                startedAt: typingTimingStart,
                event: event
            )
        }
#endif
        guard event.type == .keyDown else { return false }
        guard let fr = window?.firstResponder as? NSView,
              fr === self || fr.isDescendant(of: self) else { return false }
        guard let surface = ensureSurfaceReadyForInput() else { return false }

        // If the IME is composing (marked text present) and the key has no Cmd
        // modifier, don't intercept — let it flow through to keyDown so the input
        // method can process it normally. Cmd-based shortcuts should still work
        // during composition since Cmd is never part of IME input sequences.
        if hasMarkedText(), !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
            return false
        }

#if DEBUG
        recordKeyLatency(path: "performKeyEquivalent", event: event)
#endif

#if DEBUG
        cmuxWriteChildExitProbe(
            [
                "probePerformCharsHex": cmuxScalarHex(event.characters),
                "probePerformCharsIgnoringHex": cmuxScalarHex(event.charactersIgnoringModifiers),
                "probePerformKeyCode": String(event.keyCode),
                "probePerformModsRaw": String(event.modifierFlags.rawValue),
                "probePerformSurfaceId": terminalSurface?.id.uuidString ?? "",
            ],
            increments: ["probePerformKeyEquivalentCount": 1]
        )
#endif

        // Check if this event matches a Ghostty keybinding.
        let bindingFlags: ghostty_binding_flags_e? = {
            var keyEvent = ghosttyKeyEvent(for: event, surface: surface)
            let text = textForKeyEvent(event).flatMap { shouldSendText($0) ? $0 : nil } ?? ""
            var flags = ghostty_binding_flags_e(0)
            let isBinding = text.withCString { ptr in
                keyEvent.text = ptr
                return ghostty_surface_key_is_binding(surface, keyEvent, &flags)
            }
            return isBinding ? flags : nil
        }()

        if let bindingFlags {
            let isConsumed = (bindingFlags.rawValue & GHOSTTY_BINDING_FLAGS_CONSUMED.rawValue) != 0
            let isAll = (bindingFlags.rawValue & GHOSTTY_BINDING_FLAGS_ALL.rawValue) != 0
            let isPerformable = (bindingFlags.rawValue & GHOSTTY_BINDING_FLAGS_PERFORMABLE.rawValue) != 0

            // If the binding is consumed and not meant for the menu, allow menu first.
            if isConsumed && !isAll && !isPerformable && keySequence.isEmpty && keyTables.isEmpty {
                if let menu = NSApp.mainMenu, menu.performKeyEquivalent(with: event) {
                    return true
                }
            }

            keyDown(with: event)
            return true
        }

        let equivalent: String
        switch event.charactersIgnoringModifiers {
        case "\r":
            // Pass Ctrl+Return through verbatim (prevent context menu equivalent).
            guard event.modifierFlags.contains(.control) else { return false }
            equivalent = "\r"

        case "/":
            // Treat Ctrl+/ as Ctrl+_ to avoid the system beep.
            guard event.modifierFlags.contains(.control),
                  event.modifierFlags.isDisjoint(with: [.shift, .command, .option]) else {
                return false
            }
            equivalent = "_"

        default:
            // Ignore synthetic events.
            if event.timestamp == 0 {
                return false
            }

            // Match AppKit key-equivalent routing for menu-style shortcuts (Command-modified).
            // Control-only terminal input (e.g. Ctrl+D) should not participate in redispatch;
            // it must flow through the normal keyDown path exactly once.
            if !event.modifierFlags.contains(.command) {
                lastPerformKeyEvent = nil
                return false
            }

            if let lastPerformKeyEvent {
                self.lastPerformKeyEvent = nil
                if lastPerformKeyEvent == event.timestamp {
                    equivalent = event.characters ?? ""
                    break
                }
            }

            lastPerformKeyEvent = event.timestamp
            return false
        }

        let finalEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: equivalent,
            charactersIgnoringModifiers: equivalent,
            isARepeat: event.isARepeat,
            keyCode: event.keyCode
        )

        if let finalEvent {
            keyDown(with: finalEvent)
            return true
        }

        return false
    }

    override func keyDown(with event: NSEvent) {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        let phaseTotalStart = ProcessInfo.processInfo.systemUptime
        var ensureSurfaceMs: Double = 0
        var dismissNotificationMs: Double = 0
        var keyboardCopyModeMs: Double = 0
        var interpretMs: Double = 0
        var syncPreeditMs: Double = 0
        var ghosttySendMs: Double = 0
        var refreshMs: Double = 0
        defer {
            let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
            CmuxTypingTiming.logBreakdown(
                path: "terminal.keyDown.phase",
                totalMs: totalMs,
                event: event,
                thresholdMs: 1.0,
                parts: [
                    ("ensureSurfaceMs", ensureSurfaceMs),
                    ("dismissNotificationMs", dismissNotificationMs),
                    ("keyboardCopyModeMs", keyboardCopyModeMs),
                    ("interpretMs", interpretMs),
                    ("syncPreeditMs", syncPreeditMs),
                    ("ghosttySendMs", ghosttySendMs),
                    ("refreshMs", refreshMs),
                ],
                extra: "marked=\(hasMarkedText() ? 1 : 0)"
            )
            CmuxTypingTiming.logDuration(path: "terminal.keyDown", startedAt: typingTimingStart, event: event)
        }
        let ensureSurfaceStart = ProcessInfo.processInfo.systemUptime
#endif
        guard let surface = ensureSurfaceReadyForInput() else {
#if DEBUG
            ensureSurfaceMs = (ProcessInfo.processInfo.systemUptime - ensureSurfaceStart) * 1000.0
#endif
            super.keyDown(with: event)
            return
        }
#if DEBUG
        ensureSurfaceMs = (ProcessInfo.processInfo.systemUptime - ensureSurfaceStart) * 1000.0
#endif
        if let terminalSurface {
            // Tab sheet "touched" clock: a plain Date store (~20 ns), nothing
            // published. Synthesized keys (socket `send`) are not the operator.
            // One timestamp for the whole event: the mailbox draft guard
            // compares this key's time against the submit edge it may start.
            let keyAt = Date()
            if !isSynthesizingKey {
                terminalSurface.lastOperatorInputAt = keyAt
                terminalSurface.lastOperatorKeyAt = keyAt
            }
#if DEBUG
            let dismissNotificationStart = ProcessInfo.processInfo.systemUptime
#endif
            AppDelegate.shared?.workspaceManager?.dismissNotificationOnDirectInteraction(
                workspaceId: terminalSurface.workspaceId,
                surfaceId: terminalSurface.id
            )
            // The feed-answer Return carries its own answer-bearing lower after
            // native handoff. Consume only that one synthesized key; ordinary
            // and operator input keep the existing per-key behavior.
            let suppressFlagLower = isSynthesizingKey && suppressNextSyntheticFlagLower
            if suppressFlagLower { suppressNextSyntheticFlagLower = false }
            if !suppressFlagLower {
                _ = try? PanelAttentionService.shared.lowerIfFlagged(
                    workspaceId: terminalSurface.workspaceId,
                    surfaceId: terminalSurface.id,
                    by: .operator
                )
            }
            let submitFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !event.isARepeat,
               (event.keyCode == 36 || event.keyCode == 76),
               !submitFlags.contains(.command),
               !hasMarkedText() {
                // The composer is read before the Return, for an agent at its
                // prompt only (C11-774) or, on another machine, a Codex whose
                // next turn may start (C11H-123).
                if let workspace = AppDelegate.shared?.workspaceContainingPanel(
                    panelId: terminalSurface.id,
                    preferredWorkspaceId: terminalSurface.workspaceId
                )?.workspace {
                    if terminalSurface.hcRemoteTarget != nil {
                        workspace.noteRemoteCodexReturnKey(surfaceId: terminalSurface.id, at: keyAt)
                    } else {
                        workspace.noteOperatorReturnKey(surfaceId: terminalSurface.id, at: keyAt,
                                                        newline: !submitFlags.isDisjoint(with: [.shift, .option]))
                    }
                }
                PanelLivenessDeriver.onAgentLifecycleChanged(
                    surfaceId: terminalSurface.id,
                    workspaceId: terminalSurface.workspaceId,
                    activity: .working,
                    source: .submit,
                    at: keyAt
                )
            }
            if event.keyCode == 53, !event.isARepeat, !hasMarkedText() {
                AppDelegate.shared?.workspaceContainingPanel(
                    panelId: terminalSurface.id,
                    preferredWorkspaceId: terminalSurface.workspaceId
                )?.workspace.noteClaudeEscape(surfaceId: terminalSurface.id, at: keyAt)
            }
#if DEBUG
            dismissNotificationMs = (ProcessInfo.processInfo.systemUptime - dismissNotificationStart) * 1000.0
#endif
        }
        if event.keyCode != 53 {
            endFindEscapeSuppression()
        }
        if shouldConsumeSuppressedFindEscape(event) {
            return
        }
#if DEBUG
        let keyboardCopyModeStart = ProcessInfo.processInfo.systemUptime
#endif
        if handleKeyboardCopyModeIfNeeded(event, surface: surface) {
#if DEBUG
            keyboardCopyModeMs = (ProcessInfo.processInfo.systemUptime - keyboardCopyModeStart) * 1000.0
#endif
            keyboardCopyModeConsumedKeyUps.insert(event.keyCode)
            return
        }
#if DEBUG
        keyboardCopyModeMs = (ProcessInfo.processInfo.systemUptime - keyboardCopyModeStart) * 1000.0
#endif
#if DEBUG
        recordKeyLatency(path: "keyDown", event: event)
#endif

#if DEBUG
        cmuxWriteChildExitProbe(
            [
                "probeKeyDownCharsHex": cmuxScalarHex(event.characters),
                "probeKeyDownCharsIgnoringHex": cmuxScalarHex(event.charactersIgnoringModifiers),
                "probeKeyDownKeyCode": String(event.keyCode),
                "probeKeyDownModsRaw": String(event.modifierFlags.rawValue),
                "probeKeyDownSurfaceId": terminalSurface?.id.uuidString ?? "",
            ],
            increments: ["probeKeyDownCount": 1]
        )
#endif

        // Fast path for control-modified terminal input (for example Ctrl+D).
        //
        // These keys are terminal control input, not text composition, so we bypass
        // AppKit text interpretation and send a single deterministic Ghostty key event.
        // This avoids intermittent drops after rapid split close/reparent transitions.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.control) && !flags.contains(.command) && !flags.contains(.option) && !hasMarkedText() {
            ghostty_surface_set_focus(surface, true)
            var keyEvent = ghostty_input_key_s()
            keyEvent.action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
            keyEvent.keycode = UInt32(event.keyCode)
            keyEvent.mods = modsFromEvent(event)
            keyEvent.consumed_mods = GHOSTTY_MODS_NONE
            keyEvent.composing = false
            keyEvent.unshifted_codepoint = unshiftedCodepointFromEvent(event)

            let text = (event.charactersIgnoringModifiers ?? event.characters ?? "")
            let handled: Bool
            if text.isEmpty {
                keyEvent.text = nil
                #if DEBUG
                let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                handled = sendTimedGhosttyKey(
                    surface,
                    keyEvent,
                    path: "terminal.keyDown.ctrlGhosttySend",
                    event: event
                )
                ghosttySendMs = (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                #else
                handled = ghostty_surface_key(surface, keyEvent)
                #endif
            } else {
                #if DEBUG
                let sendTimingStart = CmuxTypingTiming.start()
                let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                #endif
                handled = text.withCString { ptr in
                    keyEvent.text = ptr
                    return ghostty_surface_key(surface, keyEvent)
                }
                #if DEBUG
                ghosttySendMs = (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                CmuxTypingTiming.logDuration(
                    path: "terminal.keyDown.ctrlGhosttySend",
                    startedAt: sendTimingStart,
                    event: event,
                    extra: "handled=\(handled ? 1 : 0)"
                )
                #endif
            }
#if DEBUG
            dlog(
                "key.ctrl path=ghostty surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "handled=\(handled ? 1 : 0) keyCode=\(event.keyCode) chars=\(cmuxScalarHex(event.characters)) " +
                "ign=\(cmuxScalarHex(event.charactersIgnoringModifiers)) mods=\(event.modifierFlags.rawValue)"
            )
#endif
            // If Ghostty handled the key (action/encoding), we're done.
            // If not (e.g. `ignore` keybind), fall through to interpretKeyEvents
            // so the IME gets a chance to process this event.
            if handled { return }
        }

        // Fast path for Option+Delete (alt+backspace).
        //
        // AppKit's interpretKeyEvents would translate Option+Delete to a
        // deleteWordBackward: action selector or to insertText with a
        // pre-deleted string, both of which strip the alt prefix Ghostty
        // needs to encode the backward-kill-word escape sequence
        // (ESC DEL = \x1b\x7f) that lazygit, vim, fish, zsh, Claude Code,
        // and Codex all expect for word-deletion in TUI input fields.
        //
        // Mirrors the Ctrl fast path above. See cmux#1153 (@sldx report,
        // @judekim0507 diagnosis, @pandec PR #2246 root-cause).
        if event.keyCode == 51, // kVK_ANSI_Delete (Backspace)
           flags.contains(.option),
           !flags.contains(.command),
           !flags.contains(.control),
           !hasMarkedText() {
            ghostty_surface_set_focus(surface, true)
            var keyEvent = ghostty_input_key_s()
            keyEvent.action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
            keyEvent.keycode = UInt32(event.keyCode)
            keyEvent.mods = modsFromEvent(event)
            // consumed_mods intentionally NONE: Delete has no glyph form, so
            // macos-option-as-alt doesn't apply. Copying this pattern to a
            // glyph keycode would silently break option-as-alt; route those
            // through ghostty_surface_key_translation_mods instead.
            keyEvent.consumed_mods = GHOSTTY_MODS_NONE
            keyEvent.composing = false
            keyEvent.unshifted_codepoint = unshiftedCodepointFromEvent(event)
            keyEvent.text = nil
            if ghostty_surface_key(surface, keyEvent) { return }
        }

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS

        // Translate mods to respect Ghostty config (e.g., macos-option-as-alt)
        let translationModsGhostty = ghostty_surface_key_translation_mods(surface, modsFromEvent(event))
        var translationMods = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            let hasFlag: Bool
            switch flag {
            case .shift:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_SHIFT.rawValue) != 0
            case .control:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_CTRL.rawValue) != 0
            case .option:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_ALT.rawValue) != 0
            case .command:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_SUPER.rawValue) != 0
            default:
                hasFlag = translationMods.contains(flag)
            }
            if hasFlag {
                translationMods.insert(flag)
            } else {
                translationMods.remove(flag)
            }
        }

        let translationEvent: NSEvent
        if translationMods == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: translationMods,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            ) ?? event
        }

        // Set up text accumulator for interpretKeyEvents
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }

        // Track whether we had marked text (IME preedit) before this event,
        // so we can detect when composition ends.
        let markedTextBefore = markedText.length > 0

        // Capture the keyboard layout ID before interpretation so we can
        // detect if an IME changed it (e.g. toggling input methods).
        // We only check when not already in a preedit state.
        let keyboardIdBefore: String? = if (!markedTextBefore) {
            KeyboardLayout.id
        } else {
            nil
        }

        // Let the input system handle the event (for IME, dead keys, etc.)
#if DEBUG
        let interpretTimingStart = CmuxTypingTiming.start()
        let interpretPhaseStart = ProcessInfo.processInfo.systemUptime
#endif
        interpretKeyEvents([translationEvent])
#if DEBUG
        interpretMs = (ProcessInfo.processInfo.systemUptime - interpretPhaseStart) * 1000.0
        CmuxTypingTiming.logDuration(
            path: "terminal.keyDown.interpretKeyEvents",
            startedAt: interpretTimingStart,
            event: event
        )
#endif

        // If the keyboard layout changed, an input method grabbed the event.
        // Sync preedit and return without sending the key to Ghostty.
        if !markedTextBefore, let kbBefore = keyboardIdBefore, kbBefore != KeyboardLayout.id {
#if DEBUG
            let syncPreeditStart = ProcessInfo.processInfo.systemUptime
#endif
            syncPreedit(clearIfNeeded: markedTextBefore)
#if DEBUG
            syncPreeditMs = (ProcessInfo.processInfo.systemUptime - syncPreeditStart) * 1000.0
#endif
            return
        }

        // Sync the preedit state with Ghostty so it can render the IME
        // composition overlay (e.g. for Korean, Japanese, Chinese input).
#if DEBUG
        let syncPreeditStart = ProcessInfo.processInfo.systemUptime
#endif
        syncPreedit(clearIfNeeded: markedTextBefore)
#if DEBUG
        syncPreeditMs = (ProcessInfo.processInfo.systemUptime - syncPreeditStart) * 1000.0
#endif

        // Build the key event
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = action
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.mods = modsFromEvent(event)
        // Control and Command never contribute to text translation
        keyEvent.consumed_mods = consumedModsFromFlags(translationMods)
        keyEvent.unshifted_codepoint = unshiftedCodepointFromEvent(event)

        // We're composing if we have preedit (the obvious case). But we're also
        // composing if we don't have preedit and we had marked text before,
        // because this input probably just reset the preedit state. It shouldn't
        // be encoded. Example: Japanese begin composing, then press backspace.
        // This should only cancel the composing state but not actually delete
        // the prior input characters (prior to the composing).
        keyEvent.composing = markedText.length > 0 || markedTextBefore

        // Use accumulated text from insertText (for IME), or compute text for key
        let accumulatedText = keyTextAccumulator ?? []
        var shouldRefreshAfterTextInput = false
        if !accumulatedText.isEmpty {
            // Accumulated text comes from insertText (IME composition result).
            // These never have "composing" set to true because these are the
            // result of a composition.
            keyEvent.composing = false
            for text in accumulatedText {
                if shouldSendText(text) {
                    shouldRefreshAfterTextInput = true
#if DEBUG
                    let sendTimingStart = CmuxTypingTiming.start()
                    let ghosttySendStart = ProcessInfo.processInfo.systemUptime
#endif
                    text.withCString { ptr in
                        keyEvent.text = ptr
                        _ = ghostty_surface_key(surface, keyEvent)
                    }
#if DEBUG
                    ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                    CmuxTypingTiming.logDuration(
                        path: "terminal.keyDown.accumulatedGhosttySend",
                        startedAt: sendTimingStart,
                        event: event,
                        extra: "textBytes=\(text.utf8.count)"
                    )
#endif
                } else {
                    keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                    keyEvent.text = nil
                    #if DEBUG
                    let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                    _ = sendTimedGhosttyKey(
                        surface,
                        keyEvent,
                        path: "terminal.keyDown.accumulatedGhosttySend",
                        event: event
                    )
                    ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                    #else
                    _ = sendGhosttyKey(surface, keyEvent)
                    #endif
                }
            }

            if shouldSendCommittedIMEConfirmKey(
                event: translationEvent,
                markedTextBefore: markedTextBefore
            ) {
                keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                keyEvent.text = nil
#if DEBUG
                let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                _ = sendTimedGhosttyKey(
                    surface,
                    keyEvent,
                    path: "terminal.keyDown.accumulatedConfirmGhosttySend",
                    event: event
                )
                ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
#else
                _ = ghostty_surface_key(surface, keyEvent)
#endif
            }
        } else {
            // Get the appropriate text for this key event
            // For control characters, this returns the unmodified character
            // so Ghostty's KeyEncoder can handle ctrl encoding
            let suppressShiftSpaceFallbackText =
                shouldSuppressShiftSpaceFallbackText(
                    event: translationEvent,
                    markedTextBefore: markedTextBefore
                )
            if let text = textForKeyEvent(translationEvent) {
                if shouldSendText(text), !suppressShiftSpaceFallbackText {
                    shouldRefreshAfterTextInput = true
#if DEBUG
                    let sendTimingStart = CmuxTypingTiming.start()
                    let ghosttySendStart = ProcessInfo.processInfo.systemUptime
#endif
                    text.withCString { ptr in
                        keyEvent.text = ptr
                        _ = ghostty_surface_key(surface, keyEvent)
                    }
#if DEBUG
                    ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                    CmuxTypingTiming.logDuration(
                        path: "terminal.keyDown.ghosttySend",
                        startedAt: sendTimingStart,
                        event: event,
                        extra: "textBytes=\(text.utf8.count)"
                    )
#endif
                } else {
                    keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                    keyEvent.text = nil
                    #if DEBUG
                    let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                    _ = sendTimedGhosttyKey(
                        surface,
                        keyEvent,
                        path: "terminal.keyDown.ghosttySend",
                        event: event
                    )
                    ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                    #else
                    _ = sendGhosttyKey(surface, keyEvent)
                    #endif
                }
            } else {
                keyEvent.consumed_mods = GHOSTTY_MODS_NONE
                keyEvent.text = nil
                #if DEBUG
                let ghosttySendStart = ProcessInfo.processInfo.systemUptime
                _ = sendTimedGhosttyKey(
                    surface,
                    keyEvent,
                    path: "terminal.keyDown.ghosttySend",
                    event: event
                )
                ghosttySendMs += (ProcessInfo.processInfo.systemUptime - ghosttySendStart) * 1000.0
                #else
                _ = sendGhosttyKey(surface, keyEvent)
                #endif
            }
        }

        if shouldRefreshAfterTextInput {
#if DEBUG
            let refreshStart = ProcessInfo.processInfo.systemUptime
#endif
            terminalSurface?.forceRefresh(reason: "keyDown.textInput")
#if DEBUG
            refreshMs = (ProcessInfo.processInfo.systemUptime - refreshStart) * 1000.0
#endif
        }

        // Record only after local consumers (copy mode and AppKit/IME routing)
        // have declined the event and the terminal key path has completed.
        // In particular, copy-mode Return must not consume the ask's one-submit gate.
        if let terminalSurface,
           AgentRoster.isPotentialSubmitKey(event.keyCode),
           !markedTextBefore, markedText.length == 0 {
            let submitFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            JournalCoordinator.shared.noteOperatorSubmit(
                panelID: terminalSurface.id,
                keyCode: event.keyCode,
                modifierRaw: submitFlags.rawValue,
                isRepeat: event.isARepeat,
                synthesizing: isSynthesizingKey,
                hasMarkedText: false
            )
        }

        // Rendering is driven by Ghostty's wakeups/renderer.
    }

    @discardableResult
    private func sendGhosttyKey(_ surface: ghostty_surface_t, _ keyEvent: ghostty_input_key_s) -> Bool {
#if DEBUG
        Self.debugGhosttySurfaceKeyEventObserver?(keyEvent)
#endif
        let handled = ghostty_surface_key(surface, keyEvent)
        if isSynthesizingKey,
           let expected = handoffCaptureExpectedSurface,
           expected == surface,
           handoffCaptureObserved == nil {
            handoffCaptureObserved = (surface, handled)
        }
        return handled
    }

#if DEBUG
    @discardableResult
    private func sendTimedGhosttyKey(
        _ surface: ghostty_surface_t,
        _ keyEvent: ghostty_input_key_s,
        path: String,
        event: NSEvent? = nil,
        extra: String? = nil
    ) -> Bool {
        let timingStart = CmuxTypingTiming.start()
        let handled = sendGhosttyKey(surface, keyEvent)
        let baseExtra = "handled=\(handled ? 1 : 0)"
        let mergedExtra: String
        if let extra, !extra.isEmpty {
            mergedExtra = "\(baseExtra) \(extra)"
        } else {
            mergedExtra = baseExtra
        }
        CmuxTypingTiming.logDuration(path: path, startedAt: timingStart, event: event, extra: mergedExtra)
        return handled
    }
#endif

    override func keyUp(with event: NSEvent) {
        guard let surface = ensureSurfaceReadyForInput() else {
            super.keyUp(with: event)
            return
        }
        if event.keyCode != 53 {
            endFindEscapeSuppression()
        }
        if shouldConsumeSuppressedFindEscape(event) {
            endFindEscapeSuppression()
            return
        }
        if event.keyCode == 53 {
            endFindEscapeSuppression()
        }

        if keyboardCopyModeConsumedKeyUps.remove(event.keyCode) != nil {
            return
        }

        // Build release events from the same translation path as keyDown so
        // consumers that depend on precise key identity (for example Space
        // hold/release flows) receive consistent metadata.
        var keyEvent = ghosttyKeyEvent(for: event, surface: surface)
        keyEvent.action = GHOSTTY_ACTION_RELEASE
        keyEvent.text = nil
        keyEvent.composing = false
        _ = sendGhosttyKey(surface, keyEvent)
    }

    override func flagsChanged(with event: NSEvent) {
        guard let surface = surface else {
            super.flagsChanged(with: event)
            return
        }

        // AppKit's flagsChanged fires on every modifier transition without
        // telling us whether the bit was set or cleared. Without a press/
        // release distinction Ghostty's input state always thinks modifiers
        // are held: that breaks alt+backspace word-delete in TUI apps after
        // Option releases (cmux#1153) and breaks IME composition flows where
        // Shift/Cmd are tapped during preedit (cmux#2949).
        //
        // Diff against the previous snapshot (allocation-free OptionSet
        // operations) and emit the appropriate action. New bits = PRESS,
        // cleared bits = RELEASE. When the aggregate diff is empty (e.g.
        // holding left Option, then pressing and releasing right Option --
        // the .option bit stays set both times), disambiguate via the
        // side-specific NX device mask in the raw modifier flags. Mirrors
        // Ghostty's upstream AppKit handler.
        let newFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let oldFlags = lastModifierFlags
        lastModifierFlags = newFlags
        // Ghostty clears its own link hover only while it is not reporting the
        // mouse (C11H-325): Cmd let go, or Option or Control added, clears
        // the preview. One stored check, no lookup.
        if newFlags.intersection([.command, .control, .option]) != .command, panelLinkPreview.isShowing {
            panelLinkPreview.clear()
            capturedPanelLinkHover = nil
        }

        var keyEvent = ghostty_input_key_s()
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.mods = modsFromEvent(event)
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.text = nil
        keyEvent.composing = false

        if !newFlags.subtracting(oldFlags).isEmpty {
            keyEvent.action = GHOSTTY_ACTION_PRESS
        } else if !oldFlags.subtracting(newFlags).isEmpty {
            keyEvent.action = GHOSTTY_ACTION_RELEASE
        } else if let sideMask = Self.sideMaskForModifierKeyCode(event.keyCode) {
            // Aggregate diff is empty but a known modifier keyCode fired:
            // same-modifier opposite-side transition. The post-event raw
            // modifierFlags carry the side-specific NX bit; use it to pick
            // PRESS (this side now held) vs RELEASE (this side now cleared,
            // other side still held).
            let sideHeld = (event.modifierFlags.rawValue & sideMask) != 0
            keyEvent.action = sideHeld ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
        } else {
            // No recognized modifier bit changed. Covers numericPad/function
            // flags stripped by deviceIndependentFlagsMask and synthetic
            // events from accessibility. Default to PRESS for backwards
            // compatibility: these transitions are rare and Ghostty ignores
            // unknown keycodes gracefully.
            keyEvent.action = GHOSTTY_ACTION_PRESS
        }

        _ = ghostty_surface_key(surface, keyEvent)
    }

    // Side-specific NX device mask for a left/right modifier keycode, or nil
    // for non-modifier or single-side keys (e.g. caps lock, function). Used
    // by flagsChanged to disambiguate same-modifier opposite-side transitions
    // when the aggregate deviceIndependentFlagsMask diff is empty. Mirrors
    // upstream Ghostty's AppKit handler in SurfaceView_AppKit.swift.
    private static func sideMaskForModifierKeyCode(_ keyCode: UInt16) -> UInt? {
        switch keyCode {
        case 0x38: return UInt(NX_DEVICELSHIFTKEYMASK) // kVK_Shift
        case 0x3C: return UInt(NX_DEVICERSHIFTKEYMASK) // kVK_RightShift
        case 0x3B: return UInt(NX_DEVICELCTLKEYMASK)   // kVK_Control
        case 0x3E: return UInt(NX_DEVICERCTLKEYMASK)   // kVK_RightControl
        case 0x3A: return UInt(NX_DEVICELALTKEYMASK)   // kVK_Option
        case 0x3D: return UInt(NX_DEVICERALTKEYMASK)   // kVK_RightOption
        case 0x37: return UInt(NX_DEVICELCMDKEYMASK)   // kVK_Command
        case 0x36: return UInt(NX_DEVICERCMDKEYMASK)   // kVK_RightCommand
        default: return nil
        }
    }

    private func modsFromEvent(_ event: NSEvent) -> ghostty_input_mods_e {
        var mods = GHOSTTY_MODS_NONE.rawValue
        if event.modifierFlags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if event.modifierFlags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if event.modifierFlags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if event.modifierFlags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        return ghostty_input_mods_e(rawValue: mods)
    }

    /// Consumed mods are modifiers that were used for text translation.
    /// Control and Command never contribute to text translation, so they
    /// should be excluded from consumed_mods.
    private func consumedModsFromFlags(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods = GHOSTTY_MODS_NONE.rawValue
        // Only include Shift and Option as potentially consumed
        // Control and Command are never consumed for text translation
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        return ghostty_input_mods_e(rawValue: mods)
    }

    func beginFindEscapeSuppression() {
        isFindEscapeSuppressionArmed = true
    }

    private func endFindEscapeSuppression() {
        isFindEscapeSuppressionArmed = false
    }

    private func shouldConsumeSuppressedFindEscape(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53 else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.isEmpty else { return false }
        return isFindEscapeSuppressionArmed
    }

    /// Get the characters for a key event with control character handling.
    /// When control is pressed, we get the character without the control modifier
    /// so Ghostty's KeyEncoder can apply its own control character encoding.
    private func textForKeyEvent(_ event: NSEvent) -> String? {
        guard let chars = event.characters, !chars.isEmpty else { return nil }

        if chars.count == 1, let scalar = chars.unicodeScalars.first {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // If we have a single control character, return the character without
            // the control modifier so Ghostty's KeyEncoder can handle it.
            if isControlCharacterScalar(scalar) {
                if flags.contains(.control) {
                    return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control))
                }

                // Some AppKit key paths can report Shift+` as a bare ESC control
                // character even though the physical key should produce "~".
                if scalar.value == 0x1B,
                   flags == [.shift],
                   event.charactersIgnoringModifiers == "`" {
                    return "~"
                }
            }
            // Private Use Area characters (function keys) should not be sent
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }

        return chars
    }

    /// Get the unshifted codepoint for the key event
    private func unshiftedCodepointFromEvent(_ event: NSEvent) -> UInt32 {
        if let layoutChars = KeyboardLayout.character(forKeyCode: event.keyCode),
           layoutChars.count == 1,
           let layoutScalar = layoutChars.unicodeScalars.first,
           layoutScalar.value >= 0x20,
           !(layoutScalar.value >= 0xF700 && layoutScalar.value <= 0xF8FF) {
            return layoutScalar.value
        }

        guard let chars = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? event.characters),
              let scalar = chars.unicodeScalars.first else { return 0 }
        return scalar.value
    }

    private func isControlCharacterScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F
    }

    private func shouldSendText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.count == 1, let scalar = text.unicodeScalars.first {
            return !isControlCharacterScalar(scalar)
        }
        return true
    }

    /// If AppKit consumed Shift+Space for IME/input-source switching, interpretKeyEvents
    /// can return without insertText and without a detectable layout ID change.
    /// In that case we must not synthesize a literal space fallback.
    private func shouldSuppressShiftSpaceFallbackText(event: NSEvent, markedTextBefore: Bool) -> Bool {
        guard event.keyCode == 49 else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.shift] else { return false }
        guard !markedTextBefore, markedText.length == 0 else { return false }
        return true
    }

    private func shouldSendCommittedIMEConfirmKey(event: NSEvent, markedTextBefore: Bool) -> Bool {
        guard markedTextBefore, markedText.length == 0 else { return false }
        guard event.keyCode == 36 || event.keyCode == 76 else { return false }
        // Korean IME: Enter commits the syllable AND executes the command (single step).
        // Japanese/Chinese IME: Enter only confirms the conversion; a second Enter executes.
        // Only send the extra Return key for Korean input sources.
        guard let sourceId = KeyboardLayout.id else { return false }
        return sourceId.range(of: "korean", options: .caseInsensitive) != nil
    }

    private func ghosttyKeyEvent(for event: NSEvent, surface: ghostty_surface_t) -> ghostty_input_key_s {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.mods = modsFromEvent(event)

        // Translate mods to respect Ghostty config (e.g., macos-option-as-alt).
        let translationModsGhostty = ghostty_surface_key_translation_mods(surface, modsFromEvent(event))
        var translationMods = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            let hasFlag: Bool
            switch flag {
            case .shift:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_SHIFT.rawValue) != 0
            case .control:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_CTRL.rawValue) != 0
            case .option:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_ALT.rawValue) != 0
            case .command:
                hasFlag = (translationModsGhostty.rawValue & GHOSTTY_MODS_SUPER.rawValue) != 0
            default:
                hasFlag = translationMods.contains(flag)
            }
            if hasFlag {
                translationMods.insert(flag)
            } else {
                translationMods.remove(flag)
            }
        }

        keyEvent.consumed_mods = consumedModsFromFlags(translationMods)
        keyEvent.text = nil
        keyEvent.composing = false
        keyEvent.unshifted_codepoint = unshiftedCodepointFromEvent(event)
        return keyEvent
    }

    func updateKeySequence(_ action: ghostty_action_key_sequence_s) {
        if action.active {
            keySequence.append(action.trigger)
        } else {
            keySequence.removeAll()
        }
    }

    func updateKeyTable(_ action: ghostty_action_key_table_s) {
        switch action.tag {
        case GHOSTTY_KEY_TABLE_ACTIVATE:
            let namePtr = action.value.activate.name
            let nameLen = Int(action.value.activate.len)
            let name: String
            if let namePtr, nameLen > 0 {
                let data = Data(bytes: namePtr, count: nameLen)
                name = String(data: data, encoding: .utf8) ?? ""
            } else {
                name = ""
            }
            keyTables.append(name)
        case GHOSTTY_KEY_TABLE_DEACTIVATE:
            _ = keyTables.popLast()
        case GHOSTTY_KEY_TABLE_DEACTIVATE_ALL:
            keyTables.removeAll()
        default:
            break
        }

        terminalSurface?.hostedView.syncKeyStateIndicator(text: currentKeyStateIndicatorText)
    }

    // MARK: - Mouse Handling

    #if DEBUG
    private func debugModifierString(_ flags: NSEvent.ModifierFlags) -> String {
        [
            flags.contains(.command) ? "cmd" : nil,
            flags.contains(.shift) ? "shift" : nil,
            flags.contains(.control) ? "ctrl" : nil,
            flags.contains(.option) ? "opt" : nil,
        ].compactMap { $0 }.joined(separator: "+")
    }
    #endif

    private func requestPointerFocusRecovery() {
#if DEBUG
        dlog("focus.pointerDown surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
#endif
        onFocus?()
    }

    override func mouseDown(with event: NSEvent) {
        #if DEBUG
        let debugPoint = convert(event.locationInWindow, from: nil)
        dlog("terminal.mouseDown surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") mods=[\(debugModifierString(event.modifierFlags))] clickCount=\(event.clickCount) point=(\(String(format: "%.0f", debugPoint.x)),\(String(format: "%.0f", debugPoint.y)))")
        #endif
        // Split reparent/layout churn can suppress the later `becomeFirstResponder -> onFocus`
        // callback. Treat pointer-down as explicit focus intent so clicking a ghost pane still
        // repairs workspace/pane active state before key routing runs.
        requestPointerFocusRecovery()
        window?.makeFirstResponder(self)
        if let terminalSurface {
            // Tab sheet "touched" clock: a click is the operator too. Plain Date store.
            terminalSurface.lastOperatorInputAt = Date()
            // CMUX-10: click cancels any persistent flash on this surface. Mouse-only
            // path; the keyDown / typing hot path is not touched here.
            if let workspace = AppDelegate.shared?.workspaceManager?.workspaces.first(where: { $0.id == terminalSurface.workspaceId }),
               workspace.persistentFlashPanels[terminalSurface.id] != nil {
                workspace.cancelPersistentFlash(panelId: terminalSurface.id)
            }
            AppDelegate.shared?.workspaceManager?.dismissNotificationOnDirectInteraction(
                workspaceId: terminalSurface.workspaceId,
                surfaceId: terminalSurface.id
            )
            // C11H-246: a click in a flagged panel opens it. Mouse-only path.
            TerminalNotificationStore.shared.dismissFlagNotificationForOperatorOpen(
                workspaceId: terminalSurface.workspaceId,
                surfaceId: terminalSurface.id
            )
        }
        // C11H-427: a new press stops the last held plain link click from
        // navigating. If this press continues its click sequence, Ghostty gets
        // the held click now, before this press, so it counts the double or
        // triple click and selects. Otherwise Ghostty never sees it.
        let superseded = cancelPendingPanelLinkOpen(restoringSequence: false)
        guard let surface = surface else {
            if let superseded { panelLinkClickSequence = superseded.sequenceBefore }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let now = CACurrentMediaTime()
        let interval = GhosttyApp.shared.clickRepeatInterval()
        let cellWidth = panelLinkCellWidth(surface)
        if let superseded {
            let continues = panelLinkClickSequence.countAfterPress(
                at: now, point: point, interval: interval, cellWidth: cellWidth) > 1
            let keyAfterRelease = !superseded.intent.isCurrent(
                viewIsFirstResponder: true, lastKeyAt: terminalSurface?.lastOperatorKeyAt)
            if TerminalClickSequence.replaysHeldClick(keyAfterRelease: keyAfterRelease, pressContinuesIt: continues) {
                replayPanelLinkPress(at: superseded.click.origin, mods: superseded.mods, surface: surface)
                _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, superseded.mods)
            } else {
                panelLinkClickSequence = superseded.sequenceBefore
            }
        }
        let sequenceBefore = panelLinkClickSequence
        // The capture is read once per press, for the mirror and the decision.
        let mouseCaptured = ghostty_surface_mouse_captured(surface)
        let startsClickSequence = panelLinkClickSequence.press(
            at: now, point: point, interval: interval, cellWidth: cellWidth,
            shift: event.modifierFlags.contains(.shift), mouseCaptured: mouseCaptured)
        // C11H-325: while the program holds the mouse, Ghostty sees no links,
        // so a plain or Cmd click on a c11 link is held back here; mouseUp
        // navigates, or a drag replays the press. C11H-427: with the mouse
        // uncaptured, a plain click that starts a click sequence on a c11 link
        // is held back from Ghostty the same way. Every other click goes to
        // Ghostty as before.
        capturedPanelLinkClick = nil
        // C11-727: in a terminal on another machine only a Cmd-click
        // follows a c11 link; a plain click there is a click on text.
        switch PanelLinkPress.begin(
            modifiers: event.modifierFlags,
            startsClickSequence: startsClickSequence,
            at: point,
            mouseCaptured: { mouseCaptured },
            hrefAtPointer: { hyperlinkHref(at: point, surface: surface) },
            plainClickFollows: { [weak self] in self?.panelLinkPlainClickFollows() ?? false }
        ) {
        case .held(let click):
            capturedPanelLinkClick = click
            capturedPanelLinkClickIsPlain = false
            capturedPanelLinkPressMods = modsFromEvent(event)
            return
        case .heldPlain(let click):
            capturedPanelLinkClick = click
            capturedPanelLinkClickIsPlain = true
            panelLinkSequenceBeforeHeld = sequenceBefore
            capturedPanelLinkPressMods = modsFromEvent(event)
            return
        case nil:
            break
        }
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, modsFromEvent(event))
    }

    override func mouseUp(with event: NSEvent) {
        #if DEBUG
        dlog("terminal.mouseUp surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") mods=[\(debugModifierString(event.modifierFlags))]")
        #endif
        guard let surface = surface else { return }
        if let click = capturedPanelLinkClick {
            capturedPanelLinkClick = nil
            let point = convert(event.locationInWindow, from: nil)
            if let href = click.finish(hrefAtPointer: { hyperlinkHref(at: point, surface: surface) }) {
                dispatchingPanelLinkClick = event.type == .leftMouseUp && !isSynthesizingKey
                defer { dispatchingPanelLinkClick = false }
                if capturedPanelLinkClickIsPlain {
                    // C11H-427: the policy is decided on this real mouse-up;
                    // only the opening waits, for a second press.
                    activatePanelLink(href, activation: "plain_click",
                                      openAfter: GhosttyApp.shared.clickRepeatInterval(),
                                      intent: PendingPanelLinkOpenIntent(releasedAt: Date()),
                                      heldClick: (click, capturedPanelLinkPressMods, panelLinkSequenceBeforeHeld))
                } else {
                    activatePanelLink(href, activation: "captured_click")
                }
                return
            }
            // Released off the link: the program (or Ghostty) gets the whole click.
            replayCapturedPanelLinkPress(click, surface: surface)
            ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        }
        dispatchingPanelLinkClick = event.type == .leftMouseUp &&
            event.modifierFlags.contains(.command) && !isSynthesizingKey
        defer { dispatchingPanelLinkClick = false }
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, modsFromEvent(event))
    }

    /// C11-727: whether a plain click may follow a c11 link this terminal
    /// prints: only when its program runs on this Mac. A terminal on a linked
    /// machine or in a `c11 ssh` session does not, and neither does one c11
    /// cannot place. Read only for a plain press on a c11 link.
    private func panelLinkPlainClickFollows() -> Bool {
        guard let terminalSurface, terminalSurface.hcRemoteTarget == nil,
              !terminalSurface.hasRunOnAnotherMachine,
              let workspace = AppDelegate.shared?.workspaceContainingPanel(
                  panelId: terminalSurface.id, preferredWorkspaceId: terminalSurface.workspaceId)?.workspace else {
            return false
        }
        return !workspace.terminalRunsOnAnotherMachine(terminalSurface.id)
    }

    /// Hand a held press to the program where and as it happened.
    private func replayCapturedPanelLinkPress(_ click: CapturedPanelLinkClick, surface: ghostty_surface_t) {
        replayPanelLinkPress(at: click.origin, mods: capturedPanelLinkPressMods, surface: surface)
    }

    /// One cell's width in view points, the distance past which Ghostty
    /// restarts its click count (it compares pixels against the cell width
    /// in pixels; this is the same ratio from the surface's own size).
    private func panelLinkCellWidth(_ surface: ghostty_surface_t) -> CGFloat {
        let size = ghostty_surface_size(surface)
        guard size.width_px > 0, bounds.width > 0 else { return 0 }
        return CGFloat(size.cell_width_px) * bounds.width / CGFloat(size.width_px)
    }

    private func replayPanelLinkPress(at origin: CGPoint, mods: ghostty_input_mods_e, surface: ghostty_surface_t) {
        ghostty_surface_mouse_pos(surface, origin.x, bounds.height - origin.y, mods)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods)
    }

    /// The OSC 8 target of the cell under a view point, read without
    /// reporting anything to the program. A target longer than the buffer
    /// keeps only its prefix, which is never a valid c11 link, so an
    /// oversized c11: target still reaches the invalid-link notice.
    private func hyperlinkHref(at point: NSPoint, surface: ghostty_surface_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 512) { buffer -> String? in
            let length = Int(ghostty_surface_hyperlink_at(
                surface, point.x, bounds.height - point.y, buffer.baseAddress, UInt(buffer.count)))
            guard length > 0 else { return nil }
            return String(decoding: UnsafeRawBufferPointer(start: buffer.baseAddress,
                                                           count: min(length, buffer.count)),
                          as: UTF8.self)
        }
    }

    /// Drop a waiting plain-click open, and log that it was dropped. Ghostty
    /// never saw its click, so the mirrored count goes back to before it,
    /// unless a newer press decides first (it may replay the click).
    @discardableResult
    private func cancelPendingPanelLinkOpen(restoringSequence: Bool = true) -> PendingPanelLinkOpen? {
        guard let pending = pendingPanelLinkOpen else { return nil }
        pendingPanelLinkOpen = nil
        pending.item.cancel()
        if restoringSequence { panelLinkClickSequence = pending.sequenceBefore }
        PanelLinkActivation.log(target: pending.href, origin: "terminal", activation: "plain_click", result: "cancelled")
        return pending
    }

    func activatePanelLink(_ href: String, activation: String = "native_command_click",
                           openAfter delay: TimeInterval = 0, intent: PendingPanelLinkOpenIntent? = nil,
                           heldClick: (click: CapturedPanelLinkClick, mods: ghostty_input_mods_e,
                                       sequenceBefore: TerminalClickSequence)? = nil) {
        let policy = TerminalPanelLinkPolicy(
            isNativeClick: dispatchingPanelLinkClick,
            isSocketCommand: SocketCommandContext.current != nil,
            isKeyWindow: window?.isKeyWindow == true,
            isVisible: isVisibleInUI && !isHiddenOrHasHiddenAncestor
        )
        dispatchingPanelLinkClick = false // One native dispatch, one decision.
        let sourceID = terminalSurface?.id
        // Leave Ghostty's event/renderer stack before touching overlays or focus.
        // The capability is this closure, never a timestamp reusable by RPC.
        let open = DispatchWorkItem { [weak self] in
            if let intent {
                // A delayed open stands down if the operator has moved on.
                // Either way Ghostty never saw its click: the mirrored count
                // goes back to before it.
                if let pending = self?.pendingPanelLinkOpen { self?.panelLinkClickSequence = pending.sequenceBefore }
                self?.pendingPanelLinkOpen = nil
                guard let self, intent.isCurrent(viewIsFirstResponder: self.window?.firstResponder === self,
                                                 lastKeyAt: self.terminalSurface?.lastOperatorKeyAt) else {
                    PanelLinkActivation.log(target: href, origin: "terminal", activation: activation, result: "cancelled")
                    return
                }
            }
            if let reason = policy.refusalReason {
                if let self {
                    self.panelLinkPreview.clear()
                    if let notice = PanelLinkNotice.forTerminalRefusal(reason) {
                        self.panelLinkNotice.show(notice, in: self.terminalSurface?.hostedView ?? self)
                    }
                }
                PanelLinkActivation.log(target: href, origin: "terminal", activation: "refused", result: reason)
                return
            }
            guard let self, self.terminalSurface?.id == sourceID,
                  self.window?.isKeyWindow == true, self.isVisibleInUI,
                  !self.isHiddenOrHasHiddenAncestor else {
                PanelLinkActivation.log(target: href, origin: "terminal", activation: activation, result: "source_unavailable")
                return
            }
            self.panelLinkPreview.clear()
            guard let target = PanelLinkTarget(href) else {
                self.panelLinkNotice.show(.invalid, in: self.terminalSurface?.hostedView ?? self)
                PanelLinkActivation.log(target: href, origin: "terminal", activation: activation, result: "invalid_target")
                return
            }
            let opened = AppDelegate.shared?.openPanelLink(target) == true
            if !opened { self.panelLinkNotice.show(.unavailable, in: self.terminalSurface?.hostedView ?? self) }
            PanelLinkActivation.log(target: href, origin: "terminal", activation: activation, result: opened ? "opened" : "unavailable")
        }
        guard delay > 0, let heldClick, let intent else {
            DispatchQueue.main.async(execute: open)
            return
        }
        cancelPendingPanelLinkOpen()
        pendingPanelLinkOpen = PendingPanelLinkOpen(item: open, href: href, click: heldClick.click, mods: heldClick.mods,
                                                    intent: intent, sequenceBefore: heldClick.sequenceBefore)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: open)
    }

    func updatePanelLinkPreview(_ href: String) {
        guard isVisibleInUI, !isHiddenOrHasHiddenAncestor,
              let window,
              NSEvent.modifierFlags.contains(.command),
              bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)),
              let host = terminalSurface?.hostedView else {
            panelLinkPreview.clear()
            return
        }
        panelLinkPreview.show(href, in: host)
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelPendingPanelLinkOpen()
        guard let surface = surface else { return }
        if !ghostty_surface_mouse_captured(surface) {
            requestPointerFocusRecovery()
            super.rightMouseDown(with: event)
            return
        }

        requestPointerFocusRecovery()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard let surface = surface else { return }
        if !ghostty_surface_mouse_captured(surface) {
            super.rightMouseUp(with: event)
            return
        }

        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))
    }

    override func otherMouseDown(with event: NSEvent) {
        cancelPendingPanelLinkOpen()
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        requestPointerFocusRecovery()
        window?.makeFirstResponder(self)
        guard let surface = surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE, modsFromEvent(event))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        guard let surface = surface else { return }
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE, modsFromEvent(event))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let surface = surface else { return nil }
        if ghostty_surface_mouse_captured(surface) {
            return nil
        }

        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))

        let menu = NSMenu()
        if onTriggerFlash != nil {
            let flashItem = menu.addItem(withTitle: "Trigger Flash", action: #selector(triggerFlash(_:)), keyEquivalent: "")
            flashItem.target = self
            menu.addItem(.separator())
        }
        if ghostty_surface_has_selection(surface) {
            let item = menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            item.target = self
        }
        let pasteItem = menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        pasteItem.target = self
        menu.addItem(.separator())
        let splitHorizontallyItem = menu.addItem(
            withTitle: "Split Horizontally",
            action: #selector(splitHorizontally(_:)),
            keyEquivalent: "d"
        )
        splitHorizontallyItem.target = self
        splitHorizontallyItem.keyEquivalentModifierMask = [.command, .shift]
        splitHorizontallyItem.image = NSImage(
            systemSymbolName: "rectangle.bottomhalf.inset.filled",
            accessibilityDescription: nil
        )

        let splitVerticallyItem = menu.addItem(
            withTitle: "Split Vertically",
            action: #selector(splitVertically(_:)),
            keyEquivalent: "d"
        )
        splitVerticallyItem.target = self
        splitVerticallyItem.keyEquivalentModifierMask = [.command]
        splitVerticallyItem.image = NSImage(
            systemSymbolName: "rectangle.righthalf.inset.filled",
            accessibilityDescription: nil
        )
        if workspaceId != nil, terminalSurface?.id != nil {
            menu.addItem(.separator())
            let manifestItem = menu.addItem(
                withTitle: String(
                    localized: "surfaceManifest.menuItem",
                    defaultValue: "Panel Details"
                ),
                action: #selector(showSurfaceManifest(_:)),
                keyEquivalent: ""
            )
            manifestItem.target = self
        }
        return menu
    }

    @objc private func showSurfaceManifest(_ sender: Any?) {
        guard let workspaceId = self.workspaceId,
              let surfaceId = terminalSurface?.id else { return }
        PanelManifestViewerWindowController.show(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            kind: .terminal
        )
    }

    private func canSplitCurrentSurface() -> Bool {
        guard let workspaceId,
              let surfaceId = terminalSurface?.id,
              let app = AppDelegate.shared,
              let manager = app.workspaceManagerFor(workspaceId: workspaceId) ?? app.workspaceManager,
              let workspace = manager.workspaces.first(where: { $0.id == workspaceId }) else {
            return false
        }
        return workspace.panels[surfaceId] != nil
    }

    @objc private func splitHorizontally(_ sender: Any?) {
        _ = splitCurrentSurface(direction: .down)
    }

    @objc private func splitVertically(_ sender: Any?) {
        _ = splitCurrentSurface(direction: .right)
    }

    @discardableResult
    private func splitCurrentSurface(direction: SplitDirection) -> Bool {
        guard let workspaceId,
              let surfaceId = terminalSurface?.id,
              let app = AppDelegate.shared,
              let manager = app.workspaceManagerFor(workspaceId: workspaceId) ?? app.workspaceManager else {
            return false
        }
        // The terminal's context menu: the operator's split (C11H-260).
        return PanelLineage.shared.withOrigin(.operator) {
            manager.createSplit(workspaceId: workspaceId, surfaceId: surfaceId, direction: direction) != nil
        }
    }

    @objc private func triggerFlash(_ sender: Any?) {
        onTriggerFlash?()
    }

    override func mouseMoved(with event: NSEvent) {
        maybeRequestFirstResponderForMouseFocus()
        guard let surface = surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
        // C11H-325: Ghostty sends no link hover while the program holds the
        // mouse, so Cmd-hover reads the cell itself, only while Cmd alone is
        // held. When the chord or the capture ends, its preview goes too.
        if CapturedPanelLinkClick.previewsWith(event.modifierFlags),
           ghostty_surface_mouse_captured(surface) {
            updateCapturedPanelLinkHover(at: point, surface: surface)
        } else if capturedPanelLinkHover != nil {
            capturedPanelLinkHover = nil
            panelLinkPreview.clear()
        }
    }

    /// Read the cell under the pointer into a stack buffer and redo the
    /// preview only when that target, or the preview's state, has changed.
    private func updateCapturedPanelLinkHover(at point: NSPoint, surface: ghostty_surface_t) {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 512) { buffer in
            let length = min(Int(ghostty_surface_hyperlink_at(
                surface, point.x, bounds.height - point.y, buffer.baseAddress, UInt(buffer.count))), buffer.count)
            let bytes = UnsafeRawBufferPointer(start: buffer.baseAddress, count: length)
            if capturedPanelLinkHover?.covers(bytes, previewShowing: panelLinkPreview.isShowing) == true { return }
            updatePanelLinkPreview(String(decoding: bytes, as: UTF8.self))
            capturedPanelLinkHover = CapturedPanelLinkHover(target: Array(bytes), shown: panelLinkPreview.isShowing)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        maybeRequestFirstResponderForMouseFocus()
        guard let surface = surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
    }

    private func maybeRequestFirstResponderForMouseFocus() {
        guard let window else { return }
        let alreadyFirstResponder = window.firstResponder === self
        let shouldRequest = Self.shouldRequestFirstResponderForMouseFocus(
            focusFollowsMouseEnabled: GhosttyApp.shared.focusFollowsMouseEnabled(),
            pressedMouseButtons: NSEvent.pressedMouseButtons,
            appIsActive: NSApp.isActive,
            windowIsKey: window.isKeyWindow,
            alreadyFirstResponder: alreadyFirstResponder,
            visibleInUI: isVisibleInUI,
            hasUsableGeometry: hasUsableFocusGeometry,
            hiddenInHierarchy: isHiddenOrHasHiddenAncestor
        )
        guard shouldRequest else { return }
        window.makeFirstResponder(self)
    }

    override func mouseExited(with event: NSEvent) {
        panelLinkPreview.clear()
        guard let surface = surface else { return }
        if NSEvent.pressedMouseButtons != 0 {
            return
        }
        ghostty_surface_mouse_pos(surface, -1, -1, modsFromEvent(event))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let surface = surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let click = capturedPanelLinkClick {
            // Held on a c11 link (C11H-325, C11H-427): the program, or
            // Ghostty, has not seen the press. Past the threshold it is a
            // drag, so it gets the press where it happened and the selection
            // starts there.
            guard click.becomesDrag(at: point) else { return }
            capturedPanelLinkClick = nil
            replayCapturedPanelLinkPress(click, surface: surface)
        }
        ghostty_surface_mouse_pos(surface, point.x, bounds.height - point.y, modsFromEvent(event))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface = surface else { return }
        lastScrollEventTime = CACurrentMediaTime()
        Self.focusLog("scrollWheel: surface=\(terminalSurface?.id.uuidString ?? "nil") firstResponder=\(String(describing: window?.firstResponder))")
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        let precision = event.hasPreciseScrollingDeltas
        if precision {
            x *= 2
            y *= 2
        }

        var mods: Int32 = 0
        if precision {
            mods |= 0b0000_0001
        }

        let momentum: Int32
        switch event.momentumPhase {
        case .began:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_BEGAN.rawValue)
        case .stationary:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_STATIONARY.rawValue)
        case .changed:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_CHANGED.rawValue)
        case .ended:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_ENDED.rawValue)
        case .cancelled:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_CANCELLED.rawValue)
        case .mayBegin:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN.rawValue)
        default:
            momentum = Int32(GHOSTTY_MOUSE_MOMENTUM_NONE.rawValue)
        }
        mods |= momentum << 1

        // Track scroll state for lag detection
        let hasMomentum = event.momentumPhase != [] && event.momentumPhase != .mayBegin
        let momentumEnded = event.momentumPhase == .ended || event.momentumPhase == .cancelled
        GhosttyApp.shared.markScrollActivity(hasMomentum: hasMomentum, momentumEnded: momentumEnded)

        ghostty_surface_mouse_scroll(
            surface,
            x,
            y,
            ghostty_input_scroll_mods_t(mods)
        )
    }

    deinit {
        // Surface lifecycle is managed by TerminalSurface, not the view
        // C11H-427: teardown drops a waiting open. Ghostty never saw its click.
        if let pending = pendingPanelLinkOpen {
            pending.item.cancel()
            let href = pending.href
            Task { @MainActor in
                PanelLinkActivation.log(target: href, origin: "terminal", activation: "plain_click", result: "cancelled")
            }
        }
#if DEBUG
        dlog(
            "surface.view.deinit view=\(Unmanaged.passUnretained(self).toOpaque()) " +
            "surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "inWindow=\(window != nil ? 1 : 0) hasSuperview=\(superview != nil ? 1 : 0)"
        )
#endif
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
        }
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        terminalSurface = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        trackingArea = NSTrackingArea(
            rect: bounds,
            options: [
                .mouseEnteredAndExited,
                .mouseMoved,
                .inVisibleRect,
                .activeAlways,
            ],
            owner: self,
            userInfo: nil
        )

        if let trackingArea {
            addTrackingArea(trackingArea)
        }
    }

    private func windowDidChangeScreen(_ notification: Notification) {
        guard let window else { return }
        guard let object = notification.object as? NSWindow, window == object else { return }
        guard let screen = window.screen else { return }

        if let displayID = screen.displayID {
            terminalSurface?.applyDisplayID(displayID, force: true)
        }

        DispatchQueue.main.async { [weak self] in
            self?.viewDidChangeBackingProperties()
        }
    }

    /// Every drop onto a terminal enters here (C11H-362): an operator's drop is
    /// always a paste, never keys, whatever it holds. Off hc,
    /// `ghostty_surface_text` is Ghostty's own paste path.
    fileprivate static func pasteDrop(_ text: String, into surface: TerminalSurface?) {
        surface?.sendText(text, source: .drop)
    }

    fileprivate static func escapeDropForShell(_ value: String) -> String {
        var result = value
        for char in shellEscapeCharacters {
            result = result.replacingOccurrences(of: String(char), with: "\\\(char)")
        }
        return result
    }

    private func droppedContent(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
            return urls
                .map { Self.escapeDropForShell($0.path) }
                .joined(separator: " ")
        }

        if let rawURL = pasteboard.string(forType: .URL), !rawURL.isEmpty {
            return Self.escapeDropForShell(rawURL)
        }

        if let str = pasteboard.string(forType: .string), !str.isEmpty {
            return str
        }

        return nil
    }

    /// `startedInsideC11` is the drag's own word (`draggingSource != nil`):
    /// the titlebar folder icon, a web view, the sidebar, another c11 window.
    @discardableResult
    fileprivate func insertDroppedPasteboard(_ pasteboard: NSPasteboard, startedInsideC11: Bool) -> Bool {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        switch TerminalFileDropPolicy.decide(urls: urls, targetIsRemote: terminalSurface?.hcRemoteTarget != nil,
                                             startedInsideC11: startedInsideC11) {
        case .refuse:
            // C11H-363: never send a file a drag from inside c11 names.
            guard let surface = terminalSurface else { return false }
            let flow = remoteFileDropFlow(surface), target = remoteFileDropTarget(surface)
            MainActor.assumeIsolated { flow.refuseInApp(urls, target: target) }
            return false
        case .ask(let files):
            guard let surface = terminalSurface else { return false }
            let flow = remoteFileDropFlow(surface), target = remoteFileDropTarget(surface)
            MainActor.assumeIsolated { flow.start(files, target: target) }
            return true
        case .paste:
            break
        }
        guard let content = droppedContent(from: pasteboard) else { return false }
        // Use the text/paste path (ghostty_surface_text) instead of the key event
        // path (ghostty_surface_key) so bracketed paste mode is triggered and the
        // insertion is instant, matching upstream Ghostty behaviour. Over hc the
        // `.drop` source keeps it a paste whatever it contains (C11H-362).
        Self.pasteDrop(content, into: terminalSurface)
        return true
    }

    /// Ticket 12, C11H-363: a drop onto a terminal on another machine sends
    /// the files there (hc `terminal.put`) and pastes where they landed, once
    /// the operator says Send. The target is the exact terminal at drop time;
    /// reads and the RPC run off-main, and the paste happens on main only if
    /// every file arrived and the panel still holds that terminal. A local
    /// path never reaches a remote shell. One audit record per drop.
    private func remoteFileDropTarget(_ surface: TerminalSurface) -> HCRemoteFileDropFlow.Target {
        let key = MainActor.assumeIsolated { () -> HCTerminalKey? in
            guard let runtime = surface.hcSession, runtime.session is any HCFileTransfer else { return nil }
            return runtime.identity.key
        }
        return HCRemoteFileDropFlow.Target(key: key, machine: surface.hcRemoteTarget?.machine,
                                           panelID: surface.id, workspaceID: workspaceId)
    }

    private func remoteFileDropFlow(_ surface: TerminalSurface) -> HCRemoteFileDropFlow {
        let transfer = MainActor.assumeIsolated { surface.hcSession?.session as? any HCFileTransfer }
        return MainActor.assumeIsolated {
            HCRemoteFileDropFlow(
                ask: { [weak self] urls, machine, answer in
                    self?.askToSendFiles(urls, machine: machine, answer: answer) ?? false
                },
                send: { urls, key in
                    guard let transfer else { return .failure(.transfer("", .backendNotInstalled)) }
                    // File reads and the RPC never run on main.
                    return await Task.detached(priority: .userInitiated) {
                        switch HCRemoteFileDrop.read(urls) {
                        case .failure(let failure): return .failure(failure)
                        case .success(let items):
                            return await HCRemoteFileDrop.send(items, to: key, via: transfer,
                                                               escape: GhosttyNSView.escapeDropForShell)
                        }
                    }.value
                },
                stillBound: { [weak surface] key in surface?.hcSession?.identity.key == key },
                paste: { [weak surface] text in GhosttyNSView.pasteDrop(text, into: surface) },
                unsent: { [weak self, weak surface] outcome in
                    NSLog("hc.put.unsent panel=%@ outcome=%@", surface?.id.uuidString ?? "nil",
                          String(describing: outcome))
                    // Cancel is the operator's own answer; anything else is a refusal.
                    if outcome != .cancelled { NSSound.beep() }
                    guard let self, outcome == .refused("in_app_source") else { return }
                    self.panelLinkNotice.show(text: HCRemoteFileDropPrompt.refusedInApp,
                                              in: self.terminalSurface?.hostedView ?? self)
                },
                audit: { record in C11AuditLog.shared.record(record) }
            )
        }
    }

    /// A sheet on this terminal's window, right after the operator's own drop.
    /// `beginSheetModal` spins no nested run loop, so no socket call waits on it.
    private func askToSendFiles(_ urls: [URL], machine: String,
                                answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard let window else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = HCRemoteFileDropPrompt.title(urls: urls, machine: machine)
        alert.informativeText = HCRemoteFileDropPrompt.body(urls: urls, machine: machine)
        alert.addButton(withTitle: HCRemoteFileDropPrompt.sendButton)
        alert.addButton(withTitle: HCRemoteFileDropPrompt.cancelButton)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { answer(response == .alertFirstButtonReturn) }
        }
        return true
    }

#if DEBUG
    @discardableResult
    fileprivate func debugSimulateFileDrop(paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
        let pbName = NSPasteboard.Name("cmux.debug.drop.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pbName)
        pasteboard.clearContents()
        pasteboard.writeObjects(urls)
        return insertDroppedPasteboard(pasteboard, startedInsideC11: false)
    }

    fileprivate func debugRegisteredDropTypes() -> [String] {
        (registeredDraggedTypes ?? []).map(\.rawValue)
    }
#endif

    // MARK: NSDraggingDestination

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        #if DEBUG
        let types = sender.draggingPasteboard.types ?? []
        dlog("terminal.draggingEntered surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") types=\(types.map(\.rawValue))")
        #endif
        return dropOperation(for: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        #if DEBUG
        let types = sender.draggingPasteboard.types ?? []
        dlog("terminal.draggingUpdated surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil") types=\(types.map(\.rawValue))")
        #endif
        return dropOperation(for: sender)
    }

    /// The drag cursor over this terminal: copy, or nothing for a drop it
    /// takes no part in or refuses (C11H-363: a file dragged from inside c11
    /// onto a terminal on another machine). Types only; nothing is read.
    func dropOperation(for sender: any NSDraggingInfo) -> NSDragOperation {
        guard let types = sender.draggingPasteboard.types else { return [] }
        if Set(types).isDisjoint(with: Self.dropTypes) {
            return []
        }
        if TerminalFileDropPolicy.refusesDrag(hasFileURL: types.contains(.fileURL),
                                              targetIsRemote: terminalSurface?.hcRemoteTarget != nil,
                                              startedInsideC11: sender.draggingSource != nil) {
            // AppKit delivers no drop to a destination that shows no operation,
            // so the explanation comes now, once per drag.
            if inAppDropNoticeSequence != sender.draggingSequenceNumber {
                inAppDropNoticeSequence = sender.draggingSequenceNumber
                panelLinkNotice.show(text: HCRemoteFileDropPrompt.refusedInApp, in: terminalSurface?.hostedView ?? self)
            }
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        #if DEBUG
        dlog("terminal.fileDrop surface=\(terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
        #endif
        return insertDroppedPasteboard(sender.draggingPasteboard, startedInsideC11: sender.draggingSource != nil)
    }
}

private extension NSScreen {
    var displayID: UInt32? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let v = deviceDescription[key] as? UInt32 { return v }
        if let v = deviceDescription[key] as? Int { return UInt32(v) }
        if let v = deviceDescription[key] as? NSNumber { return v.uint32Value }
        return nil
    }
}

struct GhosttyScrollbar {
    let total: UInt64
    let offset: UInt64
    let len: UInt64

    init(c: ghostty_action_scrollbar_s) {
        total = c.total
        offset = c.offset
        len = c.len
    }
}

enum GhosttyNotificationKey {
    static let scrollbar = "ghostty.scrollbar"
    static let cellSize = "ghostty.cellSize"
    static let workspaceId = "ghostty.tabId"
    static let surfaceId = "ghostty.surfaceId"
    static let title = "ghostty.title"
    static let backgroundColor = "ghostty.backgroundColor"
    static let backgroundOpacity = "ghostty.backgroundOpacity"
    static let backgroundEventId = "ghostty.backgroundEventId"
    static let backgroundSource = "ghostty.backgroundSource"
}

extension Notification.Name {
    static let ghosttyDidUpdateScrollbar = Notification.Name("ghosttyDidUpdateScrollbar")
    static let ghosttyDidUpdateCellSize = Notification.Name("ghosttyDidUpdateCellSize")
    static let ghosttySearchFocus = Notification.Name("ghosttySearchFocus")
    static let ghosttyConfigDidReload = Notification.Name("ghosttyConfigDidReload")
    static let ghosttyDefaultBackgroundDidChange = Notification.Name("ghosttyDefaultBackgroundDidChange")
    static let browserSearchFocus = Notification.Name("browserSearchFocus")
}

// MARK: - Scroll View Wrapper (Ghostty-style scrollbar)

private final class GhosttyScrollView: NSScrollView {
    weak var surfaceView: GhosttyNSView?
    /// Back-reference to the owning surface scroll view so scrollWheel can
    /// route first-responder changes through the focus choke-point instead
    /// of making the terminal first responder behind the overlay's back.
    weak var ownerSurfaceScrollView: GhosttySurfaceScrollView?

    // Keep keyboard routing on the terminal surface; this wrapper is viewport plumbing.
    override var acceptsFirstResponder: Bool { false }

    override func scrollWheel(with event: NSEvent) {
        guard let surfaceView else {
            super.scrollWheel(with: event)
            return
        }

        // Route wheel gestures to the terminal surface so Ghostty handles scrollback.
        // Letting NSScrollView consume these events moves the wrapper viewport itself,
        // which causes pane-content drift instead of terminal scrollback movement.
        GhosttyNSView.focusLog("GhosttyScrollView.scrollWheel: surface scroll")
        if window?.firstResponder !== surfaceView {
            // Route through the single focus choke-point so pane-interaction
            // overlays can suppress re-focus while visible (plan §4.7,
            // synthesis-standard §1.2.7).
            if let owner = ownerSurfaceScrollView {
                _ = owner.safeMakeTerminalFirstResponder(reason: "scrollWheel")
            } else {
                window?.makeFirstResponder(surfaceView)
            }
        }
        surfaceView.scrollWheel(with: event)
    }
}

private final class GhosttyFlashOverlayView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class GhosttyPassthroughVisualEffectView: NSVisualEffectView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

func shouldAllowEnsureFocusWindowActivation(
    activeWorkspaceManager: WorkspaceManager?,
    targetWorkspaceManager: WorkspaceManager,
    keyWindow: NSWindow?,
    mainWindow: NSWindow?,
    targetWindow: NSWindow
) -> Bool {
    guard activeWorkspaceManager === targetWorkspaceManager || (keyWindow == nil && mainWindow == nil) else {
        return false
    }

    if let keyWindow {
        return keyWindow === targetWindow
    }

    if let mainWindow {
        return mainWindow === targetWindow
    }

    return true
}

private struct PanelFlagBanner: View {
    let reason: String
    let kind: PanelFlagKind?
    let onDismiss: () -> Void

    @State private var isDismissHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var displayText: String {
        kind?.displayText(reason: reason) ?? reason
    }

    private var bannerColor: Color {
        guard let kind,
              let color = NSColor(hex: kind.colorHex(lightBackground: colorScheme == .light)) else {
            return Color(red: 157.0 / 255.0, green: 138.0 / 255.0, blue: 217.0 / 255.0)
        }
        return Color(nsColor: color)
    }

    private var bannerForeground: Color {
        guard kind != nil else { return Color.black.opacity(0.86) }
        return colorScheme == .light ? .white : Color.black.opacity(0.86)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "flag.fill")
                .accessibilityHidden(true)
            Text(verbatim: displayText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .frame(width: 20, height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isDismissHovered ? Color.black.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isDismissHovered = $0 }
            .animation(.easeInOut(duration: 0.12), value: isDismissHovered)
            .accessibilityLabel(Text(String(
                localized: "common.close",
                defaultValue: "Close"
            )))
            .help(String(
                localized: "common.close",
                defaultValue: "Close"
            ))
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .foregroundColor(bannerForeground)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(bannerColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.white.opacity(0.25), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(String(
            localized: "surface.flag.banner.accessibility",
            defaultValue: "Agent flag"
        )))
        .accessibilityValue(Text(verbatim: displayText))
        .help(displayText)
    }
}

final class GhosttySurfaceScrollView: NSView {
    enum FlashStyle {
        case standardFocus
        case notificationDismiss
    }

    private enum NotificationRingMetrics {
        static let inset: CGFloat = 2
        static let cornerRadius: CGFloat = 6
    }

    private let backgroundView: NSView
    private let scrollView: GhosttyScrollView
    private let documentView: NSView
    private let surfaceView: GhosttyNSView
    private let inactiveOverlayView: GhosttyFlashOverlayView
    private let dropZoneOverlayView: GhosttyFlashOverlayView
    private let notificationRingOverlayView: GhosttyFlashOverlayView
    private let notificationRingLayer: CAShapeLayer
    private let flashOverlayView: GhosttyFlashOverlayView
    private let flashLayer: CAShapeLayer
    private let keyboardCopyModeBadgeContainerView: GhosttyFlashOverlayView
    private let keyboardCopyModeBadgeView: GhosttyPassthroughVisualEffectView
    private let keyboardCopyModeBadgeIconView: NSImageView
    private let keyboardCopyModeBadgeLabel: NSTextField
    private var searchOverlayHostingView: NSHostingView<PanelSearchOverlay>?
    private var flagBannerHostingView: NSHostingView<PanelFlagBanner>?
    // C11H-330: created on first use; only a seen evaporating flag shows it.
    private var evaporationBarView: FlagEvaporationBarView?
    private var evaporationBarGeneration: UInt64 = 0
    private var fadeFlagBannerOnNextRemoval = false
    private var deferredSearchOverlayMutationWorkItem: DispatchWorkItem?
    private var lastSearchOverlayStateID: ObjectIdentifier?
    private var searchOverlayMutationGeneration: UInt64 = 0
    private var paneInteractionOverlay: AreaInteractionOverlayHost?
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var isLiveScrolling = false
    private var lastSentRow: Int?
    /// Tracks whether the user has scrolled away from the bottom to review scrollback.
    /// When true, auto-scroll should be suspended to prevent the "doomscroll" bug
    /// where the terminal fights the user's scroll position.
    private var userScrolledAwayFromBottom = false
    /// [TextBox] Read-only accessor used by `TerminalSurface.isScrolledUp`.
    var isUserScrolledAwayFromBottom: Bool { userScrolledAwayFromBottom }

    /// The user-facing window backing this scroll view, treating the headless
    /// startup window as "not in a window" so focus and visibility logic does
    /// not run against the invisible bootstrap surface.
    var uiWindow: NSWindow? {
        if let terminalSurface = surfaceView.terminalSurface {
            return terminalSurface.uiWindow
        }
        return window
    }
    /// [TextBox] Read-only accessor used by `TerminalSurface.scrollbarOffset`.
    var currentScrollbarOffset: UInt64? { surfaceView.scrollbar?.offset }
    /// Font cell size (points) as last reported by Ghostty. `.zero` until the
    /// surface has been measured. Used by size-aware split decisions to convert a
    /// pane's pixel rect to columns × rows.
    var cellSize: CGSize { surfaceView.cellSize }
    /// Threshold in points from bottom to consider "at bottom" (allows for minor float drift)
    private static let scrollToBottomThreshold: CGFloat = 5.0
    private var isActive = true
    private var lastFocusRefreshAt: CFTimeInterval = 0
    private var activeDropZone: DropZone?
    private var pendingDropZone: DropZone?
    private var dropZoneOverlayAnimationGeneration: UInt64 = 0
    private var pendingAutomaticFirstResponderApply = false
    // Intentionally no focus retry loops: rely on AppKit first-responder and bonsplit selection.

    /// Tracks whether keyboard focus should go to the search field or the terminal
    /// when the window becomes key while the find bar is open.
    enum SearchFocusTarget {
        case searchField
        case terminal
    }
    private(set) var searchFocusTarget: SearchFocusTarget = .searchField

    private static func panelBackgroundFillColor(for terminalBackgroundColor: NSColor) -> NSColor {
        // The Ghostty renderer already draws translucent terminal backgrounds. If we paint an
        // additional translucent layer here, alpha stacks and appears effectively opaque.
        terminalBackgroundColor.alphaComponent < 0.999 ? .clear : terminalBackgroundColor
    }

#if DEBUG
    private var lastDropZoneOverlayLogSignature: String?
    private var lastDragGeometryLogSignature: String?
    private var dragLayoutLogSequence: UInt64 = 0
    private static let panelTransferPasteboardType = DragOverlayRoutingPolicy.bonsplitTabTransferType
    private static let sidebarWorkspaceReorderPasteboardType = NSPasteboard.PasteboardType("com.stage11.c11.sidebar-tab-reorder")
    private static var flashCounts: [UUID: Int] = [:]
    private static var drawCounts: [UUID: Int] = [:]
    private static var lastDrawTimes: [UUID: CFTimeInterval] = [:]
    private static var presentCounts: [UUID: Int] = [:]
    private static var dropOverlayShowCounts: [UUID: Int] = [:]
    private static var lastPresentTimes: [UUID: CFTimeInterval] = [:]
    private static var lastContentsKeys: [UUID: String] = [:]

    static func flashCount(for surfaceId: UUID) -> Int {
        flashCounts[surfaceId, default: 0]
    }

    static func resetFlashCounts() {
        flashCounts.removeAll()
    }

    private static func recordFlash(for surfaceId: UUID) {
        flashCounts[surfaceId, default: 0] += 1
    }

    static func drawStats(for surfaceId: UUID) -> (count: Int, last: CFTimeInterval) {
        (drawCounts[surfaceId, default: 0], lastDrawTimes[surfaceId, default: 0])
    }

    static func resetDrawStats() {
        drawCounts.removeAll()
        lastDrawTimes.removeAll()
    }

    static func recordSurfaceDraw(_ surfaceId: UUID) {
        drawCounts[surfaceId, default: 0] += 1
        lastDrawTimes[surfaceId] = CACurrentMediaTime()
    }

    private static func contentsKey(for layer: CALayer?) -> String {
        guard let modelLayer = layer else { return "nil" }
        // Prefer the presentation layer to better reflect what the user sees on screen.
        let layer = modelLayer.presentation() ?? modelLayer
        guard let contents = layer.contents else { return "nil" }
        // Prefer pointer identity for object/CFType contents.
        if let obj = contents as AnyObject? {
            let ptr = Unmanaged.passUnretained(obj).toOpaque()
            var key = "0x" + String(UInt(bitPattern: ptr), radix: 16)

            // For IOSurface-backed terminal layers, the IOSurface object can remain stable while
            // its contents change. Include the IOSurface seed so "new frame rendered" is visible
            // to debug/test tooling even when the pointer identity doesn't change.
            let cf = contents as CFTypeRef
            if CFGetTypeID(cf) == IOSurfaceGetTypeID() {
                let surfaceRef = (contents as! IOSurfaceRef)
                let seed = IOSurfaceGetSeed(surfaceRef)
                key += ":seed=\(seed)"
            }

            return key
        }
        return String(describing: contents)
    }

    private static func updatePresentStats(surfaceId: UUID, layer: CALayer?) -> (count: Int, last: CFTimeInterval, key: String) {
        let key = contentsKey(for: layer)
        if lastContentsKeys[surfaceId] != key {
            presentCounts[surfaceId, default: 0] += 1
            lastPresentTimes[surfaceId] = CACurrentMediaTime()
            lastContentsKeys[surfaceId] = key
        }
        return (presentCounts[surfaceId, default: 0], lastPresentTimes[surfaceId, default: 0], key)
    }

    private func recordDropOverlayShowAnimation() {
        guard let surfaceId = surfaceView.terminalSurface?.id else { return }
        Self.dropOverlayShowCounts[surfaceId, default: 0] += 1
    }

    func debugProbeDropOverlayAnimation(useDeferredPath: Bool) -> (before: Int, after: Int, bounds: CGSize) {
        guard let surfaceId = surfaceView.terminalSurface?.id else {
            return (0, 0, bounds.size)
        }

        let before = Self.dropOverlayShowCounts[surfaceId, default: 0]

        // Reset to a hidden baseline so each probe exercises an initial-show transition.
        dropZoneOverlayAnimationGeneration &+= 1
        activeDropZone = nil
        pendingDropZone = nil
        dropZoneOverlayView.layer?.removeAllAnimations()
        dropZoneOverlayView.isHidden = true
        dropZoneOverlayView.alphaValue = 1

        if useDeferredPath {
            pendingDropZone = .left
            synchronizeGeometryAndContent()
        } else {
            setDropZoneOverlay(zone: .left)
        }

        let after = Self.dropOverlayShowCounts[surfaceId, default: 0]
        setDropZoneOverlay(zone: nil)
        return (before, after, bounds.size)
    }
#endif

    /// Reachable from always-on `WorkspaceSwitchSignpost` events that fire
    /// in both Debug and Release. Body has no DEBUG-only dependencies, so
    /// keep it outside `#if DEBUG`.
    var debugSurfaceId: UUID? {
        surfaceView.terminalSurface?.id
    }

    func portalBindingGuardState() -> (surfaceId: UUID?, generation: UInt64?, state: String) {
        guard let terminalSurface = surfaceView.terminalSurface else {
            return (surfaceId: nil, generation: nil, state: "missingSurface")
        }
        return (
            surfaceId: terminalSurface.id,
            generation: terminalSurface.portalBindingGeneration(),
            state: terminalSurface.portalBindingStateLabel()
        )
    }

    func canAcceptPortalBinding(expectedSurfaceId: UUID?, expectedGeneration: UInt64?) -> Bool {
        guard let terminalSurface = surfaceView.terminalSurface else { return false }
        return terminalSurface.canAcceptPortalBinding(
            expectedSurfaceId: expectedSurfaceId,
            expectedGeneration: expectedGeneration
        )
    }

    @discardableResult
    func releaseOwnedPortalHost(hostId: ObjectIdentifier, order: UInt64, reason: String) -> Bool {
        surfaceView.terminalSurface?.unregisterPortalHostCandidate(hostId: hostId)
        return surfaceView.terminalSurface?.releasePortalHostIfOwned(
            hostId: hostId,
            order: order,
            reason: reason
        ) ?? false
    }

    init(surfaceView: GhosttyNSView) {
        self.surfaceView = surfaceView
        backgroundView = NSView(frame: .zero)
        scrollView = GhosttyScrollView()
        inactiveOverlayView = GhosttyFlashOverlayView(frame: .zero)
        dropZoneOverlayView = GhosttyFlashOverlayView(frame: .zero)
        notificationRingOverlayView = GhosttyFlashOverlayView(frame: .zero)
        notificationRingLayer = CAShapeLayer()
        flashOverlayView = GhosttyFlashOverlayView(frame: .zero)
        flashLayer = CAShapeLayer()
        keyboardCopyModeBadgeContainerView = GhosttyFlashOverlayView(frame: .zero)
        keyboardCopyModeBadgeView = GhosttyPassthroughVisualEffectView(frame: .zero)
        keyboardCopyModeBadgeIconView = NSImageView(frame: .zero)
        keyboardCopyModeBadgeLabel = NSTextField(labelWithString: terminalKeyboardCopyModeIndicatorText)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.usesPredominantAxisScrolling = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.clipsToBounds = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.backgroundColor = .clear
        scrollView.surfaceView = surfaceView

        documentView = NSView(frame: .zero)
        scrollView.documentView = documentView
        documentView.addSubview(surfaceView)

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        // Back-reference so GhosttyScrollView.scrollWheel can route first-
        // responder changes through the focus choke-point instead of
        // bypassing pane-interaction overlay suppression.
        scrollView.ownerSurfaceScrollView = self

        backgroundView.wantsLayer = true
        let initialTerminalBackground = GhosttyApp.shared.defaultBackgroundColor
            .withAlphaComponent(GhosttyApp.shared.defaultBackgroundOpacity)
        let initialPanelFill = Self.panelBackgroundFillColor(for: initialTerminalBackground)
        backgroundView.layer?.backgroundColor = initialPanelFill.cgColor
        backgroundView.layer?.isOpaque = initialPanelFill.alphaComponent >= 1.0
        addSubview(backgroundView)
        addSubview(scrollView)
        inactiveOverlayView.wantsLayer = true
        inactiveOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        inactiveOverlayView.isHidden = true
        addSubview(inactiveOverlayView)
        dropZoneOverlayView.wantsLayer = true
        dropZoneOverlayView.layer?.backgroundColor = cmuxAccentNSColor().withAlphaComponent(0.25).cgColor
        dropZoneOverlayView.layer?.borderColor = cmuxAccentNSColor().cgColor
        dropZoneOverlayView.layer?.borderWidth = 2
        dropZoneOverlayView.layer?.cornerRadius = 8
        dropZoneOverlayView.isHidden = true
        notificationRingOverlayView.wantsLayer = true
        notificationRingOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        notificationRingOverlayView.layer?.masksToBounds = false
        notificationRingOverlayView.autoresizingMask = [.width, .height]
        notificationRingLayer.fillColor = NSColor.clear.cgColor
        notificationRingLayer.strokeColor = NSColor.systemBlue.cgColor
        notificationRingLayer.lineWidth = 2.5
        notificationRingLayer.lineJoin = .round
        notificationRingLayer.lineCap = .round
        notificationRingLayer.shadowColor = NSColor.systemBlue.cgColor
        notificationRingLayer.shadowOpacity = 0.35
        notificationRingLayer.shadowRadius = 3
        notificationRingLayer.shadowOffset = .zero
        notificationRingLayer.opacity = 0
        notificationRingOverlayView.layer?.addSublayer(notificationRingLayer)
        notificationRingOverlayView.isHidden = true
        addSubview(notificationRingOverlayView)
        flashOverlayView.wantsLayer = true
        flashOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        flashOverlayView.layer?.masksToBounds = false
        flashOverlayView.autoresizingMask = [.width, .height]
        flashLayer.fillColor = NSColor.clear.cgColor
        // CMUX-10: color sourced via FlashAppearance seam (still gold here in
        // commit 1; commit 2 swaps the default and adds per-call overrides).
        let initialFlashColor = FlashAppearance.current(envelope: .paneRing).color
        flashLayer.strokeColor = initialFlashColor.cgColor
        flashLayer.lineWidth = 3
        flashLayer.lineJoin = .round
        flashLayer.lineCap = .round
        flashLayer.shadowColor = initialFlashColor.cgColor
        flashLayer.shadowOpacity = 0.6
        flashLayer.shadowRadius = 6
        flashLayer.shadowOffset = .zero
        flashLayer.opacity = 0
        flashOverlayView.layer?.addSublayer(flashLayer)
        addSubview(flashOverlayView)
        keyboardCopyModeBadgeContainerView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeContainerView.wantsLayer = true
        keyboardCopyModeBadgeContainerView.layer?.masksToBounds = false
        keyboardCopyModeBadgeContainerView.layer?.shadowColor = NSColor.black.cgColor
        keyboardCopyModeBadgeContainerView.layer?.shadowOpacity = 0.22
        keyboardCopyModeBadgeContainerView.layer?.shadowRadius = 10
        keyboardCopyModeBadgeContainerView.layer?.shadowOffset = CGSize(width: 0, height: 2)
        keyboardCopyModeBadgeView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeView.wantsLayer = true
        keyboardCopyModeBadgeView.material = .hudWindow
        keyboardCopyModeBadgeView.blendingMode = .withinWindow
        keyboardCopyModeBadgeView.state = .active
        keyboardCopyModeBadgeView.layer?.cornerRadius = 18
        keyboardCopyModeBadgeView.layer?.masksToBounds = true
        keyboardCopyModeBadgeView.layer?.borderWidth = 1
        keyboardCopyModeBadgeView.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        keyboardCopyModeBadgeView.alphaValue = 0.97
        keyboardCopyModeBadgeIconView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeIconView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: 13,
            weight: .regular,
            scale: .medium
        )
        keyboardCopyModeBadgeIconView.image = NSImage(
            systemSymbolName: "keyboard.badge.ellipsis",
            accessibilityDescription: terminalKeyTableIndicatorAccessibilityLabel
        )
        keyboardCopyModeBadgeIconView.contentTintColor = NSColor.secondaryLabelColor
        keyboardCopyModeBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeLabel.textColor = NSColor.labelColor
        keyboardCopyModeBadgeLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        keyboardCopyModeBadgeLabel.lineBreakMode = .byTruncatingTail
        keyboardCopyModeBadgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        keyboardCopyModeBadgeLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        keyboardCopyModeBadgeContainerView.addSubview(keyboardCopyModeBadgeView)
        keyboardCopyModeBadgeView.addSubview(keyboardCopyModeBadgeIconView)
        keyboardCopyModeBadgeView.addSubview(keyboardCopyModeBadgeLabel)
        NSLayoutConstraint.activate([
            keyboardCopyModeBadgeView.topAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.topAnchor),
            keyboardCopyModeBadgeView.bottomAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.bottomAnchor),
            keyboardCopyModeBadgeView.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.leadingAnchor),
            keyboardCopyModeBadgeView.trailingAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.trailingAnchor),
            keyboardCopyModeBadgeView.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            keyboardCopyModeBadgeIconView.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeView.leadingAnchor, constant: 12),
            keyboardCopyModeBadgeIconView.centerYAnchor.constraint(equalTo: keyboardCopyModeBadgeView.centerYAnchor),
            keyboardCopyModeBadgeIconView.widthAnchor.constraint(equalToConstant: 18),
            keyboardCopyModeBadgeIconView.heightAnchor.constraint(equalToConstant: 18),
            keyboardCopyModeBadgeLabel.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeIconView.trailingAnchor, constant: 7),
            keyboardCopyModeBadgeLabel.trailingAnchor.constraint(equalTo: keyboardCopyModeBadgeView.trailingAnchor, constant: -14),
            keyboardCopyModeBadgeLabel.topAnchor.constraint(equalTo: keyboardCopyModeBadgeView.topAnchor, constant: 8),
            keyboardCopyModeBadgeLabel.bottomAnchor.constraint(equalTo: keyboardCopyModeBadgeView.bottomAnchor, constant: -8),
        ])
        keyboardCopyModeBadgeContainerView.isHidden = true
        addSubview(keyboardCopyModeBadgeContainerView)
        NSLayoutConstraint.activate([
            keyboardCopyModeBadgeContainerView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            keyboardCopyModeBadgeContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])

        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.handleScrollChange()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = true
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = false
            // Final scroll position check to update userScrolledAwayFromBottom state
            self?.handleLiveScroll()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.handleLiveScroll()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateScrollbar,
            object: surfaceView,
            queue: .main
        ) { [weak self] notification in
            self?.handleScrollbarUpdate(notification)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttySearchFocus,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let surface = notification.object as? TerminalSurface,
                  surface === self.surfaceView.terminalSurface else { return }
            self.searchFocusTarget = .searchField
            // Explicitly unfocus the terminal so the cursor stops blinking
            // when the search field takes over.
            surface.setFocus(false)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateCellSize,
            object: surfaceView,
            queue: .main
        ) { [weak self] _ in
            self?.synchronizeScrollView()
            // A zoom changes the grid and leaves the pixel size alone, so nothing else says so.
            MainActor.assumeIsolated { self?.surfaceView.terminalSurface?.gridMayHaveChanged() }
        })

        // AppKit retiles the scroll view when the Mac's scroll bars change, and lays out nothing above it.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.needsLayout = true
        })
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
#if DEBUG
        dlog(
            "surface.hosted.deinit surface=\(debugSurfaceId?.uuidString.prefix(5) ?? "nil") " +
            "inWindow=\(window != nil ? 1 : 0) hasSuperview=\(superview != nil ? 1 : 0) " +
            "hidden=\(isHidden ? 1 : 0) frame=\(String(format: "%.1fx%.1f", frame.width, frame.height))"
        )
#endif
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        deferredSearchOverlayMutationWorkItem?.cancel()
        dropZoneOverlayView.removeFromSuperview()
        cancelFocusRequest()
    }

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsetsZero }

    // Avoid stealing focus on scroll; focus is managed explicitly by the surface view.
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        synchronizeGeometryAndContent()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard activeDropZone != nil || pendingDropZone != nil else { return }
        attachDropZoneOverlayIfNeeded()
        if let zone = activeDropZone ?? pendingDropZone {
            applyDropZoneOverlayFrame(dropZoneOverlayFrame(for: zone, in: bounds.size))
        }
    }

    /// Reconcile AppKit geometry with ghostty surface geometry synchronously.
    /// Used after split topology mutations (close/split) to prevent a stale one-frame
    /// IOSurface size from being presented after pane expansion.
    @discardableResult
    func reconcileGeometryNow() -> Bool {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.reconcileGeometryNow()
            }
            return false
        }

        return synchronizeGeometryAndContent()
    }

    /// Request an immediate terminal redraw after geometry updates so stale IOSurface
    /// contents do not remain stretched during live resize churn.
    func refreshSurfaceNow(reason: String = "portal.refreshSurfaceNow") {
        surfaceView.terminalSurface?.forceRefresh(reason: reason)
    }

    @discardableResult
    private func synchronizeGeometryAndContent() -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let previousSurfaceSize = surfaceView.frame.size
        _ = setFrameIfNeeded(backgroundView, to: bounds)
        _ = setFrameIfNeeded(scrollView, to: bounds)
        let targetSize = scrollView.bounds.size
#if DEBUG
        logLayoutDuringActiveDrag(targetSize: targetSize)
#endif
        let targetSurfaceFrame = CGRect(origin: surfaceView.frame.origin, size: terminalSize())
        _ = setFrameIfNeeded(surfaceView, to: targetSurfaceFrame)
        let targetDocumentFrame = CGRect(
            origin: documentView.frame.origin,
            size: CGSize(width: scrollView.bounds.width, height: documentView.frame.height)
        )
        _ = setFrameIfNeeded(documentView, to: targetDocumentFrame)
        _ = setFrameIfNeeded(inactiveOverlayView, to: bounds)
        if let zone = activeDropZone {
            attachDropZoneOverlayIfNeeded()
            _ = setFrameIfNeeded(
                dropZoneOverlayView,
                to: dropZoneOverlayFrame(for: zone, in: bounds.size)
            )
        }
        if let pending = pendingDropZone,
           bounds.width > 2,
           bounds.height > 2 {
            pendingDropZone = nil
#if DEBUG
            let frame = dropZoneOverlayFrame(for: pending, in: bounds.size)
            logDropZoneOverlay(event: "flushPending", zone: pending, frame: frame)
#endif
            // Reuse the normal show/update path so deferred overlays get the
            // same initial animation as direct drop-zone activation.
            setDropZoneOverlay(zone: pending)
        }
        _ = setFrameIfNeeded(notificationRingOverlayView, to: bounds)
        _ = setFrameIfNeeded(flashOverlayView, to: bounds)
        if let overlay = searchOverlayHostingView {
            _ = setFrameIfNeeded(overlay, to: bounds)
        }
        if let banner = flagBannerHostingView {
            _ = setFrameIfNeeded(banner, to: flagBannerFrame())
        }
        if let bar = evaporationBarView {
            _ = setFrameIfNeeded(bar, to: evaporationBarFrame())
        }
        // NSScrollView can defer clip-view/content-size updates until its own layout pass,
        // which makes interactive width changes arrive a queue turn late on Sequoia.
        scrollView.layoutSubtreeIfNeeded()
        updateNotificationRingPath()
        updateFlashPath(style: .standardFocus)
        synchronizeScrollView()
        synchronizeSurfaceView()
        let didCoreSurfaceChange = synchronizeCoreSurface()
        return !sizeApproximatelyEqual(previousSurfaceSize, targetSurfaceFrame.size) || didCoreSurfaceChange
    }

    private func flagBannerFrame() -> CGRect {
        let horizontalInset: CGFloat = 8
        let height: CGFloat = 30
        return CGRect(
            x: horizontalInset,
            y: max(8, bounds.height - height - 8),
            width: max(0, bounds.width - horizontalInset * 2),
            height: height
        )
    }

    private func evaporationBarFrame() -> CGRect {
        FlagEvaporationBarView.topEdgeFrame(in: bounds, flipped: isFlipped)
    }

    /// C11H-330: start the evaporation bar's sweep along the top edge. Additive
    /// like the flag banner: it floats over terminal pixels and never changes
    /// the scroll, document or surface geometry.
    func startEvaporationBar(color: NSColor, duration: TimeInterval, elapsed: TimeInterval) {
        fadeFlagBannerOnNextRemoval = false
        evaporationBarGeneration &+= 1
        let bar: FlagEvaporationBarView
        if let existing = evaporationBarView {
            bar = existing
        } else {
            bar = FlagEvaporationBarView(frame: evaporationBarFrame())
            bar.autoresizingMask = [.width, .minYMargin]
            evaporationBarView = bar
            if let searchOverlayHostingView {
                addSubview(bar, positioned: .below, relativeTo: searchOverlayHostingView)
            } else if let paneInteractionOverlay {
                addSubview(bar, positioned: .below, relativeTo: paneInteractionOverlay)
            } else {
                addSubview(bar, positioned: .above, relativeTo: flashOverlayView)
            }
        }
        _ = setFrameIfNeeded(bar, to: evaporationBarFrame())
        bar.start(color: color, duration: duration, elapsed: elapsed)
    }

    /// Empty the bar at once: focus left, or the flag changed under it.
    func cancelEvaporationBar() {
        fadeFlagBannerOnNextRemoval = false
        evaporationBarGeneration &+= 1
        evaporationBarView?.cancel()
    }

    /// The next flag removal is an evaporation: fade the banner and the full bar.
    func prepareEvaporationFade() {
        fadeFlagBannerOnNextRemoval = true
    }

    private func fadeOutEvaporatedFlag() {
        fadeFlagBannerOnNextRemoval = false
        let banner = flagBannerHostingView
        let bar = evaporationBarView
        let generation = evaporationBarGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = FlagEvaporationBarView.fadeDuration
            banner?.animator().alphaValue = 0
            bar?.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                banner?.removeFromSuperview()
                // A run that started during the fade keeps its bar.
                guard let self, self.evaporationBarGeneration == generation else { return }
                bar?.cancel()
            }
        })
    }

    /// Portal-owned, additive flag banner. Its frame floats over terminal
    /// pixels and never changes the scroll/document/surface geometry.
    func updateFlagBanner() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.updateFlagBanner() }
            return
        }
        guard let terminalSurface = surfaceView.terminalSurface else { return }
        let snapshot = PanelAttentionIndex.shared.snapshot(
            workspaceId: terminalSurface.workspaceId,
            surfaceId: terminalSurface.id
        )
        guard let reason = snapshot.flagReason else {
            if fadeFlagBannerOnNextRemoval {
                fadeOutEvaporatedFlag()
            } else {
                flagBannerHostingView?.removeFromSuperview()
            }
            flagBannerHostingView = nil
            return
        }
        fadeFlagBannerOnNextRemoval = false

        let root = PanelFlagBanner(reason: reason, kind: snapshot.flagKind) { [weak self, weak terminalSurface] in
            guard let self, let terminalSurface else { return }
            _ = try? PanelAttentionService.shared.lower(
                workspaceId: terminalSurface.workspaceId,
                surfaceId: terminalSurface.id,
                by: .operator
            )
            self.moveFocus()
        }
        if let banner = flagBannerHostingView {
            banner.rootView = root
            _ = setFrameIfNeeded(banner, to: flagBannerFrame())
            return
        }

        let banner = NSHostingView(rootView: root)
        banner.frame = flagBannerFrame()
        banner.autoresizingMask = [.width, .minYMargin]
        flagBannerHostingView = banner
        // Search remains above the banner and pane interaction remains modal;
        // notification/flash rings stay below so every overlay is operable.
        if let searchOverlayHostingView {
            addSubview(banner, positioned: .below, relativeTo: searchOverlayHostingView)
        } else if let paneInteractionOverlay {
            addSubview(banner, positioned: .below, relativeTo: paneInteractionOverlay)
        } else {
            addSubview(banner, positioned: .above, relativeTo: flashOverlayView)
        }
    }

    @discardableResult
    private func setFrameIfNeeded(_ view: NSView, to frame: CGRect) -> Bool {
        guard !Self.rectApproximatelyEqual(view.frame, frame) else { return false }
        view.frame = frame
        return true
    }

    private func sizeApproximatelyEqual(_ lhs: CGSize, _ rhs: CGSize, epsilon: CGFloat = 0.0001) -> Bool {
        abs(lhs.width - rhs.width) <= epsilon && abs(lhs.height - rhs.height) <= epsilon
    }

    private func pointApproximatelyEqual(_ lhs: CGPoint, _ rhs: CGPoint, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.x - rhs.x) <= epsilon && abs(lhs.y - rhs.y) <= epsilon
    }

    private func dropZoneOverlayContainerView() -> NSView {
        superview ?? self
    }

    private func attachDropZoneOverlayIfNeeded() {
        // Keep the hover indicator outside the hosted terminal subtree so it stays purely additive
        // and cannot invalidate the scroll/surface layout that Ghostty renders into.
        let container = dropZoneOverlayContainerView()
        if dropZoneOverlayView.superview !== container {
            dropZoneOverlayView.removeFromSuperview()
            if container === self {
                addSubview(dropZoneOverlayView, positioned: .above, relativeTo: nil)
            } else {
                container.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: self)
            }
#if DEBUG
            logDropZoneOverlay(event: "attach", zone: activeDropZone ?? pendingDropZone, frame: dropZoneOverlayView.frame)
#endif
            return
        }

        guard container !== self else { return }
        guard let hostedIndex = container.subviews.firstIndex(of: self),
              let overlayIndex = container.subviews.firstIndex(of: dropZoneOverlayView),
              overlayIndex <= hostedIndex else { return }
        container.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: self)
    }

    private func applyDropZoneOverlayFrame(_ frame: CGRect) {
        if Self.rectApproximatelyEqual(dropZoneOverlayView.frame, frame) { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropZoneOverlayView.frame = frame
        CATransaction.commit()
    }

#if DEBUG
    private static func isDragMouseEvent(_ eventType: NSEvent.EventType?) -> Bool {
        switch eventType {
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private func hasActiveDragLoggingContext() -> Bool {
        let pasteboardTypes = NSPasteboard(name: .drag).types
        let hasTabDrag = pasteboardTypes?.contains(Self.panelTransferPasteboardType) == true
        let hasSidebarDrag = pasteboardTypes?.contains(Self.sidebarWorkspaceReorderPasteboardType) == true
        let eventType = NSApp.currentEvent?.type
        return activeDropZone != nil ||
            pendingDropZone != nil ||
            ((hasTabDrag || hasSidebarDrag) && Self.isDragMouseEvent(eventType))
    }

    private func logDragGeometryChange(event: String, old: CGPoint, new: CGPoint) {
        guard hasActiveDragLoggingContext() else { return }

        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        let signature =
            "\(event)|\(surface)|\(String(format: "%.1f,%.1f", old.x, old.y))|" +
            "\(String(format: "%.1f,%.1f", new.x, new.y))|\(overlaySuperviewClass)|\(dropZoneOverlayView.isHidden ? 1 : 0)"
        guard lastDragGeometryLogSignature != signature else { return }
        lastDragGeometryLogSignature = signature
        dlog(
            "terminal.dragGeometry event=\(event) surface=\(surface) " +
            "old=\(String(format: "%.1f,%.1f", old.x, old.y)) " +
            "new=\(String(format: "%.1f,%.1f", new.x, new.y)) " +
            "overlaySuper=\(overlaySuperviewClass) " +
            "overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "overlayHidden=\(dropZoneOverlayView.isHidden ? 1 : 0)"
        )
    }

    private func logLayoutDuringActiveDrag(targetSize: CGSize) {
        let pasteboardTypes = NSPasteboard(name: .drag).types
        let hasTabDrag = pasteboardTypes?.contains(Self.panelTransferPasteboardType) == true
        let hasSidebarDrag = pasteboardTypes?.contains(Self.sidebarWorkspaceReorderPasteboardType) == true
        let eventType = NSApp.currentEvent?.type
        let hasActiveDrag =
            activeDropZone != nil ||
            pendingDropZone != nil ||
            ((hasTabDrag || hasSidebarDrag) && Self.isDragMouseEvent(eventType))
        guard hasActiveDrag else { return }

        dragLayoutLogSequence &+= 1
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let activeZone = activeDropZone.map { String(describing: $0) } ?? "none"
        let pendingZone = pendingDropZone.map { String(describing: $0) } ?? "none"
        let event = eventType.map { String(describing: $0) } ?? "nil"
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "terminal.layout.drag surface=\(surface) seq=\(dragLayoutLogSequence) " +
            "activeZone=\(activeZone) pendingZone=\(pendingZone) " +
            "hasTabDrag=\(hasTabDrag ? 1 : 0) hasSidebarDrag=\(hasSidebarDrag ? 1 : 0) " +
            "event=\(event) inWindow=\(window != nil ? 1 : 0) " +
            "overlaySuper=\(overlaySuperviewClass) overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "scrollOrigin=\(String(format: "%.1f,%.1f", scrollView.contentView.bounds.origin.x, scrollView.contentView.bounds.origin.y)) " +
            "surfaceOrigin=\(String(format: "%.1f,%.1f", surfaceView.frame.origin.x, surfaceView.frame.origin.y)) " +
            "bounds=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
            "target=\(String(format: "%.1fx%.1f", targetSize.width, targetSize.height))"
        )
    }
#endif

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        guard let window else { return }
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let searchActive = self.surfaceView.terminalSurface?.searchState != nil
#if DEBUG
            dlog("find.window.didBecomeKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) focusTarget=\(self.searchFocusTarget) firstResponder=\(String(describing: self.window?.firstResponder))")
#endif
            self.scheduleAutomaticFirstResponderApply(reason: "didBecomeKey")
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, let window = self.window else { return }
            // Cmd-Tab can prevent Ghostty from receiving the modifier release.
            self.surfaceView.updatePanelLinkPreview("")
            let searchActive = self.surfaceView.terminalSurface?.searchState != nil
            // Losing key window does not always trigger first-responder resignation, so force
            // the focused terminal view to yield responder to keep Ghostty cursor/focus state in sync.
            if let fr = window.firstResponder as? NSView,
               fr === self.surfaceView || fr.isDescendant(of: self.surfaceView) {
#if DEBUG
                dlog("find.window.didResignKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) resigningFirstResponder")
#endif
                window.makeFirstResponder(nil)
            } else {
#if DEBUG
                dlog("find.window.didResignKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) firstResponder=\(String(describing: window.firstResponder)) (not terminal, skipping)")
#endif
            }
        })
        if window.isKeyWindow {
            scheduleAutomaticFirstResponderApply(reason: "viewDidMoveToWindow")
        }
    }

    func attachSurface(_ terminalSurface: TerminalSurface) {
        surfaceView.attachSurface(terminalSurface)
    }

    func setFocusHandler(_ handler: (() -> Void)?) {
        guard let handler else {
            surfaceView.onFocus = nil
            return
        }
        surfaceView.onFocus = { [weak self] in
            // When the terminal surface gains focus (click, tab, etc.), update the
            // search focus target so window reactivation restores terminal focus.
            if self?.surfaceView.terminalSurface?.searchState != nil {
                self?.searchFocusTarget = .terminal
            }
            handler()
        }
    }

    func beginFindEscapeSuppression() {
        surfaceView.beginFindEscapeSuppression()
    }

    func setTriggerFlashHandler(_ handler: (() -> Void)?) {
        surfaceView.onTriggerFlash = handler
    }

    func setBackgroundColor(_ color: NSColor) {
        guard let layer = backgroundView.layer else { return }
        let fillColor = Self.panelBackgroundFillColor(for: color)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = fillColor.cgColor
        layer.isOpaque = fillColor.alphaComponent >= 1.0
        CATransaction.commit()
    }

    func setInactiveOverlay(color: NSColor, opacity: CGFloat, visible: Bool) {
        let clampedOpacity = max(0, min(1, opacity))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactiveOverlayView.layer?.backgroundColor = color.withAlphaComponent(clampedOpacity).cgColor
        inactiveOverlayView.isHidden = !(visible && clampedOpacity > 0.0001)
        CATransaction.commit()
    }

    func setNotificationRing(visible: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setNotificationRing(visible: visible)
            }
            return
        }

        let targetHidden = !visible
        let targetOpacity: Float = visible ? 1 : 0
        guard notificationRingOverlayView.isHidden != targetHidden ||
                notificationRingLayer.opacity != targetOpacity else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        notificationRingOverlayView.isHidden = targetHidden
        notificationRingLayer.opacity = targetOpacity
        CATransaction.commit()
    }

    private func cancelDeferredSearchOverlayMutation() {
        deferredSearchOverlayMutationWorkItem?.cancel()
        deferredSearchOverlayMutationWorkItem = nil
    }

    private func scheduleDeferredSearchOverlayMutation(
        generation: UInt64,
        _ mutation: @escaping () -> Void
    ) {
        cancelDeferredSearchOverlayMutation()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.searchOverlayMutationGeneration == generation else { return }
            self.deferredSearchOverlayMutationWorkItem = nil
            mutation()
        }
        deferredSearchOverlayMutationWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    private func updateKeyboardCopyModeBadgeZOrder(relativeTo overlay: NSView?) {
        guard !keyboardCopyModeBadgeContainerView.isHidden else { return }
        if let overlay, overlay.superview === self {
            addSubview(keyboardCopyModeBadgeContainerView, positioned: .above, relativeTo: overlay)
        } else {
            addSubview(keyboardCopyModeBadgeContainerView, positioned: .above, relativeTo: nil)
        }
    }

    private func makeSearchOverlayRootView(
        terminalSurface: TerminalSurface,
        searchState: TerminalSurface.SearchState
    ) -> PanelSearchOverlay {
        PanelSearchOverlay(
            workspaceId: terminalSurface.workspaceId,
            surfaceId: terminalSurface.id,
            searchState: searchState,
            onMoveFocusToTerminal: { [weak self] in
                self?.searchFocusTarget = .terminal
                self?.moveFocus()
            },
            onNavigateSearch: { [weak terminalSurface] action in
                _ = terminalSurface?.performBindingAction(action)
            },
            onFieldDidFocus: { [weak self, weak terminalSurface] in
                self?.searchFocusTarget = .searchField
                terminalSurface?.setFocus(false)
            },
            onClose: { [weak self, weak terminalSurface] in
                terminalSurface?.searchState = nil
                self?.moveFocus()
            }
        )
    }

    private func findEditableSearchField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        for subview in view.subviews {
            if let field = findEditableSearchField(in: subview) {
                return field
            }
        }
        return nil
    }

    private func requestMountedSearchFieldFocus(
        generation: UInt64,
        force: Bool,
        attemptsRemaining: Int = 4
    ) {
        guard searchOverlayMutationGeneration == generation else { return }
        guard force || searchFocusTarget == .searchField else { return }
        guard let overlay = searchOverlayHostingView,
              overlay.superview === self,
              let window,
              window.isKeyWindow else { return }

        guard let field = findEditableSearchField(in: overlay) else {
            guard attemptsRemaining > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                self?.requestMountedSearchFieldFocus(
                    generation: generation,
                    force: force,
                    attemptsRemaining: attemptsRemaining - 1
                )
            }
            return
        }

        let firstResponder = window.firstResponder
        let alreadyFocused = firstResponder === field ||
            field.currentEditor() != nil ||
            ((firstResponder as? NSTextView)?.delegate as? NSTextField) === field
        guard !alreadyFocused else { return }

        surfaceView.terminalSurface?.setFocus(false)
        let result = window.makeFirstResponder(field)
#if DEBUG
        dlog(
            "find.mountedFieldFocus surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "result=\(result ? 1 : 0) attemptsRemaining=\(attemptsRemaining) " +
            "firstResponder=\(String(describing: window.firstResponder))"
        )
#endif
        guard !result, attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.requestMountedSearchFieldFocus(
                generation: generation,
                force: force,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }

    /// Attach the pane-interaction overlay for this panel. The host lives inside
    /// this portal-hosted AppKit view so it sits above the Ghostty surface
    /// (SwiftUI panel-level overlays fall behind the portal-hosted terminal).
    /// A moved terminal keeps this scroll view; the overlay has to follow the
    /// runtime passed in, or the card watches the workspace the panel left.
    func attachPaneInteraction(runtime: AreaInteractionRuntime, panelId: UUID) {
        paneInteractionOverlay = PaneInteractionOverlaySlot.attach(
            existing: paneInteractionOverlay,
            to: self,
            runtime: runtime,
            panelId: panelId,
            workspaceId: surfaceView.terminalSurface?.workspaceId
        )
    }

    /// True while a pane interaction is currently presented on this panel. Callers
    /// that steer terminal first responder / Ghostty focus must honor this gate.
    /// The PaneInteractionOverlayHost flips `isHidden` from its runtime.$active
    /// subscription, so this reflects the authoritative presentation state.
    var isPaneInteractionSuppressingFocus: Bool {
        guard let overlay = paneInteractionOverlay else { return false }
        return !overlay.isHidden
    }

    /// Single choke point for routing AppKit first responder to the terminal surface.
    /// When a pane interaction is active on this panel, focus is suppressed — the
    /// overlay owns keyboard input. All call sites that previously called
    /// `window.makeFirstResponder(surfaceView)` directly must route through this
    /// helper so the invariant is enforced at one gate (plan §4.7).
    @discardableResult
    func safeMakeTerminalFirstResponder(reason: String) -> Bool {
        if isPaneInteractionSuppressingFocus {
            _ = paneInteractionOverlay?.requestKeyboardFocus(reason: "suppressTerminalFocus.\(reason)")
#if DEBUG
            let surfaceShort = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
            dlog("focus.suppressed surface=\(surfaceShort) reason=\(reason)")
#endif
            return false
        }
        guard let window else { return false }
        return window.makeFirstResponder(surfaceView)
    }

    func setSearchOverlay(searchState: TerminalSurface.SearchState?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setSearchOverlay(searchState: searchState)
            }
            return
        }

        searchOverlayMutationGeneration &+= 1
        let mutationGeneration = searchOverlayMutationGeneration

        // Layering contract: keep terminal Cmd+F UI inside this portal-hosted AppKit view.
        // SwiftUI panel-level overlays can fall behind portal-hosted terminal surfaces.
        guard let terminalSurface = surfaceView.terminalSurface,
              let searchState else {
            let hadOverlay = searchOverlayHostingView != nil
            lastSearchOverlayStateID = nil
            searchFocusTarget = .searchField
            guard hadOverlay else {
                cancelDeferredSearchOverlayMutation()
                return
            }
#if DEBUG
            dlog("find.setSearchOverlay REMOVE surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") hadOverlay=\(hadOverlay)")
#endif
            scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self] in
                self?.searchOverlayHostingView?.removeFromSuperview()
                self?.searchOverlayHostingView = nil
            }
            return
        }

        let searchStateID = ObjectIdentifier(searchState)
        if let overlay = searchOverlayHostingView,
           lastSearchOverlayStateID == searchStateID,
           overlay.superview === self {
            cancelDeferredSearchOverlayMutation()
            _ = setFrameIfNeeded(overlay, to: bounds)
            updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            return
        }

        let hadOverlay = searchOverlayHostingView != nil
#if DEBUG
        dlog("find.setSearchOverlay MOUNT surface=\(terminalSurface.id.uuidString.prefix(5)) existingOverlay=\(hadOverlay ? "yes(update)" : "no(create)")")
#endif

        let rootView = makeSearchOverlayRootView(
            terminalSurface: terminalSurface,
            searchState: searchState
        )

        if let overlay = searchOverlayHostingView {
            overlay.rootView = rootView
            lastSearchOverlayStateID = searchStateID
            if overlay.superview !== self {
                scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self, weak overlay] in
                    guard let self, let overlay else { return }
                    overlay.removeFromSuperview()
                    overlay.frame = self.bounds
                    overlay.autoresizingMask = [.width, .height]
                    self.addSubview(overlay)
                    self.updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
                    self.requestMountedSearchFieldFocus(
                        generation: mutationGeneration,
                        force: false
                    )
                }
                return
            }
            cancelDeferredSearchOverlayMutation()
            _ = setFrameIfNeeded(overlay, to: bounds)
            updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            return
        }

        searchFocusTarget = .searchField
        let overlay = NSHostingView(rootView: rootView)
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        searchOverlayHostingView = overlay
        lastSearchOverlayStateID = searchStateID
        scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self, weak overlay] in
            guard let self, let overlay else { return }
            guard self.searchOverlayHostingView === overlay else { return }
            overlay.removeFromSuperview()
            overlay.frame = self.bounds
            overlay.autoresizingMask = [.width, .height]
            self.addSubview(overlay)
            self.updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            self.requestMountedSearchFieldFocus(
                generation: mutationGeneration,
                force: true
            )
        }
    }

    func syncKeyStateIndicator(text: String?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.syncKeyStateIndicator(text: text)
            }
            return
        }

        if let text, !text.isEmpty {
            keyboardCopyModeBadgeLabel.stringValue = text
            keyboardCopyModeBadgeIconView.setAccessibilityLabel(text)
            let needsReorder = keyboardCopyModeBadgeContainerView.isHidden
                || keyboardCopyModeBadgeContainerView.superview !== self
                || subviews.last !== keyboardCopyModeBadgeContainerView
            keyboardCopyModeBadgeContainerView.isHidden = false
            if needsReorder {
                updateKeyboardCopyModeBadgeZOrder(relativeTo: searchOverlayHostingView)
            }
            return
        }

        keyboardCopyModeBadgeIconView.setAccessibilityLabel(terminalKeyTableIndicatorAccessibilityLabel)
        keyboardCopyModeBadgeContainerView.isHidden = true
    }

    private func dropZoneOverlayFrame(for zone: DropZone, in size: CGSize) -> CGRect {
        let padding: CGFloat = 4
        let localFrame: CGRect
        switch zone {
        case .center:
            localFrame = CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height - padding * 2)
        case .left:
            localFrame = CGRect(x: padding, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .right:
            localFrame = CGRect(x: size.width / 2, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .top:
            localFrame = CGRect(x: padding, y: size.height / 2, width: size.width - padding * 2, height: size.height / 2 - padding)
        case .bottom:
            localFrame = CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height / 2 - padding)
        }

        let container = dropZoneOverlayView.superview ?? superview
        guard let container, container !== self else { return localFrame }
        return container.convert(localFrame, from: self)
    }

    private static func rectApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= epsilon &&
            abs(lhs.origin.y - rhs.origin.y) <= epsilon &&
            abs(lhs.size.width - rhs.size.width) <= epsilon &&
            abs(lhs.size.height - rhs.size.height) <= epsilon
    }

    func setDropZoneOverlay(zone: DropZone?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setDropZoneOverlay(zone: zone)
            }
            return
        }

        if let zone, (bounds.width <= 2 || bounds.height <= 2) {
            pendingDropZone = zone
#if DEBUG
            logDropZoneOverlay(event: "deferZeroBounds", zone: zone, frame: nil)
#endif
            return
        }

        let previousZone = activeDropZone
        activeDropZone = zone
        pendingDropZone = nil

        if let zone {
#if DEBUG
            if window == nil {
                logDropZoneOverlay(event: "showNoWindow", zone: zone, frame: nil)
            }
#endif
            attachDropZoneOverlayIfNeeded()
            let targetFrame = dropZoneOverlayFrame(for: zone, in: bounds.size)
            let previousFrame = dropZoneOverlayView.frame
            let isSameFrame = Self.rectApproximatelyEqual(previousFrame, targetFrame)
            let needsFrameUpdate = !isSameFrame
            let zoneChanged = previousZone != zone

            if !dropZoneOverlayView.isHidden && !needsFrameUpdate && !zoneChanged {
                return
            }

            dropZoneOverlayAnimationGeneration &+= 1
            dropZoneOverlayView.layer?.removeAllAnimations()

            if dropZoneOverlayView.isHidden {
                applyDropZoneOverlayFrame(targetFrame)
                dropZoneOverlayView.alphaValue = 0
                dropZoneOverlayView.isHidden = false
#if DEBUG
                recordDropOverlayShowAnimation()
#endif
#if DEBUG
                logDropZoneOverlay(event: "show", zone: zone, frame: targetFrame)
#endif

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    dropZoneOverlayView.animator().alphaValue = 1
                } completionHandler: { [weak self] in
#if DEBUG
                    guard let self else { return }
                    guard self.activeDropZone == zone else { return }
                    self.logDropZoneOverlay(event: "showComplete", zone: zone, frame: targetFrame)
#endif
                }
                return
            }

#if DEBUG
            if needsFrameUpdate || zoneChanged {
                logDropZoneOverlay(event: "update", zone: zone, frame: targetFrame)
            }
#endif
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if needsFrameUpdate {
                    dropZoneOverlayView.animator().frame = targetFrame
                }
                if dropZoneOverlayView.alphaValue < 1 {
                    dropZoneOverlayView.animator().alphaValue = 1
                }
            }
        } else {
            guard !dropZoneOverlayView.isHidden else { return }
            dropZoneOverlayAnimationGeneration &+= 1
            let animationGeneration = dropZoneOverlayAnimationGeneration
            dropZoneOverlayView.layer?.removeAllAnimations()
#if DEBUG
            logDropZoneOverlay(event: "hide", zone: nil, frame: nil)
#endif

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                dropZoneOverlayView.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self else { return }
                guard self.dropZoneOverlayAnimationGeneration == animationGeneration else { return }
                guard self.activeDropZone == nil else { return }
                self.dropZoneOverlayView.isHidden = true
                self.dropZoneOverlayView.alphaValue = 1
#if DEBUG
                self.logDropZoneOverlay(event: "hideComplete", zone: nil, frame: nil)
#endif
            }
        }
    }

#if DEBUG
    private func logDropZoneOverlay(event: String, zone: DropZone?, frame: CGRect?) {
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let zoneText = zone.map { String(describing: $0) } ?? "none"
        let boundsText = String(format: "%.1fx%.1f", bounds.width, bounds.height)
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        let scrollOriginText = String(
            format: "%.1f,%.1f",
            scrollView.contentView.bounds.origin.x,
            scrollView.contentView.bounds.origin.y
        )
        let surfaceOriginText = String(
            format: "%.1f,%.1f",
            surfaceView.frame.origin.x,
            surfaceView.frame.origin.y
        )
        let frameText: String
        if let frame {
            frameText = String(
                format: "%.1f,%.1f %.1fx%.1f",
                frame.origin.x, frame.origin.y, frame.width, frame.height
            )
        } else {
            frameText = "-"
        }
        let signature =
            "\(event)|\(surface)|\(zoneText)|\(boundsText)|\(frameText)|\(overlaySuperviewClass)|" +
            "\(scrollOriginText)|\(surfaceOriginText)|\(dropZoneOverlayView.isHidden ? 1 : 0)"
        guard lastDropZoneOverlayLogSignature != signature else { return }
        lastDropZoneOverlayLogSignature = signature
        dlog(
            "terminal.dropOverlay event=\(event) surface=\(surface) zone=\(zoneText) " +
            "hidden=\(dropZoneOverlayView.isHidden ? 1 : 0) bounds=\(boundsText) frame=\(frameText) " +
            "overlaySuper=\(overlaySuperviewClass) overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "scrollOrigin=\(scrollOriginText) surfaceOrigin=\(surfaceOriginText)"
        )
    }
#endif

    func triggerFlash(style: FlashStyle = .standardFocus) {
        triggerFlash(style: style, appearance: FlashAppearance.current(envelope: .paneRing))
    }

    /// CMUX-10: variant that re-tints the flash layer with a per-call color
    /// before firing the animation. Color is applied off the layer's
    /// presentation tree (sublayer property), not via a redraw of the surface,
    /// so this stays out of the typing hot path.
    func triggerFlash(style: FlashStyle, appearance: FlashAppearance) {
        // Native link selection already deferred once to restore its target.
        // Main-thread callers can install the layer animation in that turn.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.triggerFlash(style: style, appearance: appearance)
            }
            return
        }
#if DEBUG
        if let surfaceId = self.surfaceView.terminalSurface?.id {
            Self.recordFlash(for: surfaceId)
        }
#endif
        self.updateFlashPath(style: style)
        self.flashLayer.removeAllAnimations()
        self.flashLayer.opacity = 0
        self.flashLayer.strokeColor = appearance.color.cgColor
        self.flashLayer.shadowColor = appearance.color.cgColor
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = FocusFlashPattern.values.map { NSNumber(value: $0) }
        animation.keyTimes = FocusFlashPattern.keyTimes.map { NSNumber(value: $0) }
        animation.duration = FocusFlashPattern.duration
        animation.timingFunctions = FocusFlashPattern.curves.map { curve in
            switch curve {
            case .easeIn:
                return CAMediaTimingFunction(name: .easeIn)
            case .easeOut:
                return CAMediaTimingFunction(name: .easeOut)
            }
        }
        self.flashLayer.add(animation, forKey: "c11.flash")
    }

    func setVisibleInUI(_ visible: Bool) {
        let wasVisible = surfaceView.isVisibleInUI
        surfaceView.setVisibleInUI(visible)
        isHidden = !visible
#if DEBUG
        if wasVisible != visible {
            let transition = "\(wasVisible ? 1 : 0)->\(visible ? 1 : 0)"
            let suffix = debugVisibilityStateSuffix(transition: transition)
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.visible",
                suffix: suffix
            )
        }
#endif
        if wasVisible != visible {
            NotificationCenter.default.post(
                name: .terminalPortalVisibilityDidChange,
                object: self,
                userInfo: [
                    GhosttyNotificationKey.surfaceId: surfaceView.terminalSurface?.id as Any,
                    GhosttyNotificationKey.workspaceId: surfaceView.workspaceId as Any
                ]
            )
        }
        if !visible {
            // If we were focused, yield first responder.
            if let window, let fr = window.firstResponder as? NSView,
               fr === surfaceView || fr.isDescendant(of: surfaceView) {
                window.makeFirstResponder(nil)
            }
        } else {
            scheduleAutomaticFirstResponderApply(reason: "setVisibleInUI")
        }
    }

    var debugPortalVisibleInUI: Bool {
        surfaceView.isVisibleInUI
    }

    var debugPortalActive: Bool {
        isActive
    }

    var debugPortalFrameInWindow: CGRect {
        guard uiWindow != nil else { return .zero }
        return convert(bounds, to: nil)
    }

    func setActive(_ active: Bool) {
        let wasActive = isActive
        isActive = active
#if DEBUG
        if wasActive != active {
            let transition = "\(wasActive ? 1 : 0)->\(active ? 1 : 0)"
            let suffix = debugVisibilityStateSuffix(transition: transition)
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.active",
                suffix: suffix
            )
        }
#endif
        if active {
            scheduleAutomaticFirstResponderApply(reason: "setActive")
        } else {
            resignOwnedFirstResponderIfNeeded(reason: "setActive(false)")
        }
    }

#if DEBUG
    private func debugLogWorkspaceSwitchTiming(event: String, suffix: String) {
        guard let snapshot = AppDelegate.shared?.workspaceManager?.debugCurrentWorkspaceSwitchSnapshot() else {
            dlog("\(event) id=none \(suffix)")
            return
        }
        let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
        dlog("\(event) id=\(snapshot.id) dt=\(String(format: "%.2fms", dtMs)) \(suffix)")
    }

    private func debugFirstResponderLabel() -> String {
        guard let window, let firstResponder = window.firstResponder else { return "nil" }
        if let view = firstResponder as? NSView {
            if view === surfaceView {
                return "surfaceView"
            }
            if view.isDescendant(of: surfaceView) {
                return "surfaceDescendant"
            }
            return String(describing: type(of: view))
        }
        return String(describing: type(of: firstResponder))
    }

    private func debugVisibilityStateSuffix(transition: String) -> String {
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let hiddenInHierarchy = (isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor) ? 1 : 0
        let inWindow = window != nil ? 1 : 0
        let hasSuperview = superview != nil ? 1 : 0
        let hostHidden = isHidden ? 1 : 0
        let surfaceHidden = surfaceView.isHidden ? 1 : 0
        let boundsText = String(format: "%.1fx%.1f", bounds.width, bounds.height)
        let frameText = String(format: "%.1fx%.1f", frame.width, frame.height)
        let responder = debugFirstResponderLabel()
        return
            "surface=\(surface) transition=\(transition) active=\(isActive ? 1 : 0) " +
            "visibleFlag=\(surfaceView.isVisibleInUI ? 1 : 0) hostHidden=\(hostHidden) surfaceHidden=\(surfaceHidden) " +
            "hiddenHierarchy=\(hiddenInHierarchy) inWindow=\(inWindow) hasSuperview=\(hasSuperview) " +
            "bounds=\(boundsText) frame=\(frameText) firstResponder=\(responder)"
    }
#endif

    func moveFocus(from previous: GhosttySurfaceScrollView? = nil, delay: TimeInterval? = nil) {
#if DEBUG
        let surfaceShort = self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let searchActive = self.surfaceView.terminalSurface?.searchState != nil
        dlog(
            "find.moveFocus to=\(surfaceShort) " +
            "from=\(previous?.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "searchState=\(searchActive ? "active" : "nil") " +
            "delayMs=\(Int((delay ?? 0) * 1000))"
        )
#endif
        let work = { [weak self] in
            guard let self else { return }
            guard let window = self.window else { return }
#if DEBUG
            let before = String(describing: window.firstResponder)
#endif
            if let previous, previous !== self {
                _ = previous.surfaceView.resignFirstResponder()
            }
            let result = self.safeMakeTerminalFirstResponder(reason: "moveFocus")
#if DEBUG
            dlog(
                "find.moveFocus.apply to=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "result=\(result ? 1 : 0) before=\(before) after=\(String(describing: window.firstResponder))"
            )
#endif
        }

        if let delay, delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
        } else {
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async { work() }
            }
        }
    }

#if DEBUG
    @discardableResult
    func debugSimulateFileDrop(paths: [String]) -> Bool {
        surfaceView.debugSimulateFileDrop(paths: paths)
    }

    func debugRegisteredDropTypes() -> [String] {
        surfaceView.debugRegisteredDropTypes()
    }

    func debugInactiveOverlayState() -> (isHidden: Bool, alpha: CGFloat) {
        (
            inactiveOverlayView.isHidden,
            inactiveOverlayView.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        )
    }

    func debugNotificationRingState() -> (isHidden: Bool, opacity: Float) {
        (
            notificationRingOverlayView.isHidden,
            notificationRingLayer.opacity
        )
    }

    struct DebugDropZoneOverlayState {
        let isHidden: Bool
        let frame: CGRect
        let isAttachedToHostedView: Bool
        let isAttachedToParentContainer: Bool
    }

    func debugDropZoneOverlayState() -> DebugDropZoneOverlayState {
        DebugDropZoneOverlayState(
            isHidden: dropZoneOverlayView.isHidden,
            frame: dropZoneOverlayView.frame,
            isAttachedToHostedView: dropZoneOverlayView.superview === self,
            isAttachedToParentContainer: dropZoneOverlayView.superview === superview
        )
    }

    func debugHasSearchOverlay() -> Bool {
        guard let overlay = searchOverlayHostingView else { return false }
        return overlay.superview === self && !overlay.isHidden
    }

    struct DebugFlagBannerState {
        let isMounted: Bool
        let bannerFrame: CGRect?
        let scrollFrame: CGRect
        let surfaceFrame: CGRect
        let isAboveFlashOverlay: Bool
        let isBelowSearchOverlay: Bool?
    }

    func debugFlagBannerState() -> DebugFlagBannerState {
        let bannerIndex = flagBannerHostingView.flatMap { banner in
            subviews.firstIndex(where: { $0 === banner })
        }
        let flashIndex = subviews.firstIndex(where: { $0 === flashOverlayView })
        let searchIndex = searchOverlayHostingView.flatMap { search in
            subviews.firstIndex(where: { $0 === search })
        }
        return DebugFlagBannerState(
            isMounted: flagBannerHostingView?.superview === self,
            bannerFrame: flagBannerHostingView?.frame,
            scrollFrame: scrollView.frame,
            surfaceFrame: surfaceView.frame,
            isAboveFlashOverlay: {
                guard let bannerIndex, let flashIndex else { return false }
                return bannerIndex > flashIndex
            }(),
            isBelowSearchOverlay: searchIndex.map { searchIndex in
                guard let bannerIndex else { return false }
                return bannerIndex < searchIndex
            }
        )
    }

    func debugHasKeyboardCopyModeIndicator() -> Bool {
        keyboardCopyModeBadgeContainerView.superview === self && !keyboardCopyModeBadgeContainerView.isHidden
    }

#endif

    fileprivate var hasActiveDropZoneOverlay: Bool {
        activeDropZone != nil || pendingDropZone != nil
    }

    /// Handle file/URL drops, forwarding to the terminal as shell-escaped paths.
    func handleDroppedURLs(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        // C11H-363: this fallback cannot tell where a drag started, so it
        // never pastes or sends a local path to a terminal on another machine.
        guard surfaceView.terminalSurface?.hcRemoteTarget == nil else {
            NSSound.beep()
            return false
        }
        let content = urls
            .map { GhosttyNSView.escapeDropForShell($0.path) }
            .joined(separator: " ")
        #if DEBUG
        dlog("terminal.swiftUIDrop surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") urls=\(urls.map(\.lastPathComponent))")
        #endif
        GhosttyNSView.pasteDrop(content, into: surfaceView.terminalSurface)
        return true
    }

    func terminalViewForDrop(at point: NSPoint) -> GhosttyNSView? {
        guard bounds.contains(point), !isHidden else { return nil }
        return surfaceView
    }

#if DEBUG
    /// Sends a synthetic key press/release pair directly to the surface view.
    /// This exercises the same key path as real keyboard input (ghostty_surface_key),
    /// unlike sendText, which bypasses key translation.
    @discardableResult
    func debugSendSyntheticKeyPressAndReleaseForUITest(
        characters: String,
        charactersIgnoringModifiers: String,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags = []
    ) -> Bool {
        guard let window else { return false }
        window.makeFirstResponder(surfaceView)

        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let keyDown = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: false,
            keyCode: keyCode
        ) else { return false }

        guard let keyUp = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp + 0.001,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: false,
            keyCode: keyCode
        ) else { return false }

        surfaceView.keyDown(with: keyDown)
        surfaceView.keyUp(with: keyUp)
        return true
    }

    /// Sends a synthetic Ctrl+D key press directly to the surface view.
    /// This exercises the same key path as real keyboard input (ghostty_surface_key),
    /// unlike `sendText`, which bypasses key translation.
    @discardableResult
    func sendSyntheticCtrlDForUITest(modifierFlags: NSEvent.ModifierFlags = [.control]) -> Bool {
        debugSendSyntheticKeyPressAndReleaseForUITest(
            characters: "\u{04}",
            charactersIgnoringModifiers: "d",
            keyCode: 2,
            modifierFlags: modifierFlags
        )
    }
    #endif

    func ensureFocus(for workspaceId: UUID, surfaceId: UUID) {
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor

        guard isActive else { return }
        guard let window else { return }
        guard surfaceView.isVisibleInUI else {
#if DEBUG
            dlog(
                "focus.ensure.defer surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=not_visible"
            )
#endif
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.notVisible")
            return
        }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.ensure.defer surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height))"
            )
#endif
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.hiddenOrTiny")
            return
        }

        guard let delegate = AppDelegate.shared,
              let workspaceManager = delegate.workspaceManagerFor(workspaceId: workspaceId) ?? delegate.workspaceManager,
              workspaceManager.selectedWorkspaceId == workspaceId else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.inactiveTab")
            return
        }

        guard let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
              let bonsplitTabIdForSurface = workspace.bonsplitTabIdFromTabId(surfaceId),
              let paneId = workspace.bonsplitController.allPaneIds.first(where: { paneId in
                  workspace.bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == bonsplitTabIdForSurface })
              }) else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.missingPane")
            return
        }

        guard workspace.bonsplitController.selectedTab(inPane: paneId)?.id == bonsplitTabIdForSurface,
              workspace.bonsplitController.focusedPaneId == paneId else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.unfocusedPane")
            return
        }

        // ensureFocus also runs from deferred workspace/layout reconciliation.
        // A selected terminal is not permission to leave an editor opened since
        // that reconciliation was queued. Explicit focus uses moveFocus or a
        // restored panel focus intent instead.
        if Self.hasNativeTextEntryFirstResponder(in: window) {
#if DEBUG
            dlog("focus.ensure.skip surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") reason=nativeTextEntryFocused")
#endif
            return
        }

        // Search focus restoration — only after confirming this is the active tab/pane.
        if surfaceView.terminalSurface?.searchState != nil {
#if DEBUG
            dlog(
                "focus.ensure.search surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "tab=\(workspaceId.uuidString.prefix(5)) panel=\(surfaceId.uuidString.prefix(5)) " +
                "firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
            restoreSearchFocus(window: window)
            return
        }

        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            reassertTerminalSurfaceFocus(reason: "ensureFocus.alreadyFirstResponder")
            return
        }

        if !window.isKeyWindow {
            guard shouldAllowEnsureFocusWindowActivation(
                activeWorkspaceManager: delegate.workspaceManager,
                targetWorkspaceManager: workspaceManager,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow,
                targetWindow: window
            ) else {
                return
            }
            window.makeKeyAndOrderFront(nil)
        }
        // [TextBox] Do not steal focus from an active TextBox. ensureFocus
        // runs on tab switches, socket focus commands, and session restore.
        // If the user has moved focus into a panel's TextBox we must respect
        // that intent — the explicit Cmd+Option+B shortcut is the supported
        // way to move focus back to the terminal. See plan §4.8 F11.
        if window.firstResponder is InputTextView {
#if DEBUG
            dlog(
                "focus.ensure.skip surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=textBoxFocused"
            )
#endif
            return
        }
        // Route through the focus choke-point so pane-interaction overlays
        // suppress this ensureFocus path while a dialog is visible (m10 plan §4.7).
        let result = safeMakeTerminalFirstResponder(reason: "ensureFocus")
#if DEBUG
        dlog(
            "focus.ensure.apply surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "tab=\(workspaceId.uuidString.prefix(5)) panel=\(surfaceId.uuidString.prefix(5)) " +
            "result=\(result ? 1 : 0) firstResponder=\(String(describing: window.firstResponder))"
        )
#endif

        if !isSurfaceViewFirstResponder() {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.afterMakeFirstResponder")
        } else {
            reassertTerminalSurfaceFocus(reason: "ensureFocus.afterMakeFirstResponder")
        }
    }

    private func matchesCurrentTerminalFocusTarget(workspaceId: UUID, surfaceId: UUID) -> Bool {
        guard let delegate = AppDelegate.shared,
              let workspaceManager = delegate.workspaceManagerFor(workspaceId: workspaceId) ?? delegate.workspaceManager,
              workspaceManager.selectedWorkspaceId == workspaceId,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
              let bonsplitTabIdForSurface = workspace.bonsplitTabIdFromTabId(surfaceId),
              let paneId = workspace.bonsplitController.allPaneIds.first(where: { paneId in
                  workspace.bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == bonsplitTabIdForSurface })
              }) else {
            return false
        }

        return workspace.bonsplitController.selectedTab(inPane: paneId)?.id == bonsplitTabIdForSurface &&
            workspace.bonsplitController.focusedPaneId == paneId
    }

    /// Suppress the surface view's onFocus callback and ghostty_surface_set_focus during
    /// SwiftUI reparenting (programmatic splits). Call clearSuppressReparentFocus() after layout settles.
    func suppressReparentFocus() {
        surfaceView.suppressingReparentFocus = true
    }

    func clearSuppressReparentFocus() {
        surfaceView.suppressingReparentFocus = false
    }

    /// Returns true if the terminal's actual Ghostty surface view is (or contains) the window first responder.
    /// This is stricter than checking `hostedView` descendants, since the scroll view can sometimes become
    /// first responder transiently while focus is being applied. Uses `uiWindow` so the headless bootstrap
    /// window — which has no real first responder of interest — does not produce phantom matches.
    func isSurfaceViewFirstResponder() -> Bool {
        guard let window = uiWindow, let fr = window.firstResponder as? NSView else { return false }
        return fr === surfaceView || fr.isDescendant(of: surfaceView)
    }

    private func scheduleAutomaticFirstResponderApply(reason: String) {
        guard !pendingAutomaticFirstResponderApply else { return }
        pendingAutomaticFirstResponderApply = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingAutomaticFirstResponderApply = false
#if DEBUG
            let surfaceShort = self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
            dlog("find.applyFirstResponder.defer surface=\(surfaceShort) reason=\(reason)")
#endif
            self.applyFirstResponderIfNeeded()
        }
    }

    private func reassertTerminalSurfaceFocus(reason: String) {
        guard let terminalSurface = surfaceView.terminalSurface else { return }
        if isPaneInteractionSuppressingFocus {
#if DEBUG
            dlog("focus.surface.reassert.suppressed surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(reason)")
#endif
            return
        }
#if DEBUG
        dlog("focus.surface.reassert surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(reason)")
#endif
        terminalSurface.setFocus(true)
        refreshSurfaceAfterFocusIfNeeded(reason: reason)
    }

    private func refreshSurfaceAfterFocusIfNeeded(reason: String) {
        guard let terminalSurface = surfaceView.terminalSurface,
              isActive,
              let window = uiWindow,
              window.isKeyWindow,
              surfaceView.isVisibleInUI else { return }

        let now = CACurrentMediaTime()
        if now - lastFocusRefreshAt < 0.05 {
            return
        }
        lastFocusRefreshAt = now
#if DEBUG
        dlog("focus.surface.refresh surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(reason)")
#endif
        terminalSurface.forceRefresh(reason: "focus.surface.\(reason)")
    }

    private static func hasNativeTextEntryFirstResponder(in window: NSWindow) -> Bool {
        if let editor = window.firstResponder as? NSTextView,
           editor.isFieldEditor, editor.isEditable {
            return true
        }
        return (window.firstResponder as? NSTextField)?.isEditable == true
    }

    /// Consume only the editor present when an explicit focus request arrives.
    /// Deferred recovery must still respect an editor opened after this boundary.
    static func endNativeTextEntryForExplicitFocus(in window: NSWindow) {
        // The caller supplies its exact target window, which may not be key yet.
        // Ending its old edit must not activate it or disturb another window.
        guard hasNativeTextEntryFirstResponder(in: window) else { return }
        _ = window.makeFirstResponder(nil)
    }

    private func applyFirstResponderIfNeeded(preservingNativeTextEntry: Bool = true) {
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor
        let surfaceShort = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"

        guard isActive else { return }
        guard surfaceView.isVisibleInUI else { return }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.apply.skip surface=\(surfaceShort) " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height))"
            )
#endif
            return
        }
        guard let window, window.isKeyWindow else { return }
        guard let workspaceId = surfaceView.workspaceId,
              let panelId = surfaceView.terminalSurface?.id,
              matchesCurrentTerminalFocusTarget(workspaceId: workspaceId, surfaceId: panelId) else {
#if DEBUG
            dlog("focus.apply.skip surface=\(surfaceShort) reason=stale_target")
#endif
            return
        }
        // Visibility/layout refreshes are not a request to leave a native editor.
        // SwiftUI popovers can use the main window's shared field editor, so a
        // key-window check alone does not protect group name/icon entry. Keep this
        // guard on recovery; an explicit restored terminal intent may override it.
        if preservingNativeTextEntry, Self.hasNativeTextEntryFirstResponder(in: window) {
            return
        }
        if surfaceView.terminalSurface?.searchState != nil {
            // Find bar is open. Restore focus based on what the user last intended.
            restoreSearchFocus(window: window)
            return
        }
        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            reassertTerminalSurfaceFocus(reason: "applyFirstResponder.alreadyFirstResponder")
            return
        }
        // Don't steal focus from a search overlay on another surface in this window.
        if let fr = window.firstResponder, isSearchOverlayOrDescendant(fr) {
#if DEBUG
            dlog("find.applyFirstResponder SKIP surface=\(surfaceShort) reason=searchOverlayFocused")
#endif
            return
        }
        // [TextBox] Same rule as ensureFocus: the automatic apply path
        // (didBecomeKey, viewDidMoveToWindow, setActive, setVisibleInUI,
        // etc.) must not reclaim focus while the user is composing in a
        // TextBox. See plan §4.8 F11.
        if window.firstResponder is InputTextView {
#if DEBUG
            dlog("find.applyFirstResponder SKIP surface=\(surfaceShort) reason=textBoxFocused")
#endif
            return
        }
#if DEBUG
        dlog("find.applyFirstResponder APPLY surface=\(surfaceShort) prevFirstResponder=\(String(describing: window.firstResponder))")
#endif
        _ = safeMakeTerminalFirstResponder(reason: "applyFirstResponder")
        if isSurfaceViewFirstResponder() {
            reassertTerminalSurfaceFocus(reason: "applyFirstResponder.afterMakeFirstResponder")
        }
    }

    /// Restore focus when window becomes key and the find bar is open.
    /// Respects `searchFocusTarget` so Escape-to-terminal intent is preserved across window switches.
    private func restoreSearchFocus(window: NSWindow) {
        let surfaceShort = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        switch searchFocusTarget {
        case .searchField:
            if let firstResponder = window.firstResponder,
               isCurrentSurfaceSearchFieldResponder(firstResponder) {
                surfaceView.terminalSurface?.setFocus(false)
#if DEBUG
                dlog(
                    "find.restoreSearchFocus.skip surface=\(surfaceShort) target=searchField " +
                    "reason=alreadyFocused firstResponder=\(String(describing: firstResponder))"
                )
#endif
                return
            }
            if let firstResponder = window.firstResponder,
               isSearchOverlayOrDescendant(firstResponder),
               !isCurrentSurfaceSearchResponder(firstResponder) {
                surfaceView.terminalSurface?.setFocus(false)
#if DEBUG
                dlog(
                    "find.restoreSearchFocus.skip surface=\(surfaceShort) target=searchField " +
                    "reason=foreignSearchResponder firstResponder=\(String(describing: firstResponder))"
                )
#endif
                return
            }
            // Explicitly unfocus the terminal so cursor stops blinking immediately.
            // The notification observer also does this, but it runs async when posted from main.
            surfaceView.terminalSurface?.setFocus(false)
            // Post notification — SearchTextFieldRepresentable's Coordinator
            // observes it and calls makeFirstResponder on the native NSTextField.
            if let terminalSurface = surfaceView.terminalSurface {
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
#if DEBUG
            dlog(
                "find.restoreSearchFocus surface=\(surfaceShort) target=searchField " +
                "via=notification firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
        case .terminal:
            let result = safeMakeTerminalFirstResponder(reason: "restoreSearchFocus.terminal")
#if DEBUG
            dlog(
                "find.restoreSearchFocus surface=\(surfaceShort) target=terminal " +
                "result=\(result ? 1 : 0) firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
        }
    }

    func capturePanelFocusIntent(in window: NSWindow?) -> TerminalPanelFocusIntent {
        if surfaceView.terminalSurface?.searchState != nil {
            if let firstResponder = window?.firstResponder as? NSView,
               (firstResponder === surfaceView || firstResponder.isDescendant(of: surfaceView)) {
                return .surface
            }
            if let firstResponder = window?.firstResponder,
               isCurrentSurfaceSearchResponder(firstResponder) {
                return .findField
            }
            if searchFocusTarget == .searchField {
                return .findField
            }
        }
        return .surface
    }

    func preferredPanelFocusIntentForActivation() -> TerminalPanelFocusIntent {
        if surfaceView.terminalSurface?.searchState != nil, searchFocusTarget == .searchField {
            return .findField
        }
        return .surface
    }

    func preparePanelFocusIntentForActivation(_ intent: TerminalPanelFocusIntent) {
        switch intent {
        case .surface:
            searchFocusTarget = .terminal
        case .findField:
            guard surfaceView.terminalSurface?.searchState != nil else { return }
            searchFocusTarget = .searchField
        }
#if DEBUG
        dlog(
            "find.preparePanelFocusIntent surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "target=\(intent == .findField ? "searchField" : "terminal")"
        )
#endif
    }

    @discardableResult
    func restorePanelFocusIntent(_ intent: TerminalPanelFocusIntent) -> Bool {
        switch intent {
        case .surface:
            searchFocusTarget = .terminal
            setActive(true)
            applyFirstResponderIfNeeded(preservingNativeTextEntry: false)
            return true
        case .findField:
            guard let terminalSurface = surfaceView.terminalSurface,
                  terminalSurface.searchState != nil else {
                return false
            }
            searchFocusTarget = .searchField
            setActive(true)
            if let window {
                restoreSearchFocus(window: window)
            } else {
                terminalSurface.setFocus(false)
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
#if DEBUG
            dlog(
                "find.restorePanelFocusIntent surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "target=searchField firstResponder=\(String(describing: window?.firstResponder))"
            )
#endif
            return true
        }
    }

    func ownedPanelFocusIntent(for responder: NSResponder) -> TerminalPanelFocusIntent? {
        if isCurrentSurfaceSearchResponder(responder) {
            return .findField
        }

        let resolvedResponder: NSResponder
        if let editor = responder as? NSTextView,
           editor.isFieldEditor,
           let editedView = editor.delegate as? NSView {
            resolvedResponder = editedView
        } else {
            resolvedResponder = responder
        }

        guard let view = resolvedResponder as? NSView else { return nil }
        if view === surfaceView || view.isDescendant(of: surfaceView) {
            return .surface
        }
        return nil
    }

    @discardableResult
    func yieldPanelFocusIntent(_ intent: TerminalPanelFocusIntent, in window: NSWindow) -> Bool {
        guard let firstResponder = window.firstResponder,
              ownedPanelFocusIntent(for: firstResponder) == intent else {
            return false
        }

        surfaceView.terminalSurface?.setFocus(false)
        resignOwnedFirstResponderIfNeeded(reason: "yieldPanelFocusIntent")
#if DEBUG
        dlog(
            "focus.handoff.yield surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "target=\(intent == .findField ? "searchField" : "terminal")"
        )
#endif
        return true
    }

    private func resignOwnedFirstResponderIfNeeded(reason: String) {
        guard let window,
              let firstResponder = window.firstResponder else { return }

        let ownsSurfaceResponder: Bool = {
            guard let view = firstResponder as? NSView else { return false }
            return view === surfaceView || view.isDescendant(of: surfaceView)
        }()

        guard ownsSurfaceResponder || isCurrentSurfaceSearchResponder(firstResponder) else { return }

#if DEBUG
        dlog(
            "focus.surface.resign surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "reason=\(reason) firstResponder=\(String(describing: firstResponder))"
        )
#endif
        window.makeFirstResponder(nil)
    }

    /// Check if a responder is inside a search overlay hosting view.
    /// Handles the AppKit field-editor case: when an NSTextField is being edited,
    /// window.firstResponder is the shared NSTextView field editor, not the text field.
    private func isSearchOverlayOrDescendant(_ responder: NSResponder) -> Bool {
        // If the responder is a field editor, follow its delegate back to the owning control.
        if let editor = responder as? NSTextView,
           editor.isFieldEditor,
           let editedView = editor.delegate as? NSView {
            return isSearchOverlayOrDescendant(editedView)
        }

        guard let view = responder as? NSView else { return false }
        var current: NSView? = view
        while let v = current {
            if v is NSHostingView<PanelSearchOverlay> { return true }
            let typeName = String(describing: type(of: v))
            if typeName.contains("BrowserSearchOverlay") { return true }
            current = v.superview
        }
        return false
    }

    private func isCurrentSurfaceSearchResponder(_ responder: NSResponder) -> Bool {
        let resolvedResponder: NSResponder
        if let editor = responder as? NSTextView,
           editor.isFieldEditor,
           let editedView = editor.delegate as? NSView {
            resolvedResponder = editedView
        } else {
            resolvedResponder = responder
        }

        guard let view = resolvedResponder as? NSView else { return false }
        return view.isDescendant(of: self)
    }

    private func isCurrentSurfaceSearchFieldResponder(_ responder: NSResponder) -> Bool {
        if let editor = responder as? NSTextView,
           editor.isFieldEditor,
           let editedView = editor.delegate as? NSTextField {
            return editedView.isDescendant(of: self) && isSearchOverlayOrDescendant(editedView)
        }

        guard let textField = responder as? NSTextField else { return false }
        return textField.isDescendant(of: self) && isSearchOverlayOrDescendant(textField)
    }

#if DEBUG
    struct DebugRenderStats {
        let drawCount: Int
        let lastDrawTime: CFTimeInterval
        let metalDrawableCount: Int
        let metalLastDrawableTime: CFTimeInterval
        let presentCount: Int
        let lastPresentTime: CFTimeInterval
        let layerClass: String
        let layerContentsKey: String
        let inWindow: Bool
        let windowIsKey: Bool
        let windowOcclusionVisible: Bool
        let appIsActive: Bool
        let isActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
    }

    func debugRenderStats() -> DebugRenderStats {
        let layerClass = surfaceView.layer.map { String(describing: type(of: $0)) } ?? "nil"
        let (metalCount, metalLast) = (surfaceView.layer as? GhosttyMetalLayer)?.debugStats() ?? (0, 0)
        let (drawCount, lastDraw): (Int, CFTimeInterval) = surfaceView.terminalSurface.map { terminalSurface in
            Self.drawStats(for: terminalSurface.id)
        } ?? (0, 0)
        let (presentCount, lastPresent, contentsKey): (Int, CFTimeInterval, String) = surfaceView.terminalSurface.map { terminalSurface in
            let stats = Self.updatePresentStats(surfaceId: terminalSurface.id, layer: surfaceView.layer)
            return (stats.count, stats.last, stats.key)
        } ?? (0, 0, Self.contentsKey(for: surfaceView.layer))
        let inWindow = (window != nil)
        let windowIsKey = window?.isKeyWindow ?? false
        let windowOcclusionVisible = (window?.occlusionState.contains(.visible) ?? false) || (window?.isKeyWindow ?? false)
        let appIsActive = NSApp.isActive
        let fr = window?.firstResponder as? NSView
        let isFirstResponder = fr == surfaceView || (fr?.isDescendant(of: surfaceView) ?? false)
        return DebugRenderStats(
            drawCount: drawCount,
            lastDrawTime: lastDraw,
            metalDrawableCount: metalCount,
            metalLastDrawableTime: metalLast,
            presentCount: presentCount,
            lastPresentTime: lastPresent,
            layerClass: layerClass,
            layerContentsKey: contentsKey,
            inWindow: inWindow,
            windowIsKey: windowIsKey,
            windowOcclusionVisible: windowOcclusionVisible,
            appIsActive: appIsActive,
            isActive: isActive,
            desiredFocus: surfaceView.desiredFocus,
            isFirstResponder: isFirstResponder
        )
    }
#endif

#if DEBUG
    struct DebugFrameSample {
        let sampleCount: Int
        let uniqueQuantized: Int
        let lumaStdDev: Double
        let modeFraction: Double
        let fingerprint: UInt64
        let iosurfaceWidthPx: Int
        let iosurfaceHeightPx: Int
        let expectedWidthPx: Int
        let expectedHeightPx: Int
        let layerClass: String
        let layerContentsGravity: String
        let layerContentsKey: String

        var isProbablyBlank: Bool {
            (lumaStdDev < 3.5 && modeFraction > 0.985) ||
            (uniqueQuantized <= 6 && modeFraction > 0.95)
        }
    }

    /// Create a CGImage from the terminal's IOSurface-backed layer contents.
    ///
    /// This avoids Screen Recording permissions (unlike CGWindowListCreateImage) and is therefore
    /// suitable for debug socket tests running in headless/VM contexts.
    func debugCopyIOSurfaceCGImage() -> CGImage? {
        guard let modelLayer = surfaceView.layer else { return nil }
        let layer = modelLayer.presentation() ?? modelLayer
        guard let contents = layer.contents else { return nil }

        let cf = contents as CFTypeRef
        guard CFGetTypeID(cf) == IOSurfaceGetTypeID() else { return nil }
        let surfaceRef = (contents as! IOSurfaceRef)

        let width = Int(IOSurfaceGetWidth(surfaceRef))
        let height = Int(IOSurfaceGetHeight(surfaceRef))
        let bytesPerRow = Int(IOSurfaceGetBytesPerRow(surfaceRef))
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }

        IOSurfaceLock(surfaceRef, [], nil)
        defer { IOSurfaceUnlock(surfaceRef, [], nil) }

        let base = IOSurfaceGetBaseAddress(surfaceRef)
        let size = bytesPerRow * height
        let data = Data(bytes: base, count: size)

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Sample the IOSurface backing the terminal layer (if any) to detect a transient blank frame
    /// without using screenshots/screen recording permissions.
    func debugSampleIOSurface(normalizedCrop: CGRect) -> DebugFrameSample? {
        guard let modelLayer = surfaceView.layer else { return nil }
        // Prefer the presentation layer to better match what the user sees on screen.
        let layer = modelLayer.presentation() ?? modelLayer
        let layerClass = String(describing: type(of: layer))
        let layerContentsGravity = layer.contentsGravity.rawValue
        let contentsKey = Self.contentsKey(for: layer)
        let presentationScale = max(1.0, layer.contentsScale)
        let expectedWidthPx = Int((layer.bounds.width * presentationScale).rounded(.toNearestOrAwayFromZero))
        let expectedHeightPx = Int((layer.bounds.height * presentationScale).rounded(.toNearestOrAwayFromZero))

        // Ghostty uses a CoreAnimation layer whose `contents` is an IOSurface-backed object.
        // The concrete layer class is often `IOSurfaceLayer` (private), so avoid referencing it directly.
        guard let anySurface = layer.contents else {
            // Treat "no contents" as a blank frame: this is the visual regression we're guarding.
            return DebugFrameSample(
                sampleCount: 0,
                uniqueQuantized: 0,
                lumaStdDev: 0,
                modeFraction: 1,
                fingerprint: 0,
                iosurfaceWidthPx: 0,
                iosurfaceHeightPx: 0,
                expectedWidthPx: expectedWidthPx,
                expectedHeightPx: expectedHeightPx,
                layerClass: layerClass,
                layerContentsGravity: layerContentsGravity,
                layerContentsKey: contentsKey
            )
        }

        // IOSurfaceLayer.contents is usually an IOSurface, but during mitigation we may
        // temporarily replace contents with a CGImage snapshot to avoid blank flashes.
        // Treat non-IOSurface contents as "non-blank" and avoid unsafe casts.
        let cf = anySurface as CFTypeRef
        guard CFGetTypeID(cf) == IOSurfaceGetTypeID() else {
            var fnv: UInt64 = 1469598103934665603
            for b in contentsKey.utf8 {
                fnv ^= UInt64(b)
                fnv &*= 1099511628211
            }
            return DebugFrameSample(
                sampleCount: 1,
                uniqueQuantized: 1,
                lumaStdDev: 999,
                modeFraction: 0,
                fingerprint: fnv,
                iosurfaceWidthPx: 0,
                iosurfaceHeightPx: 0,
                expectedWidthPx: expectedWidthPx,
                expectedHeightPx: expectedHeightPx,
                layerClass: layerClass,
                layerContentsGravity: layerContentsGravity,
                layerContentsKey: contentsKey
            )
        }

        let surfaceRef = (anySurface as! IOSurfaceRef)

        let width = Int(IOSurfaceGetWidth(surfaceRef))
        let height = Int(IOSurfaceGetHeight(surfaceRef))
        if width <= 0 || height <= 0 { return nil }

        let cropPx = CGRect(
            x: max(0, min(CGFloat(width - 1), normalizedCrop.origin.x * CGFloat(width))),
            y: max(0, min(CGFloat(height - 1), normalizedCrop.origin.y * CGFloat(height))),
            width: max(1, min(CGFloat(width), normalizedCrop.width * CGFloat(width))),
            height: max(1, min(CGFloat(height), normalizedCrop.height * CGFloat(height)))
        ).integral

        let x0 = Int(cropPx.minX)
        let y0 = Int(cropPx.minY)
        let x1 = Int(min(CGFloat(width), cropPx.maxX))
        let y1 = Int(min(CGFloat(height), cropPx.maxY))
        if x1 <= x0 || y1 <= y0 { return nil }

        IOSurfaceLock(surfaceRef, [], nil)
        defer { IOSurfaceUnlock(surfaceRef, [], nil) }

        let base = IOSurfaceGetBaseAddress(surfaceRef)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surfaceRef)
        if bytesPerRow <= 0 { return nil }

        // Assume 4 bytes/pixel BGRA (common for IOSurfaceLayer contents).
        let bytesPerPixel = 4
        let step = 6

        var hist = [UInt16: Int]()
        hist.reserveCapacity(256)

        var lumas = [Double]()
        lumas.reserveCapacity(((x1 - x0) / step) * ((y1 - y0) / step))

        var count = 0
        var fnv: UInt64 = 1469598103934665603

        for y in stride(from: y0, to: y1, by: step) {
            let row = base.advanced(by: y * bytesPerRow)
            for x in stride(from: x0, to: x1, by: step) {
                let p = row.advanced(by: x * bytesPerPixel)
                let b = Double(p.load(fromByteOffset: 0, as: UInt8.self))
                let g = Double(p.load(fromByteOffset: 1, as: UInt8.self))
                let r = Double(p.load(fromByteOffset: 2, as: UInt8.self))
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                lumas.append(luma)

                let rq = UInt16(UInt8(r) >> 4)
                let gq = UInt16(UInt8(g) >> 4)
                let bq = UInt16(UInt8(b) >> 4)
                let key = (rq << 8) | (gq << 4) | bq
                hist[key, default: 0] += 1
                count += 1

                let lq = UInt8(max(0, min(63, Int(luma / 4.0))))
                fnv ^= UInt64(lq)
                fnv &*= 1099511628211
            }
        }

        guard count > 0 else { return nil }
        let mean = lumas.reduce(0.0, +) / Double(lumas.count)
        let variance = lumas.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(lumas.count)
        let stddev = sqrt(variance)

        let modeCount = hist.values.max() ?? 0
        let modeFrac = Double(modeCount) / Double(count)

        return DebugFrameSample(
            sampleCount: count,
            uniqueQuantized: hist.count,
            lumaStdDev: stddev,
            modeFraction: modeFrac,
            fingerprint: fnv,
            iosurfaceWidthPx: width,
            iosurfaceHeightPx: height,
            expectedWidthPx: expectedWidthPx,
            expectedHeightPx: expectedHeightPx,
            layerClass: layerClass,
            layerContentsGravity: layerContentsGravity,
            layerContentsKey: contentsKey
        )
    }
#endif

    func cancelFocusRequest() {
        // Intentionally no-op (no retry loops).
    }

    private func synchronizeSurfaceView() {
        let visibleRect = scrollView.contentView.documentVisibleRect
        guard !pointApproximatelyEqual(surfaceView.frame.origin, visibleRect.origin) else { return }
#if DEBUG
        logDragGeometryChange(event: "surfaceOrigin", old: surfaceView.frame.origin, new: visibleRect.origin)
#endif
        surfaceView.frame.origin = visibleRect.origin
    }

    /// The one size this terminal has: the scroll view's area without the gutter an always-visible
    /// (`.legacy`) scroller takes. macOS can switch a scroll view to that style at any time, whatever
    /// style it was made with. Overlay scrollers take no gutter, so there it is the whole area.
    ///
    /// The surface view's frame and the size pushed to libghostty both come from here. The surface
    /// view also pushes its own bounds when it lays out, so if the two differ, every layout pass
    /// sends the terminal through a size it does not have (C11-762). It is worked out from the bounds
    /// because `contentSize` can lag until the scroll view's own layout pass.
    private func terminalSize() -> CGSize {
        NSScrollView.contentSize(
            forFrameSize: scrollView.bounds.size,
            horizontalScrollerClass: nil,
            verticalScrollerClass: NSScroller.self,
            borderType: .noBorder,
            controlSize: .regular,
            scrollerStyle: scrollView.scrollerStyle
        )
    }

    @discardableResult
    private func synchronizeCoreSurface() -> Bool {
        let size = CGSize(width: terminalSize().width, height: surfaceView.frame.height)
        guard size.width > 0, size.height > 0 else { return false }
        return surfaceView.pushTargetSurfaceSize(size)
    }

    private func updateNotificationRingPath() {
        updateOverlayRingPath(
            layer: notificationRingLayer,
            bounds: notificationRingOverlayView.bounds,
            inset: NotificationRingMetrics.inset,
            radius: NotificationRingMetrics.cornerRadius
        )
    }

    private func updateFlashPath(style: FlashStyle) {
        let inset: CGFloat
        let radius: CGFloat
        switch style {
        case .standardFocus:
            inset = CGFloat(FocusFlashPattern.ringInset)
            radius = CGFloat(FocusFlashPattern.ringCornerRadius)
        case .notificationDismiss:
            inset = NotificationRingMetrics.inset
            radius = NotificationRingMetrics.cornerRadius
        }
        updateOverlayRingPath(
            layer: flashLayer,
            bounds: flashOverlayView.bounds,
            inset: inset,
            radius: radius
        )
    }

    private func updateOverlayRingPath(
        layer: CAShapeLayer,
        bounds: CGRect,
        inset: CGFloat,
        radius: CGFloat
    ) {
        layer.frame = bounds
        guard bounds.width > inset * 2, bounds.height > inset * 2 else {
            layer.path = nil
            return
        }
        let rect = bounds.insetBy(dx: inset, dy: inset)
        layer.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private func synchronizeScrollView() {
        var didChangeGeometry = false
        let targetDocumentHeight = documentHeight()
        if abs(documentView.frame.height - targetDocumentHeight) > 0.5 {
            documentView.frame.size.height = targetDocumentHeight
            didChangeGeometry = true
        }

        if !isLiveScrolling {
            let cellHeight = surfaceView.cellSize.height
            if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
                let offsetY =
                    CGFloat(scrollbar.total - scrollbar.offset - scrollbar.len) * cellHeight
                let targetOrigin = CGPoint(x: 0, y: offsetY)

                // Check if we're currently at the bottom (with threshold for float drift)
                let currentOrigin = scrollView.contentView.bounds.origin
                let documentHeight = documentView.frame.height
                let viewportHeight = scrollView.contentView.bounds.height
                let distanceFromBottom = documentHeight - currentOrigin.y - viewportHeight
                let isAtBottom = distanceFromBottom <= Self.scrollToBottomThreshold

                // Update userScrolledAwayFromBottom based on current position
                if isAtBottom {
                    userScrolledAwayFromBottom = false
                }

                // Only auto-scroll if user hasn't manually scrolled away from bottom
                // or if we're following terminal output (scrollbar shows we're at bottom)
                let shouldAutoScroll = !userScrolledAwayFromBottom ||
                    (scrollbar.offset + scrollbar.len >= scrollbar.total)

                if shouldAutoScroll && !pointApproximatelyEqual(currentOrigin, targetOrigin) {
#if DEBUG
                    logDragGeometryChange(
                        event: "scrollOrigin",
                        old: currentOrigin,
                        new: targetOrigin
                    )
#endif
                    scrollView.contentView.scroll(to: targetOrigin)
                    didChangeGeometry = true
                }
                lastSentRow = Int(scrollbar.offset)
            }
        }

        if didChangeGeometry {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func handleScrollChange() {
        synchronizeSurfaceView()
    }

    private func handleLiveScroll() {
        let cellHeight = surfaceView.cellSize.height
        guard cellHeight > 0 else { return }

        let visibleRect = scrollView.contentView.documentVisibleRect
        let documentHeight = documentView.frame.height
        let scrollOffset = documentHeight - visibleRect.origin.y - visibleRect.height

        // Track if user has scrolled away from bottom to review scrollback
        if scrollOffset > Self.scrollToBottomThreshold {
            userScrolledAwayFromBottom = true
        } else if scrollOffset <= 0 {
            userScrolledAwayFromBottom = false
        }

        let row = Int(scrollOffset / cellHeight)

        guard row != lastSentRow else { return }
        lastSentRow = row
        _ = surfaceView.performBindingAction("scroll_to_row:\(row)")
    }

    private func handleScrollbarUpdate(_ notification: Notification) {
        guard let scrollbar = notification.userInfo?[GhosttyNotificationKey.scrollbar] as? GhosttyScrollbar else {
            return
        }
        surfaceView.scrollbar = scrollbar
        synchronizeScrollView()
    }

    private func documentHeight() -> CGFloat {
        let contentHeight = scrollView.contentSize.height
        let cellHeight = surfaceView.cellSize.height
        if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
            let documentGridHeight = CGFloat(scrollbar.total) * cellHeight
            let padding = contentHeight - (CGFloat(scrollbar.len) * cellHeight)
            return documentGridHeight + padding
        }
        return contentHeight
    }
}

// MARK: - NSTextInputClient

extension GhosttyNSView: NSTextInputClient {
    fileprivate func sendTextToSurface(_ chars: String) {
        guard let surface = surface else { return }
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
#endif
#if DEBUG
        cmuxWriteChildExitProbe(
            [
                "probeInsertTextCharsHex": cmuxScalarHex(chars),
                "probeInsertTextSurfaceId": terminalSurface?.id.uuidString ?? "",
            ],
            increments: ["probeInsertTextCount": 1]
        )
#endif
        chars.withCString { ptr in
            var keyEvent = ghostty_input_key_s()
            keyEvent.action = GHOSTTY_ACTION_PRESS
            keyEvent.keycode = 0
            keyEvent.mods = GHOSTTY_MODS_NONE
            keyEvent.consumed_mods = GHOSTTY_MODS_NONE
            keyEvent.text = ptr
            keyEvent.composing = false
            _ = ghostty_surface_key(surface, keyEvent)
        }
#if DEBUG
        CmuxTypingTiming.logDuration(
            path: "terminal.sendTextToSurface",
            startedAt: typingTimingStart,
            extra: "textBytes=\(chars.utf8.count)"
        )
#endif
    }

    func hasMarkedText() -> Bool {
        return markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange {
        readSelectionSnapshot()?.range ?? NSRange(location: 0, length: 0)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "terminal.setMarkedText",
                startedAt: typingTimingStart,
                extra: "markedLength=\(markedText.length)"
            )
        }
#endif
        switch string {
        case let v as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: v)
        case let v as String:
            markedText = NSMutableAttributedString(string: v)
        default:
            break
        }

        // If we're not in a keyDown event, sync preedit immediately.
        // This can happen due to external events like changing keyboard layouts
        // while composing.
        if keyTextAccumulator == nil {
            syncPreedit()
            invalidateTextInputCoordinates(selectionChanged: true)
        }
    }

    func unmarkText() {
#if DEBUG
        let hadMarkedText = markedText.length > 0
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "terminal.unmarkText",
                startedAt: typingTimingStart,
                extra: "hadMarkedText=\(hadMarkedText ? 1 : 0)"
            )
        }
#endif
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit()
            invalidateTextInputCoordinates(selectionChanged: true)
        }
    }

    /// Sync the preedit state based on the markedText value to libghostty.
    /// This tells Ghostty about IME composition text so it can render the
    /// preedit overlay (e.g. for Korean, Japanese, Chinese input).
    private func syncPreedit(clearIfNeeded: Bool = true) {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "terminal.syncPreedit",
                startedAt: typingTimingStart,
                extra: "markedLength=\(markedText.length) clearIfNeeded=\(clearIfNeeded ? 1 : 0)"
            )
        }
#endif
        guard let surface = surface else { return }

        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8CString.count
            if len > 0 {
                str.withCString { ptr in
                    // Subtract 1 for the null terminator
                    ghostty_surface_preedit(surface, ptr, UInt(len - 1))
                }
            }
        } else if clearIfNeeded {
            // If we had marked text before but don't now, we're no longer
            // in a preedit state so we can clear it.
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return []
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.length > 0,
              let snapshot = readSelectionSnapshot() else { return nil }
        actualRange?.pointee = snapshot.range
        return NSAttributedString(string: snapshot.string)
    }

    func characterIndex(for point: NSPoint) -> Int {
        return selectedRange().location
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window = self.window else {
            return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        }

        // Use Ghostty's IME point API for accurate cursor position if available.
        var x: Double = 0
        var y: Double = 0
        var w: Double = cellSize.width
        var h: Double = cellSize.height
#if DEBUG
        if range.length > 0,
           range != selectedRange(),
           let snapshot = readSelectionSnapshot() {
            x = snapshot.topLeft.x - 2
            y = snapshot.topLeft.y + 2
        } else if let override = imePointOverrideForTesting {
            x = override.x
            y = override.y
            w = override.width
            h = override.height
        } else if let surface = surface {
            ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        }
#else
        if range.length > 0,
           range != selectedRange(),
           let snapshot = readSelectionSnapshot() {
            x = snapshot.topLeft.x - 2
            y = snapshot.topLeft.y + 2
        } else if let surface = surface {
            ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        }
#endif

        if range.length == 0, w > 0 {
            // Dictation expects a caret rect for insertion points rather than a box.
            w = 0
        }

        // Ghostty coordinates are top-left origin; AppKit expects bottom-left.
        let viewRect = NSRect(
            x: x,
            y: frame.size.height - y,
            width: w,
            height: max(h, cellSize.height)
        )
        let winRect = convert(viewRect, to: nil)
        return window.convertToScreen(winRect)
    }

    func attributedString() -> NSAttributedString {
        if markedText.length > 0 {
            return NSAttributedString(attributedString: markedText)
        }
        if let snapshot = readSelectionSnapshot(), !snapshot.string.isEmpty {
            return NSAttributedString(string: snapshot.string)
        }
        return NSAttributedString(string: "")
    }

    func windowLevel() -> Int {
        Int(window?.level.rawValue ?? NSWindow.Level.normal.rawValue)
    }

    @available(macOS 14.0, *)
    var unionRectInVisibleSelectedRange: NSRect {
        firstRect(forCharacterRange: selectedRange(), actualRange: nil)
    }

    @available(macOS 14.0, *)
    var documentVisibleRect: NSRect {
        visibleDocumentRectInScreenCoordinates()
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "terminal.insertText",
                startedAt: typingTimingStart,
                event: NSApp.currentEvent,
                extra: "replacementLocation=\(replacementRange.location) replacementLength=\(replacementRange.length)"
            )
        }
#endif
        // Get the string value
        var chars = ""
        switch string {
        case let v as NSAttributedString:
            chars = v.string
        case let v as String:
            chars = v
        default:
            return
        }

        // Clear marked text since we're inserting
        unmarkText()

        // Some IME/input-method paths call insertText with an empty payload to
        // flush state. There is no terminal text to send in that case.
        guard !chars.isEmpty else { return }

#if DEBUG
        if NSApp.currentEvent == nil {
            dlog("ime.insertText.noEvent len=\(chars.count)")
        }
#endif

        // If we have an accumulator, we're in a keyDown event - accumulate the text
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(chars)
            return
        }

        // Otherwise send directly to the terminal
        sendTextToSurface(chars)
    }
}

// MARK: - SwiftUI Wrapper

struct GhosttyTerminalView: NSViewRepresentable {
    @Environment(\.paneDropZone) var paneDropZone

    let terminalSurface: TerminalSurface
    var areaId: UUID? = nil
    var isActive: Bool = true
    var isVisibleInUI: Bool = true
    var portalZPriority: Int = 0
    var showsInactiveOverlay: Bool = false
    var showsUnreadNotificationRing: Bool = false
    var inactiveOverlayColor: NSColor = .clear
    var inactiveOverlayOpacity: Double = 0
    var searchState: TerminalSurface.SearchState? = nil
    var reattachToken: UInt64 = 0
    var workspaceFrameStyle: PortalWorkspaceFrameStyle? = nil
    var onFocus: ((UUID) -> Void)? = nil
    var onTriggerFlash: (() -> Void)? = nil
    /// Workspace-scoped runtime for the pane-interaction overlay (close-confirm,
    /// rename, socket-triggered consent). `nil` is permitted — when nil, no overlay is
    /// attached, which is the expected state for preview/test-only contexts.
    var paneInteractionRuntime: AreaInteractionRuntime? = nil
    var paneInteractionPanelId: UUID? = nil

    private final class HostContainerView: NSView {
        private var representedSurfaceId: UUID?
        private var representedAreaId: UUID?
        private(set) var portalHostOrder: UInt64 = 0

        func representSurface(_ id: UUID, areaId: UUID?) {
            guard representedSurfaceId != id || representedAreaId != areaId else { return }
            representedSurfaceId = id
            representedAreaId = areaId
            portalHostOrder = TerminalSurface.allocatePortalHostOrder()
        }
        var onDidMoveToWindow: (() -> Void)?
        var onGeometryChanged: (() -> Void)?
        private(set) var geometryRevision: UInt64 = 0
        private var lastReportedGeometryState: GeometryState?

        private struct GeometryState: Equatable {
            let frame: CGRect
            let bounds: CGRect
            let windowNumber: Int?
            let superviewID: ObjectIdentifier?
        }

        private func currentGeometryState() -> GeometryState {
            GeometryState(
                frame: frame,
                bounds: bounds,
                windowNumber: window?.windowNumber,
                superviewID: superview.map(ObjectIdentifier.init)
            )
        }

        private func notifyGeometryChangedIfNeeded() {
            let state = currentGeometryState()
            guard state != lastReportedGeometryState else { return }
            lastReportedGeometryState = state
            geometryRevision &+= 1
            onGeometryChanged?()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onDidMoveToWindow?()
            notifyGeometryChangedIfNeeded()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            notifyGeometryChangedIfNeeded()
        }

        override func layout() {
            super.layout()
            notifyGeometryChangedIfNeeded()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            notifyGeometryChangedIfNeeded()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            notifyGeometryChangedIfNeeded()
        }
    }

    final class Coordinator {
        var attachGeneration: Int = 0
        // Track the latest desired state so attach retries can re-apply focus after re-parenting.
        var desiredIsActive: Bool = true
        var desiredIsVisibleInUI: Bool = true
        var desiredShowsUnreadNotificationRing: Bool = false
        var desiredPortalZPriority: Int = 0
        var desiredWorkspaceFrameStyle: PortalWorkspaceFrameStyle?
        var lastBoundHostId: ObjectIdentifier?
        var lastPaneDropZone: DropZone?
        var lastSynchronizedHostGeometryRevision: UInt64 = 0
        weak var hostedView: GhosttySurfaceScrollView?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func shouldApplyImmediateHostedStateUpdate(
        hostedViewHasSuperview: Bool,
        isBoundToCurrentHost: Bool
    ) -> Bool {
        // If this update originates from a stale/replaced host while the hosted view is
        // already attached elsewhere, do not mutate visibility/active state here.
        if isBoundToCurrentHost { return true }
        return !hostedViewHasSuperview
    }

    static func shouldSynchronizePortalGeometryImmediately(
        hostInLiveResize: Bool,
        windowInLiveResize: Bool,
        interactiveGeometryResizeActive: Bool
    ) -> Bool {
        hostInLiveResize || windowInLiveResize || interactiveGeometryResizeActive
    }

    private static func synchronizePortalGeometry(
        for host: HostContainerView,
        coordinator: Coordinator
    ) {
        let geometryRevision = host.geometryRevision
        guard coordinator.lastSynchronizedHostGeometryRevision != geometryRevision else { return }
        coordinator.lastSynchronizedHostGeometryRevision = geometryRevision
        let window = host.window
        if shouldSynchronizePortalGeometryImmediately(
            hostInLiveResize: host.inLiveResize,
            windowInLiveResize: window?.inLiveResize == true,
            interactiveGeometryResizeActive: TerminalWindowPortalRegistry.isInteractiveGeometryResizeActive
        ) {
            TerminalWindowPortalRegistry.synchronizeForAnchor(host)
            return
        }
        // Avoid synchronizing the terminal portal while AppKit is still inside
        // the current layout turn. Re-entrant syncs here can wedge window resize
        // handling and leave the app spinning on the wait cursor.
        guard let window else { return }
        TerminalWindowPortalRegistry.scheduleExternalGeometrySynchronize(for: window, trigger: "hostGeometryRevision")
    }

    func makeNSView(context: Context) -> NSView {
        let container = HostContainerView()
        container.representSurface(terminalSurface.id, areaId: areaId)
        container.wantsLayer = false
        // The actual terminal surface lives in the AppKit portal layer above SwiftUI.
        // This empty placeholder should not be walked by the accessibility subsystem.
        container.setAccessibilityRole(.none)
        container.setAccessibilityElement(false)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let hostedView = terminalSurface.hostedView
        let coordinator = context.coordinator
        let previousDesiredIsActive = coordinator.desiredIsActive
        let previousDesiredIsVisibleInUI = coordinator.desiredIsVisibleInUI
        let previousDesiredShowsUnreadNotificationRing = coordinator.desiredShowsUnreadNotificationRing
        let previousDesiredPortalZPriority = coordinator.desiredPortalZPriority
        let activeWorkspaceFrameStyle = isVisibleInUI ? workspaceFrameStyle : nil
        let previousDesiredWorkspaceFrameStyle = coordinator.desiredWorkspaceFrameStyle
        let desiredStateChanged =
            previousDesiredIsActive != isActive ||
            previousDesiredIsVisibleInUI != isVisibleInUI ||
            previousDesiredPortalZPriority != portalZPriority ||
            previousDesiredWorkspaceFrameStyle != activeWorkspaceFrameStyle
        coordinator.desiredIsActive = isActive
        coordinator.desiredIsVisibleInUI = isVisibleInUI
        coordinator.desiredShowsUnreadNotificationRing = showsUnreadNotificationRing
        coordinator.desiredPortalZPriority = portalZPriority
        coordinator.desiredWorkspaceFrameStyle = activeWorkspaceFrameStyle
        coordinator.hostedView = hostedView
#if DEBUG
        if desiredStateChanged {
            if let snapshot = AppDelegate.shared?.workspaceManager?.debugCurrentWorkspaceSwitchSnapshot() {
                let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
                dlog(
                    "ws.swiftui.update id=\(snapshot.id) dt=\(String(format: "%.2fms", dtMs)) " +
                    "surface=\(terminalSurface.id.uuidString.prefix(5)) visible=\(isVisibleInUI ? 1 : 0) " +
                    "active=\(isActive ? 1 : 0) z=\(portalZPriority) " +
                    "hostWindow=\(nsView.window != nil ? 1 : 0) hostedWindow=\(hostedView.window != nil ? 1 : 0) " +
                    "hostedSuperview=\(hostedView.superview != nil ? 1 : 0)"
                )
            } else {
                dlog(
                    "ws.swiftui.update id=none surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                    "visible=\(isVisibleInUI ? 1 : 0) active=\(isActive ? 1 : 0) z=\(portalZPriority) " +
                    "hostWindow=\(nsView.window != nil ? 1 : 0) hostedWindow=\(hostedView.window != nil ? 1 : 0) " +
                    "hostedSuperview=\(hostedView.superview != nil ? 1 : 0)"
                )
            }
        }
#endif
        if desiredStateChanged,
           let signpostID = AppDelegate.shared?.workspaceManager?.currentSwitchSignpostID {
            WorkspaceSwitchSignpost.event(
                signpostID,
                "swiftui.update",
                "surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "visible=\(isVisibleInUI ? 1 : 0) active=\(isActive ? 1 : 0) z=\(portalZPriority) " +
                "hostWindow=\(nsView.window != nil ? 1 : 0)"
            )
        }

        // Resolve anew for deferred callbacks: a captured area match becomes stale
        // when a tab moves while SwiftUI keeps the old host alive.
        func currentAreaId() -> UUID? {
            guard areaId != nil,
                  let manager = AppDelegate.shared?.workspaceManagerFor(workspaceId: terminalSurface.workspaceId),
                  let workspace = manager.workspaces.first(where: { $0.id == terminalSurface.workspaceId }) else {
                return nil
            }
            return workspace.paneId(forPanelId: terminalSurface.id)?.id
        }
        let hostContainer = nsView as? HostContainerView
        hostContainer?.representSurface(terminalSurface.id, areaId: areaId)
        let hostOwnsPortalNow = hostContainer.map { host in
            terminalSurface.claimPortalHost(
                hostId: ObjectIdentifier(host),
                order: host.portalHostOrder,
                areaId: areaId,
                currentAreaId: currentAreaId(),
                inWindow: host.window != nil,
                bounds: host.bounds,
                reason: "update"
            )
        } ?? true

        // Apply this again when a deferred host first wins its lease. A replaced
        // host must not overwrite its successor's interaction handlers.
        func applyOwnedHostedState() {
            hostedView.attachSurface(terminalSurface)
            hostedView.setFocusHandler { onFocus?(terminalSurface.id) }
            hostedView.setTriggerFlashHandler(onTriggerFlash)
            hostedView.setInactiveOverlay(
                color: inactiveOverlayColor,
                opacity: CGFloat(inactiveOverlayOpacity),
                visible: showsInactiveOverlay
            )
            hostedView.setNotificationRing(visible: showsUnreadNotificationRing)
            hostedView.setSearchOverlay(searchState: searchState)
            if let runtime = paneInteractionRuntime,
               let panelId = paneInteractionPanelId {
                hostedView.attachPaneInteraction(runtime: runtime, panelId: panelId)
            }
            hostedView.syncKeyStateIndicator(text: terminalSurface.currentKeyStateIndicatorText)
        }
        if hostOwnsPortalNow { applyOwnedHostedState() }
        let portalExpectedSurfaceId = terminalSurface.id
        let portalExpectedGeneration = terminalSurface.portalBindingGeneration()
        func portalBindingStillLive() -> Bool {
            terminalSurface.canAcceptPortalBinding(
                expectedSurfaceId: portalExpectedSurfaceId,
                expectedGeneration: portalExpectedGeneration
            )
        }
        let forwardedDropZone = isVisibleInUI ? paneDropZone : nil
#if DEBUG
        if coordinator.lastPaneDropZone != paneDropZone {
            let oldZone = coordinator.lastPaneDropZone.map { String(describing: $0) } ?? "none"
            let newZone = paneDropZone.map { String(describing: $0) } ?? "none"
            dlog(
                "terminal.paneDropZone surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "old=\(oldZone) new=\(newZone) " +
                "active=\(isActive ? 1 : 0) visible=\(isVisibleInUI ? 1 : 0) " +
                "inWindow=\(hostedView.window != nil ? 1 : 0)"
            )
            coordinator.lastPaneDropZone = paneDropZone
        }
        if paneDropZone != nil, !isVisibleInUI {
            dlog(
                "terminal.paneDropZone.suppress surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "requested=\(String(describing: paneDropZone!)) visible=0 active=\(isActive ? 1 : 0)"
            )
        }
#endif
        if hostOwnsPortalNow {
            hostedView.setDropZoneOverlay(zone: forwardedDropZone)
        }

        coordinator.attachGeneration += 1
        let generation = coordinator.attachGeneration

        if let host = hostContainer {
            let hostOrder = host.portalHostOrder
            host.onDidMoveToWindow = { [weak host, weak hostedView, weak coordinator] in
                guard let host, let hostedView, let coordinator else { return }
                guard coordinator.attachGeneration == generation else { return }
                guard terminalSurface.claimPortalHost(
                    hostId: ObjectIdentifier(host),
                    order: hostOrder,
                    areaId: areaId,
                    currentAreaId: currentAreaId(),
                    inWindow: host.window != nil,
                    bounds: host.bounds,
                    reason: "didMoveToWindow"
                ) else { return }
                guard host.window != nil else { return }
                guard portalBindingStillLive() else { return }
                applyOwnedHostedState()
                // Phase 2: skip the bind here when the host's frame hasn't been laid
                // out yet. AppKit fires `viewDidMoveToWindow` during `addSubview`,
                // BEFORE SwiftUI's layout pass sizes the host. Binding now would
                // run with a zero anchor frame, hide the hosted view, and force
                // a second bind+sync cycle once the frame became real, which is
                // the source of the post-handoff layout cascade. `onGeometryChanged`
                // below performs the bind on the first geometry tick — by that
                // point the host has its real frame and the hosted view appears
                // in one pass.
                let hostBounds = host.bounds
                let geometryReady = hostBounds.width > 1 && hostBounds.height > 1
                if !geometryReady {
#if DEBUG
                    dlog(
                        "ws.hostState.deferBindOnDidMove surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                        "reason=hostBoundsNotReady visible=\(coordinator.desiredIsVisibleInUI ? 1 : 0) " +
                        "active=\(coordinator.desiredIsActive ? 1 : 0) z=\(coordinator.desiredPortalZPriority) " +
                        "bounds=\(String(format: "%.1fx%.1f", hostBounds.width, hostBounds.height))"
                    )
#endif
                    return
                }
                TerminalWindowPortalRegistry.bind(
                    hostedView: hostedView,
                    to: host,
                    visibleInUI: coordinator.desiredIsVisibleInUI,
                    zPriority: coordinator.desiredPortalZPriority,
                    workspaceFrameStyle: coordinator.desiredWorkspaceFrameStyle,
                    expectedSurfaceId: portalExpectedSurfaceId,
                    expectedGeneration: portalExpectedGeneration
                )
                coordinator.lastBoundHostId = ObjectIdentifier(host)
                coordinator.lastSynchronizedHostGeometryRevision = host.geometryRevision
                hostedView.setVisibleInUI(coordinator.desiredIsVisibleInUI)
                hostedView.setActive(coordinator.desiredIsActive)
                hostedView.setNotificationRing(visible: coordinator.desiredShowsUnreadNotificationRing)
            }
            host.onGeometryChanged = { [weak host, weak hostedView, weak coordinator] in
                guard let host, let hostedView, let coordinator else { return }
                guard coordinator.attachGeneration == generation else { return }
                guard terminalSurface.claimPortalHost(
                    hostId: ObjectIdentifier(host),
                    order: hostOrder,
                    areaId: areaId,
                    currentAreaId: currentAreaId(),
                    inWindow: host.window != nil,
                    bounds: host.bounds,
                    reason: "geometryChanged"
                ) else { return }
                guard portalBindingStillLive() else { return }
                applyOwnedHostedState()
                let hostId = ObjectIdentifier(host)
                if host.window != nil,
                   (coordinator.lastBoundHostId != hostId ||
                    !TerminalWindowPortalRegistry.isHostedView(hostedView, boundTo: host)) {
#if DEBUG
                    dlog(
                        "ws.hostState.rebindOnGeometry surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                        "reason=portalEntryMissing visible=\(coordinator.desiredIsVisibleInUI ? 1 : 0) " +
                        "active=\(coordinator.desiredIsActive ? 1 : 0) z=\(coordinator.desiredPortalZPriority)"
                    )
#endif
                    TerminalWindowPortalRegistry.bind(
                        hostedView: hostedView,
                        to: host,
                        visibleInUI: coordinator.desiredIsVisibleInUI,
                        zPriority: coordinator.desiredPortalZPriority,
                        workspaceFrameStyle: coordinator.desiredWorkspaceFrameStyle,
                        expectedSurfaceId: portalExpectedSurfaceId,
                        expectedGeneration: portalExpectedGeneration
                    )
                    coordinator.lastBoundHostId = hostId
                    hostedView.setVisibleInUI(coordinator.desiredIsVisibleInUI)
                    hostedView.setActive(coordinator.desiredIsActive)
                    hostedView.setNotificationRing(visible: coordinator.desiredShowsUnreadNotificationRing)
                }
                Self.synchronizePortalGeometry(
                    for: host,
                    coordinator: coordinator
                )
            }
            if !terminalSurface.isPortalHostCandidate(host, order: hostOrder) {
                terminalSurface.registerPortalHostCandidate(host, order: hostOrder) { [weak host] in
                    // Only a host that can show the terminal now takes a re-offered
                    // lease; one still outside a window claims on its own later.
                    guard let host, host.portalHostOrder == hostOrder, host.window != nil,
                          host.bounds.width > 1, host.bounds.height > 1 else { return }
                    host.onGeometryChanged?()
                }
            }

            if host.window != nil, hostOwnsPortalNow {
                let portalBindingLive = portalBindingStillLive()
                let hostId = ObjectIdentifier(host)
                let geometryRevision = host.geometryRevision
                let portalEntryMissing = !TerminalWindowPortalRegistry.isHostedView(hostedView, boundTo: host)
                let shouldBindNow =
                    coordinator.lastBoundHostId != hostId ||
                    hostedView.superview == nil ||
                    portalEntryMissing ||
                    previousDesiredIsVisibleInUI != isVisibleInUI ||
                    previousDesiredShowsUnreadNotificationRing != showsUnreadNotificationRing ||
                    previousDesiredPortalZPriority != portalZPriority ||
                    previousDesiredWorkspaceFrameStyle != activeWorkspaceFrameStyle
                if portalBindingLive && shouldBindNow {
#if DEBUG
                    if portalEntryMissing {
                        dlog(
                            "ws.hostState.rebindOnUpdate surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                            "reason=portalEntryMissing visible=\(coordinator.desiredIsVisibleInUI ? 1 : 0) " +
                            "active=\(coordinator.desiredIsActive ? 1 : 0) z=\(coordinator.desiredPortalZPriority)"
                        )
                    }
#endif
                    TerminalWindowPortalRegistry.bind(
                        hostedView: hostedView,
                        to: host,
                        visibleInUI: coordinator.desiredIsVisibleInUI,
                        zPriority: coordinator.desiredPortalZPriority,
                        workspaceFrameStyle: coordinator.desiredWorkspaceFrameStyle,
                        expectedSurfaceId: portalExpectedSurfaceId,
                        expectedGeneration: portalExpectedGeneration
                    )
                    coordinator.lastBoundHostId = hostId
                    coordinator.lastSynchronizedHostGeometryRevision = geometryRevision
                } else if portalBindingLive {
                    TerminalWindowPortalRegistry.updateWorkspaceFrameStyle(
                        for: hostedView,
                        style: coordinator.desiredWorkspaceFrameStyle
                    )
                }
                if portalBindingLive && coordinator.lastSynchronizedHostGeometryRevision != geometryRevision {
                    Self.synchronizePortalGeometry(
                        for: host,
                        coordinator: coordinator
                    )
                }
            } else if hostOwnsPortalNow, portalBindingStillLive() {
                // Bind is deferred until host moves into a window. Update the
                // existing portal entry's visibleInUI now so that any portal sync
                // that runs before the deferred bind completes won't hide the view.
#if DEBUG
                if desiredStateChanged {
                    dlog(
                        "ws.hostState.deferBind surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                        "reason=hostNoWindow visible=\(coordinator.desiredIsVisibleInUI ? 1 : 0) " +
                        "active=\(coordinator.desiredIsActive ? 1 : 0) z=\(coordinator.desiredPortalZPriority) " +
                        "hostedWindow=\(hostedView.window != nil ? 1 : 0) hostedSuperview=\(hostedView.superview != nil ? 1 : 0)"
                    )
                }
#endif
                TerminalWindowPortalRegistry.updateEntryVisibility(
                    for: hostedView,
                    visibleInUI: coordinator.desiredIsVisibleInUI
                )
                TerminalWindowPortalRegistry.updateWorkspaceFrameStyle(
                    for: hostedView,
                    style: coordinator.desiredWorkspaceFrameStyle
                )
            }
        }

        let hostWindowAttached = hostContainer?.window != nil
        let isBoundToCurrentHost = hostContainer.map { host in
            TerminalWindowPortalRegistry.isHostedView(hostedView, boundTo: host)
        } ?? true
        let shouldApplyImmediateHostedState = hostOwnsPortalNow && Self.shouldApplyImmediateHostedStateUpdate(
            hostedViewHasSuperview: hostedView.superview != nil,
            isBoundToCurrentHost: isBoundToCurrentHost
        )

        if portalBindingStillLive() && shouldApplyImmediateHostedState {
            hostedView.setVisibleInUI(isVisibleInUI)
            hostedView.setActive(isActive)
        } else {
            // Preserve portal entry visibility while a stale host is still receiving SwiftUI updates.
            // The currently bound host remains authoritative for immediate visible/active state.
#if DEBUG
            if desiredStateChanged {
                dlog(
                    "ws.hostState.deferApply surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                    "reason=\(hostOwnsPortalNow ? "staleHostBinding" : "hostOwnershipRejected") " +
                    "hostWindow=\(hostWindowAttached ? 1 : 0) " +
                    "boundToCurrent=\(isBoundToCurrentHost ? 1 : 0) hostedSuperview=\(hostedView.superview != nil ? 1 : 0) " +
                    "visible=\(isVisibleInUI ? 1 : 0) active=\(isActive ? 1 : 0)"
                )
            }
#endif
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.attachGeneration += 1
        coordinator.desiredIsActive = false
        coordinator.desiredIsVisibleInUI = false
        coordinator.desiredShowsUnreadNotificationRing = false
        coordinator.desiredPortalZPriority = 0
        coordinator.desiredWorkspaceFrameStyle = nil
        coordinator.lastBoundHostId = nil
        let hostedView = coordinator.hostedView
#if DEBUG
        if let hostedView {
            if let snapshot = AppDelegate.shared?.workspaceManager?.debugCurrentWorkspaceSwitchSnapshot() {
                let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
                dlog(
                    "ws.swiftui.dismantle id=\(snapshot.id) dt=\(String(format: "%.2fms", dtMs)) " +
                    "surface=\(hostedView.debugSurfaceId?.uuidString.prefix(5) ?? "nil") " +
                    "inWindow=\(hostedView.window != nil ? 1 : 0)"
                )
            } else {
                dlog(
                    "ws.swiftui.dismantle id=none surface=\(hostedView.debugSurfaceId?.uuidString.prefix(5) ?? "nil") " +
                    "inWindow=\(hostedView.window != nil ? 1 : 0)"
                )
            }
        }
#endif
        if let hostedView,
           let signpostID = AppDelegate.shared?.workspaceManager?.currentSwitchSignpostID {
            WorkspaceSwitchSignpost.event(
                signpostID,
                "swiftui.dismantle",
                "surface=\(hostedView.debugSurfaceId?.uuidString.prefix(5) ?? "nil") " +
                "inWindow=\(hostedView.window != nil ? 1 : 0)"
            )
        }

        var releasedCurrentHost = false
        if let host = nsView as? HostContainerView {
            host.onDidMoveToWindow = nil
            host.onGeometryChanged = nil
            releasedCurrentHost = hostedView?.releaseOwnedPortalHost(
                hostId: ObjectIdentifier(host),
                order: host.portalHostOrder,
                reason: "dismantle"
            ) ?? false
        }

        // A stale dismantle cannot clear the replacement host's handlers or overlay.
        // Preserve visible/active state through SwiftUI's transient rebuilds.
        if releasedCurrentHost {
            hostedView?.setFocusHandler(nil)
            hostedView?.setTriggerFlashHandler(nil)
            hostedView?.setDropZoneOverlay(zone: nil)
        }
        coordinator.hostedView = nil

        nsView.subviews.forEach { $0.removeFromSuperview() }
    }
}

#if DEBUG
extension TerminalSurface {
    /// C11H-255 guest seam: what this terminal shows the moment it is shown
    /// again. A hidden terminal releases its GPU memory but keeps its last
    /// frame as the layer's contents; this reads that IOSurface's purgeable
    /// state and how much of it is non-zero, changing nothing.
    func debugLayerContentsProbe() -> [String: Any] {
        var surfaces: [[String: Any]] = []
        func visit(_ layer: CALayer) {
            if let contents = layer.contents {
                let object = contents as AnyObject
                if CFGetTypeID(object) == IOSurfaceGetTypeID() {
                    let surface = object as! IOSurfaceRef
                    var state: UInt32 = 0
                    IOSurfaceSetPurgeable(surface, IOSurfacePurgeabilityState.purgeableKeepCurrent.rawValue, &state)
                    var sampled = 0
                    var nonZero = 0
                    if state != IOSurfacePurgeabilityState.purgeableEmpty.rawValue,
                       IOSurfaceLock(surface, .readOnly, nil) == KERN_SUCCESS {
                        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
                        let size = IOSurfaceGetAllocSize(surface)
                        var offset = 0
                        while offset < size {
                            sampled += 1
                            if base[offset] != 0 { nonZero += 1 }
                            offset += 61
                        }
                        IOSurfaceUnlock(surface, .readOnly, nil)
                    }
                    let names = ["non_volatile", "volatile", "empty", "keep_current"]
                    surfaces.append([
                        "state": Int(state) < names.count ? names[Int(state)] : String(state),
                        "surface_id": IOSurfaceGetID(surface),
                        "width": IOSurfaceGetWidth(surface),
                        "height": IOSurfaceGetHeight(surface),
                        "sampled_bytes": sampled,
                        "non_zero_fraction": sampled > 0 ? Double(nonZero) / Double(sampled) : 0,
                        "layer_width": layer.bounds.width,
                        "layer_height": layer.bounds.height,
                    ])
                }
            }
            layer.sublayers?.forEach(visit)
        }
        if let layer = surfaceView.layer { visit(layer) }
        return [
            "surfaces": surfaces,
            "in_window": surfaceView.window != nil,
            "hidden": surfaceView.isHiddenOrHasHiddenAncestor,
        ]
    }

    /// The IOSurface ids this terminal's layer tree shows now.
    func debugLayerSurfaceIds() -> Set<UInt32> {
        var ids: Set<UInt32> = []
        func visit(_ layer: CALayer) {
            if let contents = layer.contents {
                let object = contents as AnyObject
                if CFGetTypeID(object) == IOSurfaceGetTypeID() {
                    ids.insert(IOSurfaceGetID(object as! IOSurfaceRef))
                }
            }
            layer.sublayers?.forEach(visit)
        }
        if let layer = surfaceView.layer { visit(layer) }
        return ids
    }
}

/// C11H-255 guest seam: times a show on the app's own clock. Once armed, it
/// records each workspace selection and, every 4 ms on the main thread, the
/// first moment each watched terminal's layer shows an IOSurface it did not
/// show when armed (a new frame) and any moment it shows none. The layer's
/// contents are set on the main thread, so a recorded time is at most one
/// tick after the frame was set. With `stallAfterSelectionMs`, the main
/// thread blocks once for that long right after the next selection: a
/// delayed-frame control for the measurement itself.
@MainActor
final class DebugFrameWatch {
    static let shared = DebugFrameWatch()

    private struct Watched {
        weak var surface: TerminalSurface?
        let baseline: Set<UInt32>
        var newFrameAt: CFTimeInterval?
        var newSurfaceId: UInt32?
        var clearedAt: CFTimeInterval?
    }

    private var watched: [(String, Watched)] = []
    private var selections: [[String: Any]] = []
    private var timer: Timer?
    private var armedAt: CFTimeInterval = 0
    private var deadline: CFTimeInterval = 0
    private var stallMs = 0
    private var stall: [String: Any]?

    private func ms(_ time: CFTimeInterval?) -> Any {
        guard let time else { return NSNull() }
        return ((time - armedAt) * 1000 * 10).rounded() / 10
    }

    func arm(_ targets: [(String, TerminalSurface)], stallAfterSelectionMs: Int, timeoutMs: Int) -> [String: Any] {
        timer?.invalidate()
        armedAt = CACurrentMediaTime()
        deadline = armedAt + Double(max(timeoutMs, 100)) / 1000
        selections = []
        stall = nil
        stallMs = max(stallAfterSelectionMs, 0)
        watched = targets.map { ($0.0, Watched(surface: $0.1, baseline: $0.1.debugLayerSurfaceIds())) }
        let timer = Timer(timeInterval: 0.004, repeats: true) { _ in
            MainActor.assumeIsolated { DebugFrameWatch.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return ["armed": watched.count,
                "baseline": Dictionary(uniqueKeysWithValues: watched.map { ($0.0, $0.1.baseline.sorted()) })]
    }

    func recordSelection(_ workspaceId: UUID) {
        guard timer != nil else { return }
        selections.append(["workspace_id": workspaceId.uuidString, "at_ms": ms(CACurrentMediaTime())])
        guard stallMs > 0 else { return }
        let stallFor = stallMs
        stallMs = 0
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let watch = DebugFrameWatch.shared
                let start = CACurrentMediaTime()
                usleep(UInt32(stallFor) * 1000)
                watch.stall = ["requested_ms": stallFor,
                               "start_ms": watch.ms(start),
                               "end_ms": watch.ms(CACurrentMediaTime())]
            }
        }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        var pending = false
        for index in watched.indices where watched[index].1.newFrameAt == nil {
            guard let surface = watched[index].1.surface else { continue }
            let ids = surface.debugLayerSurfaceIds()
            if ids.isEmpty, watched[index].1.clearedAt == nil {
                watched[index].1.clearedAt = now
            }
            if let fresh = ids.subtracting(watched[index].1.baseline).min() {
                watched[index].1.newFrameAt = now
                watched[index].1.newSurfaceId = fresh
            } else {
                pending = true
            }
        }
        if !pending || now > deadline {
            timer?.invalidate()
            timer = nil
        }
    }

    func read() -> [String: Any] {
        let panels = Dictionary(uniqueKeysWithValues: watched.map { key, item -> (String, [String: Any]) in
            (key, ["closed": item.surface == nil,
                   "baseline": item.baseline.sorted(),
                   "new_frame_ms": ms(item.newFrameAt),
                   "new_surface_id": item.newSurfaceId.map { Int($0) } as Any? ?? NSNull(),
                   "cleared_ms": ms(item.clearedAt)])
        })
        return ["now_ms": ms(CACurrentMediaTime()),
                "running": timer != nil,
                "selections": selections,
                "stall": stall as Any? ?? NSNull(),
                "panels": panels]
    }
}
#endif

// C11H-330: the terminal's bar fades with its flag banner when the banner leaves.
extension GhosttySurfaceScrollView: FlagEvaporationBarHost {
    func evaporationLowered() {}
}
