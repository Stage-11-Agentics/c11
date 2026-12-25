import Foundation

/// C11-257 Lane C: consuming an inbox at an agent's turn boundary.
///
/// Every consumer (`c11 mailbox recv --drain`, a harness hook drain, the stdin
/// push) claims an envelope by renaming `<inbox>/<ULID>.msg` into
/// `<inbox>/_read/<ULID>.msg` *before* it prints or types the message. The
/// rename is the lock: when two consumers race, exactly one rename succeeds
/// and the other finds the file gone and skips it. `_read/` is history for the
/// messages page, never a source for re-delivery; `recv` reads only the inbox
/// root.
///
/// Pure file I/O plus pure formatting, shared by the app and the CLI so the
/// claim semantics and the hook wire shapes are covered by `c11LogicTests`.
enum MailboxDrain {

    static let readDirectoryName = "_read"

    static func readURL(inbox: URL) -> URL {
        inbox.appendingPathComponent(readDirectoryName, isDirectory: true)
    }

    /// Envelope files waiting in the inbox root, oldest first (ULID order).
    static func pendingEntries(
        inbox: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        let entries = (try? fileManager.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: nil
        )) ?? []
        return entries
            .filter { $0.pathExtension == MailboxLayout.envelopeExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The pinned C5 inbox of one tab: `<mailboxes>/<tab-uuid-lowercased>/`.
    /// The hook drain computes it from `C11_TAB_ID` alone, so a turn boundary
    /// never waits on the socket to learn which inbox is its own.
    static func panelInboxURL(mailboxesRoot: URL, panelId: UUID) -> URL {
        mailboxesRoot.appendingPathComponent(panelId.uuidString.lowercased(), isDirectory: true)
    }

    /// Inboxes of one panel, from the filesystem alone.
    ///
    /// The process's `C11_WORKSPACE_ID` can go stale when a panel moves. If
    /// its preferred inbox has pending mail and still matches the live owner,
    /// use it directly without listing every workspace. On a miss, reuse the
    /// per-panel scan cache for five minutes before refreshing it. A live
    /// lookup that confirms the panel moved bypasses that cache so every
    /// retained inbox is checked and intermediate-workspace mail is not
    /// skipped. Panel UUIDs are unique, so every matching
    /// `workspaces/*/mailboxes/<panel-uuid>/` belongs to it.
    static func panelInboxURLs(
        workspacesRoot: URL,
        preferredWorkspaceId: UUID?,
        currentWorkspaceId: UUID? = nil,
        scanWhenOwnerUnknown: Bool = false,
        panelId: UUID,
        scanCache: URL? = nil,
        scanInterval: TimeInterval = 300,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> [URL] {
        func isDirectory(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        func inbox(workspace: String) -> URL {
            workspacesRoot
                .appendingPathComponent(workspace, isDirectory: true)
                .appendingPathComponent(MailboxLayout.mailboxesDirectoryName, isDirectory: true)
                .appendingPathComponent(panelId.uuidString.lowercased(), isDirectory: true)
        }

        var result: [URL] = []
        if let preferredWorkspaceId {
            let preferred = inbox(workspace: preferredWorkspaceId.uuidString)
            if isDirectory(preferred) {
                result.append(preferred)
            }
        }

        // A hook's environment can retain the workspace where the panel was
        // created. When the caller can identify the panel's live workspace,
        // include that direct path too so mail left in both locations is
        // drained in one turn. This check is constant-time and does not list
        // the workspace root.
        if let currentWorkspaceId,
           currentWorkspaceId != preferredWorkspaceId {
            let current = inbox(workspace: currentWorkspaceId.uuidString)
            if isDirectory(current), !result.contains(where: { $0.path == current.path }) {
                result.append(current)
            }
        }

        var bypassScanCache = false
        if let preferredWorkspaceId,
           let preferred = result.first(where: { workspaceId(ofInbox: $0) == preferredWorkspaceId }),
           !pendingEntries(inbox: preferred, fileManager: fileManager).isEmpty {
            if currentWorkspaceId == preferredWorkspaceId || (currentWorkspaceId == nil && !scanWhenOwnerUnknown) {
                // The ordinary path avoids enumerating thousands of unrelated
                // workspaces. With no live answer, deliver this inbox now;
                // the next Claude Stop boundary can find a moved inbox if
                // needed. Generic hook-format receives may request a scan
                // here because they have no live-owner lookup.
                return result
            }
            // The live owner differs from the pinned workspace. Scan for
            // retained inboxes from any intermediate moves (A -> B -> C), or
            // generic receives have no live-owner answer. This is the only
            // path that deliberately bypasses the scan cache.
            bypassScanCache = true
        }

        let found: [URL]
        if !bypassScanCache,
           let scanCache,
           let modified = (try? fileManager.attributesOfItem(atPath: scanCache.path))?[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < scanInterval,
           let text = try? String(contentsOf: scanCache, encoding: .utf8) {
            found = text.split(separator: "\n").map {
                URL(fileURLWithPath: String($0), isDirectory: true)
            }
        } else {
            let workspaces = (try? fileManager.contentsOfDirectory(atPath: workspacesRoot.path)) ?? []
            found = workspaces.map { inbox(workspace: $0) }.filter(isDirectory)
            if let scanCache {
                try? fileManager.createDirectory(
                    at: scanCache.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? found.map(\.path).joined(separator: "\n")
                    .write(to: scanCache, atomically: true, encoding: .utf8)
            }
        }
        for candidate in found
        where isDirectory(candidate) && !result.contains(where: { $0.path == candidate.path }) {
            result.append(candidate)
        }
        return result
    }

    /// The workspace UUID an inbox directory lives under
    /// (`workspaces/<uuid>/mailboxes/<inbox>/`).
    static func workspaceId(ofInbox inbox: URL) -> UUID? {
        UUID(uuidString: inbox.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent)
    }

    /// A file operation that failed with the mail still on disk (C11-756).
    /// Distinct from "another consumer took it", which is not a failure.
    struct Failure: Error, Equatable, CustomStringConvertible {
        enum Operation: Equatable { case createReadFolder, moveToRead, read, putBack }
        let operation: Operation
        /// The folder or file the operation needed.
        let path: String
        let code: Int32

        var reason: String { String(cString: strerror(code)) }

        var description: String {
            let format: String
            switch operation {
            case .createReadFolder:
                format = String(localized: "mailbox.cli.error.claim-create-folder",
                    defaultValue: "c11 could not mark mail read: creating the folder %@ failed (%@). The mail is still unread and will be shown again.")
            case .moveToRead:
                format = String(localized: "mailbox.cli.error.claim-move",
                    defaultValue: "c11 could not mark mail read: moving it into %@ failed (%@). The mail is still unread and will be shown again.")
            case .read:
                format = String(localized: "mailbox.cli.error.read-failed",
                    defaultValue: "c11 could not read %@ (%@).")
            case .putBack:
                format = String(localized: "mailbox.cli.error.put-back",
                    defaultValue: "c11 could not put mail it did not deliver back in the inbox. It is saved at %@ (%@).")
            }
            return String(format: format, path, reason)
        }
    }

    enum ClaimOutcome: Equatable {
        case claimed(URL)
        /// Another consumer took it, or it was a copy of a message already read.
        case gone
        /// It is still in the inbox and this caller could not move it.
        case failed(Failure)
    }

    /// Why a file could not be read, or nil when it is simply not there any
    /// more: another consumer took it.
    static func readFailure(_ file: URL) -> Failure? {
        let path = file.path
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        var code = errno
        if fd >= 0 {
            // Readable by now: a peer put it back, or it was only just made.
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            code = errno
            close(fd)
            if count >= 0 { return nil }
        }
        return code == ENOENT ? nil : Failure(operation: .read, path: path, code: code)
    }

    /// Why a folder could not be listed; nil when it can be, or when there is
    /// none. `pendingEntries` reads both an empty and an unlistable inbox as
    /// no mail, so a caller that reports to someone asks this too.
    static func listingFailure(_ folder: URL) -> Failure? {
        guard let directory = opendir(folder.path) else {
            let code = errno
            return code == ENOENT || code == ENOTDIR ? nil : Failure(operation: .read, path: folder.path, code: code)
        }
        closedir(directory)
        return nil
    }

    /// The inboxes of one panel, in any workspace, that could not be listed.
    /// `panelInboxURLs` leaves out an inbox it cannot see, so mail kept in a
    /// workspace the panel left would be missed without a word. `includingRead`
    /// asks the same of each inbox's `_read/`.
    static func panelInboxFailures(
        workspacesRoot: URL,
        panelId: UUID,
        includingRead: Bool = false,
        fileManager: FileManager = .default
    ) -> [Failure] {
        if let failure = listingFailure(workspacesRoot) { return [failure] }
        return ((try? fileManager.contentsOfDirectory(atPath: workspacesRoot.path)) ?? []).compactMap { workspace in
            let inbox = panelInboxURL(
                mailboxesRoot: workspacesRoot
                    .appendingPathComponent(workspace, isDirectory: true)
                    .appendingPathComponent(MailboxLayout.mailboxesDirectoryName, isDirectory: true),
                panelId: panelId
            )
            return listingFailure(inbox) ?? (includingRead ? listingFailure(readURL(inbox: inbox)) : nil)
        }
    }

    /// The dispatch logs that could not be read, across every workspace.
    static func dispatchLogFailures(workspacesRoot: URL, fileManager: FileManager = .default) -> [Failure] {
        if let failure = listingFailure(workspacesRoot) { return [failure] }
        return ((try? fileManager.contentsOfDirectory(atPath: workspacesRoot.path)) ?? [])
            .filter { UUID(uuidString: $0) != nil }
            .compactMap { workspace in
                readFailure(workspacesRoot
                    .appendingPathComponent(workspace, isDirectory: true)
                    .appendingPathComponent(MailboxLayout.mailboxesDirectoryName, isDirectory: true)
                    .appendingPathComponent(MailboxLayout.dispatchLogFileName, isDirectory: false))
            }
    }

    /// `claimOutcome` for a caller that only needs to know whether it owns the
    /// message now: the claimed file's new URL, else nil.
    static func claim(_ entry: URL, fileManager: FileManager = .default) -> URL? {
        guard case .claimed(let url) = claimOutcome(entry, fileManager: fileManager) else { return nil }
        return url
    }

    /// Claims one inbox entry by renaming it into `_read/`. `rename(2)` is
    /// atomic within the inbox's volume, so at most one caller ever gets
    /// `.claimed` for a given entry.
    ///
    /// C11H-360: a claim never replaces a copy `_read/` already holds. An
    /// entry whose id is already read is either the same message again (its
    /// bytes match: the copy is dropped and nothing is claimed) or a different
    /// message under a reused id (claimed under a freshly minted id, so both
    /// stay and the read copy keeps its text).
    static func claimOutcome(
        _ entry: URL,
        fileManager: FileManager = .default,
        retry: Bool = true
    ) -> ClaimOutcome {
        let readDir = readURL(inbox: entry.deletingLastPathComponent())
        var createFailure: Int32?
        do {
            try fileManager.createDirectory(
                at: readDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            createFailure = MailboxIO.posixCode(of: error)
        }
        let target = readDir.appendingPathComponent(claimedName(for: entry))
        var code = renameExclusive(entry, to: target)
        if code == 0 { return .claimed(target) }
        if code == EEXIST {
            if let held = try? Data(contentsOf: target), let pending = try? Data(contentsOf: entry), held == pending {
                let failure = unlink(entry.path) == 0 ? 0 : errno
                if failure == 0 || failure == ENOENT { return .gone }
                return .failed(Failure(operation: .moveToRead, path: readDir.path, code: failure))
            }
            let fresh = readDir.appendingPathComponent(MailboxLayout.envelopeFilename(id: MailboxULID.make()))
            code = renameExclusive(entry, to: fresh)
            if code == 0 { return .claimed(fresh) }
        }
        // ENOENT is a lost race when the entry is gone. When it is there, either
        // `_read/` is missing or the winner put the entry back: try once more.
        var info = stat()
        let missing = lstat(entry.path, &info) == 0 ? 0 : errno
        if missing == ENOENT { return .gone }
        if code == ENOENT, createFailure == nil, retry {
            return claimOutcome(entry, fileManager: fileManager, retry: false)
        }
        if let createFailure, code == ENOENT {
            return .failed(Failure(operation: .createReadFolder, path: readDir.path, code: createFailure))
        }
        return .failed(Failure(operation: .moveToRead, path: readDir.path, code: code))
    }

    /// `rename(2)` that never replaces an existing target: 0, or the errno
    /// (`EEXIST` when the target is there). A volume without `RENAME_EXCL`
    /// checks first, then renames.
    static func renameExclusive(_ source: URL, to target: URL) -> Int32 {
        #if !os(macOS)
        // C11H-392: Linux: link(2) refuses an existing target, then the old name goes.
        guard link(source.path, target.path) == 0 else { return errno }
        return unlink(source.path) == 0 ? 0 : errno
        #else
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let failure = errno
        guard failure == ENOTSUP || failure == EINVAL else { return failure }
        if access(target.path, F_OK) == 0 { return EEXIST }
        return rename(source.path, target.path) == 0 ? 0 : errno
        #endif
    }

    /// The name an entry gets under `_read/`. Envelopes the dispatcher wrote
    /// are named by their ULID and keep it. A file dropped into an inbox by
    /// hand (`0note.msg`) gets a freshly minted ULID, so every delivered
    /// message has a globally unique id: the id it is recorded under, and the
    /// name its body keeps under `_read/`.
    static func claimedName(for entry: URL) -> String {
        let stem = idFromFilename(entry)
        if isULID(stem) { return entry.lastPathComponent }
        return MailboxLayout.envelopeFilename(id: MailboxULID.make())
    }

    /// `--in-reply-to` accepts the short id an agent saw in a `<c11-msg>`
    /// block. A unique match among the caller's own messages, read or unread,
    /// expands to the full ULID; anything else comes back unchanged for the
    /// envelope's ULID check to accept or refuse.
    static func expandReplyId(_ value: String, inboxes: [URL], fileManager: FileManager = .default) -> String {
        guard !isULID(value), (4..<26).contains(value.count) else { return value }
        let suffix = value.uppercased()
        let matches = Set(inboxes.flatMap { [$0, readURL(inbox: $0)] }.flatMap { directory in
            ((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
                .filter { $0.hasSuffix("." + MailboxLayout.envelopeExtension) }
                .map { String($0.dropLast(MailboxLayout.envelopeExtension.count + 1)) }
        }.filter { isULID($0) && $0.hasSuffix(suffix) })
        return matches.count == 1 ? matches.first! : value
    }

    static func isULID(_ value: String) -> Bool {
        value.range(of: MailboxEnvelope.ulidPattern, options: .regularExpression) != nil
    }

    /// Returns a claimed entry to the inbox root, for a consumer whose
    /// injection failed after the claim (C3-order).
    @discardableResult
    static func unclaim(_ claimed: URL) -> Bool {
        unclaimFailure(claimed) == nil
    }

    /// `unclaim`, saying why the message is still in `_read/`.
    static func unclaimFailure(_ claimed: URL) -> Failure? {
        let inbox = claimed.deletingLastPathComponent().deletingLastPathComponent()
        let target = inbox.appendingPathComponent(claimed.lastPathComponent)
        let code = rename(claimed.path, target.path) == 0 ? 0 : errno
        return code == 0 ? nil : Failure(operation: .putBack, path: claimed.path, code: code)
    }

    struct ClaimedMessage {
        let id: String
        let text: String
        /// The message as a delivery frames it (`agentMessage`); the drain
        /// that claimed it composes the delivery and mints its boundary.
        let framing: MailboxDelivery.Message
        let readURL: URL
        /// The inbox the envelope was claimed from.
        var inbox: URL { readURL.deletingLastPathComponent().deletingLastPathComponent() }
        /// The envelope's `to`: the address the sender used, which the
        /// dispatcher resolved to this inbox. Nil for a malformed file.
        let recipient: String?
    }

    /// Claims pending entries strictly oldest first (ULID order), handing each
    /// one to `accept` right after its claim.
    ///
    /// - Budget: stops at the first entry whose framed text would push the
    ///   total past `budget` characters, so newer mail never overtakes older
    ///   mail. The first message is always taken, so one large message can
    ///   never stall an inbox.
    /// - `accept` returning false (the caller could not hand the message over)
    ///   un-claims that entry and stops; nothing after it was claimed (C3).
    /// - An entry another consumer took first is skipped.
    /// - `failed` hears about every entry that is still on disk but could not
    ///   be read, moved or put back, in order, with the message's stored text
    ///   when it could be read (C11-756). Nothing else reports it: such an
    ///   entry is in neither `claimed` nor `remaining`.
    ///
    /// Returns what was claimed and accepted, and how many entries were left in
    /// the inbox root untouched.
    static func claimPending(
        inbox: URL,
        budget: Int = Int.max,
        fileManager: FileManager = .default,
        failed: (Failure, String?) -> Void = { _, _ in },
        accept: (ClaimedMessage) -> Bool = { _ in true }
    ) -> (claimed: [ClaimedMessage], remaining: Int) {
        claimPending(inboxes: [inbox], budget: budget, fileManager: fileManager, failed: failed, accept: accept)
    }

    /// `claimPending` across several inboxes of the same tab, merged into one
    /// ULID order.
    static func claimPending(
        inboxes: [URL],
        budget: Int = Int.max,
        fileManager: FileManager = .default,
        failed: (Failure, String?) -> Void = { _, _ in },
        accept: (ClaimedMessage) -> Bool = { _ in true }
    ) -> (claimed: [ClaimedMessage], remaining: Int) {
        let entries = inboxes
            .flatMap { pendingEntries(inbox: $0, fileManager: fileManager) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var claimed: [ClaimedMessage] = []
        var used = 0
        for (index, entry) in entries.enumerated() {
            // Peek before claiming so an over-budget message stays in the inbox
            // rather than being claimed and then handed back.
            guard let peeked = try? Data(contentsOf: entry) else {
                if let failure = readFailure(entry) { failed(failure, nil) }
                continue
            }
            let preview = MailboxDelivery.cost(agentMessage(data: peeked, fallbackId: idFromFilename(entry)))
            if !claimed.isEmpty, used + preview.count > budget {
                return (claimed, entries.count - index)
            }
            let readURL: URL
            switch claimOutcome(entry, fileManager: fileManager) {
            case .claimed(let url): readURL = url
            case .gone: continue
            case .failed(let failure):
                failed(failure, String(data: peeked, encoding: .utf8) ?? "")
                continue
            }
            let data = (try? Data(contentsOf: readURL)) ?? peeked
            let id = idFromFilename(readURL)
            let message = ClaimedMessage(
                id: id,
                text: String(data: data, encoding: .utf8) ?? "",
                framing: agentMessage(data: data, fallbackId: id),
                readURL: readURL,
                recipient: (try? MailboxEnvelope.validate(data: data))?.to
            )
            guard accept(message) else {
                if let failure = unclaimFailure(readURL) { failed(failure, nil) }
                return (claimed, entries.count - index)
            }
            claimed.append(message)
            used += MailboxDelivery.cost(message.framing).count
        }
        return (claimed, 0)
    }

    static func idFromFilename(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    /// An inbox file as the message a pushed agent reads
    /// (`MailboxFraming.agentMessage`). A malformed file is still delivered.
    static func agentMessage(data: Data, fallbackId: String) -> MailboxDelivery.Message {
        if let envelope = try? MailboxEnvelope.validate(data: data) {
            return MailboxFraming.agentMessage(envelope: envelope)
        }
        let raw = String(data: data, encoding: .utf8) ?? ""
        return .init(attributes: [.init("id", MailboxFraming.shortId(fallbackId)), .init("malformed", "true")],
                     body: MailboxFraming.escapeBlockTags(raw))
    }

    /// Frames an inbox file as its own delivery, as `recv` shows it. A file
    /// that fails envelope validation is still delivered: its raw text
    /// becomes the escaped body so the agent sees it instead of it vanishing.
    static func framedBlock(data: Data, fallbackId: String, boundary: String? = nil) -> String {
        if let envelope = try? MailboxEnvelope.validate(data: data) {
            return MailboxFraming.framedBlock(envelope: envelope, boundary: boundary)
        }
        let raw = String(data: data, encoding: .utf8) ?? ""
        let message = MailboxDelivery.Message(attributes: [.init("id", fallbackId), .init("malformed", "true")],
                                              body: MailboxFraming.xmlEscapeBody(raw))
        return "\n" + MailboxDelivery.text([message], boundary: boundary)
    }
}

// MARK: - CLI seam (C11-364, C11-369)
//
// `c11 mailbox send` / `recv` call these before any outbox write or inbox
// claim. c11LogicTests call the same functions, so a guard that lets a
// message vanish fails here.

/// Parsed `c11 mailbox send` arguments. One trailing positional is the body
/// when `--body` is absent, the same shape as `c11 send`.
enum MailboxSendArguments {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case unknownFlag(String)
        case flagNeedsValue(String)
        case flagTakesNoValue(String)
        case duplicateFlag(String)
        case bodyConflict
        case toParentConflict
        case toCaptainConflict
        case extraArgument
        case emptyBody

        var description: String {
            switch self {
            case .unknownFlag(let name):
                return String(
                    localized: "mailbox.cli.error.unknown-flag",
                    defaultValue: "Unknown flag '%@'."
                ).replacingOccurrences(of: "%@", with: name)
            case .flagNeedsValue(let name):
                return String(
                    localized: "mailbox.cli.error.flag-needs-value",
                    defaultValue: "Flag '%@' requires a value."
                ).replacingOccurrences(of: "%@", with: name)
            case .flagTakesNoValue(let name):
                return String(
                    localized: "mailbox.cli.error.flag-no-value",
                    defaultValue: "Flag '%@' does not take a value."
                ).replacingOccurrences(of: "%@", with: name)
            case .duplicateFlag(let name):
                return String(
                    localized: "mailbox.cli.error.duplicate-flag",
                    defaultValue: "Flag '%@' was passed more than once."
                ).replacingOccurrences(of: "%@", with: name)
            case .bodyConflict:
                return String(
                    localized: "mailbox.cli.error.body-conflict",
                    defaultValue: "Pass the message as --body or as one trailing argument, not both."
                )
            case .toParentConflict:
                return String(
                    localized: "mailbox.cli.error.to-parent-conflict",
                    defaultValue: "Pass --to-parent by itself; it cannot be combined with --to or --to-workspace."
                )
            case .toCaptainConflict:
                return String(
                    localized: "mailbox.cli.error.to-captain-conflict",
                    defaultValue: "Pass --to-captain by itself; it cannot be combined with --to, --to-parent or --to-workspace."
                )
            case .extraArgument:
                return String(
                    localized: "mailbox.cli.error.extra-argument",
                    defaultValue: "mailbox send takes one message. Quote it, or pass --body."
                )
            case .emptyBody:
                return String(
                    localized: "mailbox.cli.error.empty-body",
                    defaultValue: "Refusing to send an empty mailbox message. Pass the text, or pass --body-ref for a file."
                )
            }
        }
    }

    struct Parsed: Equatable {
        var to: String?
        var toWorkspace: String?
        var toParent: Bool
        var toCaptain: Bool
        var topic: String?
        var body: String
        var bodyRef: String?
        var replyTo: String?
        var inReplyTo: String?
        var urgent: Bool
        var ttlSeconds: String?
        var from: String?
        var id: String?
        var ts: String?
        var contentType: String?
        var json: Bool
    }

    static let valueFlags: Set<String> = [
        "--to", "--to-workspace", "--topic", "--body", "--body-ref",
        "--reply-to", "--in-reply-to", "--ttl-seconds", "--from",
        "--id", "--ts", "--content-type",
    ]
    private static let boolFlags: Set<String> = ["--urgent", "--json", "--to-parent", "--to-captain"]

    static func parse(_ args: [String]) throws -> Parsed {
        var values: [String: String] = [:]
        var flags = Set<String>()
        var positionals: [String] = []
        var literal = false
        var index = 0
        while index < args.count {
            let argument = args[index]
            if !literal, argument == "--" {
                literal = true
                index += 1
                continue
            }
            if !literal, argument.hasPrefix("--") {
                let name: String
                let inline: String?
                if let eq = argument.firstIndex(of: "=") {
                    name = String(argument[..<eq])
                    inline = String(argument[argument.index(after: eq)...])
                } else {
                    name = argument
                    inline = nil
                }
                if boolFlags.contains(name) {
                    if inline != nil { throw Failure.flagTakesNoValue(name) }
                    guard flags.insert(name).inserted else { throw Failure.duplicateFlag(name) }
                } else if valueFlags.contains(name) {
                    let value: String
                    if let inline {
                        value = inline
                    } else if name == "--body" {
                        // The next argv token is the message, including a
                        // Markdown rule or a flag-shaped word. Other value
                        // flags still reject a following token that starts
                        // with `--`.
                        guard index + 1 < args.count else {
                            throw Failure.flagNeedsValue(name)
                        }
                        value = args[index + 1]
                        index += 1
                    } else {
                        guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else {
                            throw Failure.flagNeedsValue(name)
                        }
                        value = args[index + 1]
                        index += 1
                    }
                    guard values[name] == nil else { throw Failure.duplicateFlag(name) }
                    values[name] = value
                } else {
                    throw Failure.unknownFlag(name)
                }
                index += 1
                continue
            }
            positionals.append(argument)
            index += 1
        }

        if values["--body"] != nil, !positionals.isEmpty {
            throw Failure.bodyConflict
        }
        if positionals.count > 1 {
            throw Failure.extraArgument
        }
        let body = values["--body"] ?? positionals.first ?? ""
        let bodyRef = values["--body-ref"].flatMap { $0.isEmpty ? nil : $0 }
        if body.isEmpty, bodyRef == nil {
            throw Failure.emptyBody
        }
        let toParent = flags.contains("--to-parent")
        let toCaptain = flags.contains("--to-captain")
        if toCaptain && (toParent || values["--to"] != nil || values["--to-workspace"] != nil) {
            throw Failure.toCaptainConflict
        }
        if toParent && (values["--to"] != nil || values["--to-workspace"] != nil) {
            throw Failure.toParentConflict
        }
        return Parsed(
            to: values["--to"],
            toWorkspace: values["--to-workspace"],
            toParent: toParent,
            toCaptain: toCaptain,
            topic: values["--topic"],
            body: body,
            bodyRef: bodyRef,
            replyTo: values["--reply-to"],
            inReplyTo: values["--in-reply-to"],
            urgent: flags.contains("--urgent"),
            ttlSeconds: values["--ttl-seconds"],
            from: values["--from"],
            id: values["--id"],
            ts: values["--ts"],
            contentType: values["--content-type"],
            json: flags.contains("--json")
        )
    }
}

/// Parsed `c11 mailbox recv` arguments. Unknown flags are refused so a typo
/// cannot drain the inbox.
enum MailboxRecvArguments {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case unknownFlag(String)
        case flagNeedsValue(String)
        case flagTakesNoValue(String)
        case duplicateFlag(String)
        case unexpectedArgument(String)
        case conflictingPanel

        var description: String {
            switch self {
            case .unknownFlag(let name):
                return MailboxSendArguments.Failure.unknownFlag(name).description
            case .flagNeedsValue(let name):
                return MailboxSendArguments.Failure.flagNeedsValue(name).description
            case .flagTakesNoValue(let name):
                return MailboxSendArguments.Failure.flagTakesNoValue(name).description
            case .duplicateFlag(let name):
                return MailboxSendArguments.Failure.duplicateFlag(name).description
            case .unexpectedArgument:
                return String(
                    localized: "mailbox.cli.error.recv-unexpected",
                    defaultValue: "mailbox recv does not take a trailing argument."
                )
            case .conflictingPanel:
                return String(
                    localized: "mailbox.cli.error.recv-one-panel",
                    defaultValue: "Pass only one of --panel, --tab, or --surface."
                )
            }
        }
    }

    struct Parsed: Equatable {
        var peek: Bool
        var ack: Bool
        var hookFormat: String?
        var event: String?
        var panel: String?
        /// The `--panel`, `--tab`, or `--surface` spelling the caller used.
        var panelFlag: String?
        /// Explicit `--drain`, or the default when `--peek` is absent.
        var drains: Bool
    }

    private static let panelFlags: Set<String> = ["--panel", "--tab", "--surface"]
    static let valueFlags: Set<String> = ["--hook-format", "--event", "--panel", "--tab", "--surface"]
    private static let boolFlags: Set<String> = ["--drain", "--peek", "--ack"]

    static func parse(_ args: [String]) throws -> Parsed {
        var values: [String: String] = [:]
        var flags = Set<String>()
        var panelFlag: String?
        var index = 0
        while index < args.count {
            let argument = args[index]
            if argument == "--" {
                throw Failure.unexpectedArgument(argument)
            }
            guard argument.hasPrefix("--") else {
                throw Failure.unexpectedArgument(argument)
            }
            let name: String
            let inline: String?
            if let eq = argument.firstIndex(of: "=") {
                name = String(argument[..<eq])
                inline = String(argument[argument.index(after: eq)...])
            } else {
                name = argument
                inline = nil
            }
            if boolFlags.contains(name) {
                if inline != nil { throw Failure.flagTakesNoValue(name) }
                guard flags.insert(name).inserted else { throw Failure.duplicateFlag(name) }
            } else if valueFlags.contains(name) {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else {
                        throw Failure.flagNeedsValue(name)
                    }
                    value = args[index + 1]
                    index += 1
                }
                guard values[name] == nil else { throw Failure.duplicateFlag(name) }
                values[name] = value
                if panelFlags.contains(name) {
                    panelFlag = name
                }
            } else {
                throw Failure.unknownFlag(name)
            }
            index += 1
        }
        let panelHits = panelFlags.filter { values[$0] != nil }
        if panelHits.count > 1 { throw Failure.conflictingPanel }
        let peek = flags.contains("--peek")
        return Parsed(
            peek: peek,
            ack: flags.contains("--ack"),
            hookFormat: values["--hook-format"],
            event: values["--event"],
            panel: panelFlags.compactMap { values[$0] }.first,
            panelFlag: panelFlag,
            drains: flags.contains("--drain") || !peek
        )
    }
}

/// Whether a drain may claim envelopes. A drain whose stdout nobody can read
/// throws and leaves the inbox untouched.
enum MailboxRecvAdmission {
    static let defaultRetryCommand = "c11 mailbox recv --drain --ack"

    struct Refusal: Error, Equatable, CustomStringConvertible {
        var retryCommand: String

        init(retryCommand: String = MailboxRecvAdmission.defaultRetryCommand) {
            self.retryCommand = retryCommand
        }

        var description: String {
            String(
                format: String(
                    localized: "mailbox.cli.error.drain-unreadable",
                    defaultValue: "Refusing to mark mailbox messages read because stdout is not a terminal. Run %@"
                ),
                retryCommand
            )
        }
    }

    /// The command a refused drain tells the caller to run. It is this
    /// process's argv, the program name shown as `c11`, each token
    /// shell-quoted, with `--ack` appended. Replaying it keeps `--socket`,
    /// `--window`, and the recipient flag instead of rebuilding a shorter
    /// command that would read a different inbox.
    static func retryCommand(arguments: [String]) -> String {
        guard !arguments.isEmpty else { return defaultRetryCommand }
        var tokens = arguments
        tokens[0] = "c11"
        if !tokens.contains("--ack") {
            tokens.append("--ack")
        }
        return tokens.map(shellToken).joined(separator: " ")
    }

    private static func shellToken(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:"))
        if !value.isEmpty, value.unicodeScalars.allSatisfy(safe.contains) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func allowsMarkRead(stdoutIsTTY: Bool, acknowledged: Bool) -> Bool {
        stdoutIsTTY || acknowledged
    }

    static func consume(
        inboxes: [URL],
        stdoutIsTTY: Bool,
        acknowledged: Bool,
        budget: Int = Int.max,
        fileManager: FileManager = .default,
        retryCommand: String = defaultRetryCommand,
        failed: (MailboxDrain.Failure, String?) -> Void = { _, _ in },
        accept: (MailboxDrain.ClaimedMessage) -> Bool = { _ in true }
    ) throws -> (claimed: [MailboxDrain.ClaimedMessage], remaining: Int) {
        guard allowsMarkRead(stdoutIsTTY: stdoutIsTTY, acknowledged: acknowledged) else {
            throw Refusal(retryCommand: retryCommand)
        }
        return MailboxDrain.claimPending(
            inboxes: inboxes,
            budget: budget,
            fileManager: fileManager,
            failed: failed,
            accept: accept
        )
    }
}

// MARK: - Hook output

/// The harnesses whose hook JSON `c11 mailbox recv --hook-format` speaks.
enum MailboxHookFormat: String, CaseIterable {
    case claude
    case codex
    case grok
}

enum MailboxHookEvent: String {
    case promptSubmit = "prompt-submit"
    case stop
    case postToolUse = "post-tool-use"

    /// Accepts the CLI spelling (`prompt-submit`, `stop`) and every harness's
    /// event name: Claude/Codex `UserPromptSubmit`/`Stop` in `hook_event_name`,
    /// Grok's snake `user_prompt_submit`/`stop` in `hookEventName`.
    init?(name: String) {
        switch name.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "") {
        case "promptsubmit", "userpromptsubmit": self = .promptSubmit
        case "stop": self = .stop
        case "posttooluse": self = .postToolUse
        default: return nil
        }
    }
}

/// What the drain needs from a hook's stdin JSON.
struct MailboxHookInput: Equatable {
    var event: MailboxHookEvent?
    /// Claude/Codex `stop_hook_active`, Grok `stopHookActive`: this stop is
    /// already a continuation forced by a Stop hook.
    var stopHookActive: Bool
    /// Grok's Stop `reason`; only exactly `end_turn` is a real turn end (a
    /// second Stop fires at session teardown).
    var stopReason: String?
    /// Claude's `agent_id`: the tool call was a subagent's. What its hook
    /// prints goes to that subagent, never to the panel's own agent.
    var fromSubagent: Bool

    init(event: MailboxHookEvent? = nil, stopHookActive: Bool = false, stopReason: String? = nil,
         fromSubagent: Bool = false) {
        self.event = event
        self.stopHookActive = stopHookActive
        self.stopReason = stopReason
        self.fromSubagent = fromSubagent
    }

    static func parse(_ data: Data) -> MailboxHookInput {
        guard !data.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return MailboxHookInput()
        }
        var input = MailboxHookInput()
        for key in ["hook_event_name", "hookEventName"] {
            if let name = object[key] as? String, let event = MailboxHookEvent(name: name) {
                input.event = event
                break
            }
        }
        for key in ["stop_hook_active", "stopHookActive"] {
            if let active = object[key] as? Bool, active {
                input.stopHookActive = true
            }
        }
        input.stopReason = object["reason"] as? String
        // Any value but null or an empty string: an id c11 cannot read is still a subagent's.
        if let agent = object["agent_id"], !(agent is NSNull) { input.fromSubagent = (agent as? String) != "" }
        return input
    }
}

enum MailboxHookOutput {

    /// Upper bound on the framed text one hook invocation delivers. Claude,
    /// Codex and Grok each clip or spill hook context near 10,000 characters;
    /// staying under that keeps every delivered message whole. Anything left
    /// over waits for the next boundary and is announced in the header.
    static let contextBudget = 8_000

    /// No claim starts after this many seconds of the hook process's life.
    /// Claude and Codex kill a hook at 10 s and then discard its stdout; mail
    /// claimed that late could land in `_read/` without reaching the agent.
    /// What follows a claim is one stdout write and one receipt file: no
    /// socket I/O, so it cannot run into the kill.
    static let claimDeadlineSeconds: TimeInterval = 6

    static func mayClaim(processElapsedSeconds: TimeInterval?) -> Bool {
        (processElapsedSeconds ?? 0) < claimDeadlineSeconds
    }

    /// Whether this hook invocation may consume mail at all.
    ///
    /// - Stop drains only on a genuine turn end that is not already a Stop-hook
    ///   continuation, so a turn that delivered mail always ends at its next
    ///   Stop: the agent can never be trapped in a loop by the mailbox.
    /// - Prompt-submit never drains, for any harness: mail added to a turn the
    ///   operator started is treated as non-operator input and not acted on
    ///   (and Grok discards that output outright). It waits for the Stop.
    /// - Post-tool-use drains for Claude only, and only for the panel's own
    ///   agent: mail that lands in a long turn arrives beside the next tool
    ///   result. A subagent's tool call leaves it for that agent's next one.
    static func shouldDrain(format: MailboxHookFormat, input: MailboxHookInput) -> Bool {
        switch input.event {
        case .promptSubmit:
            // Never: an agent reads mail injected as prompt-submit context as
            // non-operator input and declines to act on it. Mail waits for the
            // turn's Stop, where it becomes the agent's own next turn.
            return false
        case .stop:
            if input.stopHookActive { return false }
            // Grok also fires Stop at session teardown; only `end_turn` is a
            // real turn end, and a missing or unknown reason is not one.
            if format == .grok { return input.stopReason == "end_turn" }
            return true
        case .postToolUse:
            return format == .claude && !input.fromSubagent
        case nil:
            return false
        }
    }

    /// The text the agent reads: one delivery of the messages, and a line
    /// for any still waiting.
    static func context(messages: [MailboxDelivery.Message], remaining: Int) -> String {
        MailboxDelivery.text(messages, remaining: remaining)
    }

    /// Hook stdout JSON for a hook that delivered mail. Claude's documented
    /// `additionalContext` shape keeps the turn going at a Stop, without
    /// presenting designed delivery as a hook error, and sits beside the tool
    /// result after a tool call. Codex and Grok still use the blocking reason
    /// shape their hooks consume.
    static func payload(context: String, format: MailboxHookFormat, event: MailboxHookEvent? = .stop) -> [String: Any] {
        if format == .claude {
            return [
                "hookSpecificOutput": [
                    "hookEventName": event == .postToolUse ? "PostToolUse" : "Stop",
                    "additionalContext": context
                ]
            ]
        }
        return ["decision": "block", "reason": context]
    }

    static func render(_ payload: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - Delivery receipts

/// A drain's record of what it delivered, handed to the app through the
/// filesystem: `<mailboxes>/_receipts/<ULID>.receipt`. The CLI writes them
/// right after the claim (temp file + rename, no socket), and the app turns
/// each delivery into a `mailbox.delivered` event with `via: "drain"` and
/// deletes the receipt (`MailboxReceiptRecorder`). No connection means nothing
/// to authorize or authenticate, and a paused, quit or crashed app records the
/// delivery when it next runs.
///
/// **Ids.** A delivery's id is always a ULID, globally unique: the
/// envelope's for anything the dispatcher wrote, and for a file someone
/// dropped into an inbox by hand (`0note.msg`) the ULID it was claimed under
/// (`MailboxDrain.claimedName`), which is also its name under `_read/`. A
/// non-ULID name would only be unique within one inbox, and the recorder's
/// exactly-once checks key on the id.
///
/// **Limits.** A receipt holds at most `maxDeliveries` entries and
/// `maxBytes` bytes; `writeAll` splits a batch into as many receipts as that
/// takes, so no drain is ever too big to record.
///
/// **Validation.** Same trust level as `_outbox/`: any local process of the
/// user can write one. A file that is not a receipt at all (unreadable, over
/// `maxBytes`, not JSON, wrong version or `via`) is moved to
/// `_receipts/_rejected/`. Inside a valid receipt each delivery is checked on
/// its own: valid ones are recorded and invalid ones are dropped and listed in
/// `_rejected/<receipt>.dropped`, so one bad entry never loses the batch.
struct MailboxDeliveryReceipt: Equatable {

    struct Delivery: Equatable {
        let id: String
        let recipient: String
    }

    static let version = 1
    static let directoryName = "_receipts"
    static let rejectedDirectoryName = "_rejected"
    static let fileExtension = "receipt"
    static let droppedExtension = "dropped"
    static let maxBytes = 64 * 1024
    static let maxDeliveries = 512
    static let maxRecipientBytes = MailboxEnvelope.maxStringFieldBytes

    /// The recipient tab, when the drain knows it (a hook always does; `recv
    /// --tab <name>` may not). Never the caller's tab by default.
    let panelId: UUID?
    let deliveries: [Delivery]
    let via: String
    let ts: String

    init(panelId: UUID?, deliveries: [Delivery], via: String = "drain", ts: String = MailboxEnvelope.currentRFC3339()) {
        self.panelId = panelId
        self.deliveries = deliveries
        self.via = via
        self.ts = ts
    }

    static func spoolURL(mailboxesRoot: URL) -> URL {
        mailboxesRoot.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func isValidId(_ id: String) -> Bool {
        MailboxDrain.isULID(id)
    }

    static func isValidRecipient(_ recipient: String) -> Bool {
        !recipient.isEmpty && recipient.utf8.count <= maxRecipientBytes
    }

    /// A recipient cut to `maxRecipientBytes` on a character boundary, so a
    /// long tab title still records.
    static func clampedRecipient(_ recipient: String) -> String {
        guard recipient.utf8.count > maxRecipientBytes else { return recipient }
        var result = ""
        for character in recipient {
            if result.utf8.count + String(character).utf8.count > maxRecipientBytes { break }
            result.append(character)
        }
        return result
    }

    func encode() -> Data? {
        try? JSONSerialization.data(withJSONObject: jsonObject(deliveries), options: [.sortedKeys])
    }

    private func jsonObject(_ deliveries: [Delivery]) -> [String: Any] {
        var object: [String: Any] = [
            "version": Self.version,
            "via": via,
            "ts": ts,
            "deliveries": deliveries.map { ["id": $0.id, "recipient": $0.recipient] }
        ]
        if let panelId {
            object["panel_id"] = panelId.uuidString
        }
        return object
    }

    // MARK: Decode

    /// A parsed receipt plus the raw entries it had to drop.
    struct Decoded {
        let receipt: MailboxDeliveryReceipt
        let dropped: [Any]
    }

    /// Nil only when the file is not a receipt at all; otherwise every valid
    /// delivery is kept and every invalid one returned in `dropped`. Unknown
    /// keys are ignored. The panel is read from `panel_id`, falling back to
    /// the legacy `tab_id`. An invalid value leaves the deliveries without a
    /// panel (and is listed in `dropped`) rather than losing them.
    static func decode(_ data: Data) -> Decoded? {
        guard data.count <= maxBytes,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (object["version"] as? NSNumber)?.intValue == version,
              let via = object["via"] as? String, via == "drain",
              let rawDeliveries = object["deliveries"] as? [Any] else { return nil }
        var dropped: [Any] = []
        var panelId: UUID?
        // C11-337: `tab_id` is the legacy spelling, accepted forever.
        let panelKey = object["panel_id"] != nil ? "panel_id" : "tab_id"
        if let rawPanel = object[panelKey] {
            if let string = rawPanel as? String, let uuid = UUID(uuidString: string) {
                panelId = uuid
            } else {
                dropped.append([panelKey: rawPanel])
            }
        }
        var deliveries: [Delivery] = []
        for raw in rawDeliveries {
            guard let entry = raw as? [String: Any],
                  let id = entry["id"] as? String, isValidId(id),
                  let recipient = entry["recipient"] as? String, isValidRecipient(recipient) else {
                dropped.append(raw)
                continue
            }
            deliveries.append(Delivery(id: id, recipient: recipient))
        }
        let ts = (object["ts"] as? String).flatMap { $0.isEmpty || $0.utf8.count > 64 ? nil : $0 }
            ?? MailboxEnvelope.currentRFC3339()
        return Decoded(receipt: MailboxDeliveryReceipt(panelId: panelId, deliveries: deliveries, via: via, ts: ts), dropped: dropped)
    }

    // MARK: Write

    /// Splits this receipt's deliveries into receipts that each fit
    /// `maxDeliveries` and `maxBytes`, recipients clamped to
    /// `maxRecipientBytes`. Nothing is filtered here: an entry the recorder
    /// cannot accept is dropped there and listed in the `.dropped` sidecar,
    /// where it can be seen.
    func chunked() -> [MailboxDeliveryReceipt] {
        let entries = deliveries
            .map { Delivery(id: $0.id, recipient: Self.clampedRecipient($0.recipient)) }
        guard !entries.isEmpty,
              let empty = try? JSONSerialization.data(withJSONObject: jsonObject([]), options: [.sortedKeys]) else { return [] }
        // Exact sizes: an entry's encoded form is the same inside the array.
        let overhead = empty.count
        var chunks: [[Delivery]] = [[]]
        var bytes = overhead
        for entry in entries {
            let size = (try? JSONSerialization.data(
                withJSONObject: ["id": entry.id, "recipient": entry.recipient],
                options: [.sortedKeys]
            ).count) ?? Self.maxBytes
            let separator = chunks[chunks.count - 1].isEmpty ? 0 : 1
            if chunks[chunks.count - 1].count >= Self.maxDeliveries || bytes + separator + size > Self.maxBytes {
                chunks.append([])
                bytes = overhead
            }
            bytes += (chunks[chunks.count - 1].isEmpty ? 0 : 1) + size
            chunks[chunks.count - 1].append(entry)
        }
        return chunks.filter { !$0.isEmpty }.map { MailboxDeliveryReceipt(panelId: panelId, deliveries: $0, via: via, ts: ts) }
    }

    /// Writes the deliveries as one or more receipts (see `chunked`) and
    /// returns their URLs. A failed write only loses that receipt's events;
    /// the mail was already delivered.
    @discardableResult
    func writeAll(mailboxesRoot: URL, fileManager: FileManager = .default) -> [URL] {
        chunked().compactMap { $0.writeOne(mailboxesRoot: mailboxesRoot, fileManager: fileManager) }
    }

    /// Writes this receipt as one file, atomically. Callers go through
    /// `writeAll`, which guarantees it fits.
    private func writeOne(mailboxesRoot: URL, fileManager: FileManager) -> URL? {
        guard !deliveries.isEmpty, let data = encode(), data.count <= Self.maxBytes else { return nil }
        let spool = Self.spoolURL(mailboxesRoot: mailboxesRoot)
        try? fileManager.createDirectory(at: spool, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = MailboxULID.make()
        let temp = spool.appendingPathComponent(".\(name).tmp")
        let target = spool.appendingPathComponent("\(name).\(Self.fileExtension)")
        guard (try? data.write(to: temp)) != nil else { return nil }
        guard rename(temp.path, target.path) == 0 else {
            try? fileManager.removeItem(at: temp)
            return nil
        }
        return target
    }
}

// MARK: - Admission refusal (C11H-40)

/// c11's socket refused the caller before dispatch (C11H-33): it is not
/// descended from a live terminal of c11's session, or the inventory is not
/// ready to say. A refusal is an answer, never "c11 unreachable": nothing may
/// be written on disk for the app to act on later (an outbox envelope, a
/// journal spool entry), or the gate is bypassed.
enum SocketAdmissionRefusal {
    static let codes = ["hc_caller_not_owned", "hc_inventory_pending"]

    /// The refusal code a socket error starts with, in its v2 form
    /// (`code: message`) or its line form (`ERROR: code: message`).
    static func code(in message: String) -> String? {
        let body = message.hasPrefix("ERROR: ") ? message.dropFirst("ERROR: ".count) : Substring(message)
        return codes.first { body == $0 || body.hasPrefix($0 + ":") }
    }

    static func code(of error: Error) -> String? {
        code(in: String(describing: error))
    }
}

/// Where `c11 mailbox send` may write its envelope, decided from the outcome
/// of `mailbox.resolve`. The CLI decides first and writes only after.
enum MailboxSendTarget: Equatable {
    /// The app resolved the recipient's workspace.
    case verified(UUID)
    /// The socket could not be reached: the sender's own workspace, flagged so
    /// the CLI warns and exits non-zero.
    case unverified(UUID)

    enum Refusal: Error, Equatable {
        /// The app answered and refused this caller. No envelope is written.
        case admission(code: String, message: String)
        /// `--to-parent` needs the exact parent; an unverified fallback is not it.
        case parentUnverified

        var message: String {
            switch self {
            case .admission(_, let message):
                return message + "\n" + String(
                    localized: "mailbox.cli.error.admission-refused",
                    defaultValue: "c11 refused this caller; no envelope was written."
                )
            case .parentUnverified:
                return String(
                    localized: "mailbox.cli.error.to-parent-unverified",
                    defaultValue: "mailbox send --to-parent could not verify the exact parent panel; no envelope was written."
                )
            }
        }
    }

    var workspaceId: UUID {
        switch self { case .verified(let id), .unverified(let id): return id }
    }

    var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }

    /// `resolve` is the `mailbox.resolve` round trip; `interpret` turns its
    /// payload into the target workspace (and throws for an unknown or
    /// ambiguous recipient). Only an unreachable socket falls back.
    static func decide(
        senderWorkspaceId: UUID,
        requireVerified: Bool,
        resolve: () throws -> [String: Any],
        interpret: ([String: Any]) throws -> UUID
    ) throws -> MailboxSendTarget {
        let payload: [String: Any]
        do {
            payload = try resolve()
        } catch {
            if let code = SocketAdmissionRefusal.code(of: error) {
                throw Refusal.admission(code: code, message: String(describing: error))
            }
            // C11H-89: a relayed call's own error (relay_unreachable with the
            // link state, a relay refusal) is the answer; never replace it.
            if String(describing: error).hasPrefix("relay_") { throw error }
            if requireVerified { throw Refusal.parentUnverified }
            return .unverified(senderWorkspaceId)
        }
        return .verified(try interpret(payload))
    }

    /// The one outbox write of `c11 mailbox send`, into this target's outbox.
    func writeEnvelope(_ envelope: MailboxEnvelope, stateURL: URL) throws -> URL {
        let outboxURL = MailboxLayout.outboxURL(state: stateURL, workspaceId: workspaceId)
        try FileManager.default.createDirectory(
            at: outboxURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let targetURL = outboxURL.appendingPathComponent(MailboxLayout.envelopeFilename(id: envelope.id))
        try MailboxIO.atomicWrite(data: try envelope.encode(), to: targetURL)
        return targetURL
    }
}

/// Strict captain resolution is a separate send seam: an unavailable or old
/// server, malformed reply, absent holder or duplicate never reaches an outbox.
enum MailboxCaptainSendTarget {
    struct Resolved {
        let address: String
        let workspaceId: UUID
        let senderWorkspaceId: UUID
        let senderTitle: String
        let senderAddress: String?
        let recipients: [[String: Any]]
        var recipient: String { "panel:" + address }
    }

    struct Refusal: Error, CustomStringConvertible {
        let reason: String
        var description: String {
            reason + "\n" + String(localized: "mailbox.cli.error.to-captain-not-written",
                defaultValue: "mailbox send --to-captain: no envelope was written.")
        }
    }

    static func resolve(callerPanelId: UUID, request: () throws -> [String: Any]) throws -> Resolved {
        do {
            let payload = try request()
            guard payload["resolution"] as? String == "unique",
                  let address = payload["captain"] as? String, !address.isEmpty,
                  payload["requested_recipient"] as? String == "panel:" + address,
                  let caller = payload["caller_panel_id"] as? String, UUID(uuidString: caller) == callerPanelId,
                  let senderRaw = payload["sender_workspace_id"] as? String, let sender = UUID(uuidString: senderRaw),
                  let targetRaw = payload["target_workspace_id"] as? String, let target = UUID(uuidString: targetRaw),
                  let ids = (payload["panel_ids"] ?? payload["surface_ids"]) as? [String], ids.count == 1, UUID(uuidString: ids[0]) != nil,
                  let recipients = payload["recipients"] as? [[String: Any]], recipients.count == 1,
                  let requested = recipients[0]["requested_panel_id"] as? String,
                  UUID(uuidString: requested) == UUID(uuidString: ids[0]) else {
                throw Refusal(reason: String(localized: "mailbox.cli.error.to-captain-unverified",
                    defaultValue: "captain_unverified: c11 did not return one verified captain holder."))
            }
            return Resolved(address: address, workspaceId: target, senderWorkspaceId: sender,
                            senderTitle: payload["sender_title"] as? String ?? "",
                            senderAddress: payload["sender_mailbox_address"] as? String, recipients: recipients)
        } catch let refusal as Refusal { throw refusal }
        catch { throw Refusal(reason: String(describing: error)) }
    }
}
