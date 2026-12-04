import Foundation

/// On-disk envelope for a captured workspace. Wraps a `WorkspaceApplyPlan` —
/// the Phase 0 shared primitive that Blueprints (Phase 2) and Snapshots
/// (Phase 1) both emit — alongside snapshot-scoped metadata that does not
/// belong on the plan itself (a Blueprint is a hand-authored plan; it has
/// no `snapshot_id` or capture timestamp).
///
/// The wire shape is intentionally one level of nesting:
///
/// ```json
/// {
///   "version": 1,
///   "snapshot_id": "01KQ0XYZ...",
///   "created_at": "2026-04-24T18:30:00.000Z",
///   "c11_version": "0.01.123+42",
///   "origin": "manual",
///   "plan": { ...<WorkspaceApplyPlan>... }
/// }
/// ```
///
/// Purely a value type. Capture lives in `WorkspaceSnapshotCapture.swift`,
/// filesystem I/O in `WorkspaceSnapshotStore.swift`, and the pure
/// envelope→plan conversion in `WorkspaceSnapshotConverter.swift`. This file
/// intentionally holds no behavior; keeping it lean lets the converter test
/// file stay `Foundation`-only.
struct WorkspaceSnapshotFile: Codable, Sendable, Equatable {
    /// Envelope schema version. Phase 1 ships `1`; a breaking envelope
    /// change bumps this without touching the embedded plan's version.
    var version: Int
    /// ULID; matches the on-disk filename stem (`<snapshot_id>.json`).
    var snapshotId: String
    /// UTC capture time, ISO-8601 with fractional seconds. Carried on the
    /// envelope so the embedded plan stays pure (Blueprints do not have a
    /// capture timestamp).
    var createdAt: Date
    /// `CFBundleShortVersionString+CFBundleVersion` at capture time. Lets
    /// operators correlate a snapshot with the binary that produced it.
    var c11Version: String
    /// How this snapshot was produced.
    var origin: Origin
    /// Count of surfaces in the embedded plan, written as `panel_count`
    /// (legacy `surface_count` is still read). Populated on write so
    /// `snapshot.list` can report the count without decoding the full
    /// plan tree. Optional on read: legacy files written before P1
    /// landed omit the field; the list path falls back to the embedded
    /// plan's `surfaces.count` when absent.
    var surfaceCount: Int?
    /// The captured workspace, expressed as a `WorkspaceApplyPlan` that the
    /// executor can apply verbatim on restore.
    var plan: WorkspaceApplyPlan
    /// Set when the snapshot was read from a disk that keeps no owners, where
    /// any account could have written it: it is restored with no command
    /// typed, run or resumed (C11-716). Never written to a file.
    var commandsWithheld = false

    enum Origin: String, Codable, Sendable, Equatable {
        case manual
        case autoRestart = "auto-restart"
    }

    init(
        version: Int = 1,
        snapshotId: String,
        createdAt: Date,
        c11Version: String,
        origin: Origin,
        surfaceCount: Int? = nil,
        plan: WorkspaceApplyPlan
    ) {
        self.version = version
        self.snapshotId = snapshotId
        self.createdAt = createdAt
        self.c11Version = c11Version
        self.origin = origin
        self.surfaceCount = surfaceCount
        self.plan = plan
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case snapshotId = "snapshot_id"
        case createdAt = "created_at"
        case c11Version = "c11_version"
        case origin
        case panelCount = "panel_count"
        // C11-337: legacy spelling, accepted forever (saved `~/.c11-snapshots`).
        case surfaceCount = "surface_count"
        case plan
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        snapshotId = try c.decode(String.self, forKey: .snapshotId)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        c11Version = try c.decode(String.self, forKey: .c11Version)
        origin = try c.decode(Origin.self, forKey: .origin)
        if let count = try c.decodeIfPresent(Int.self, forKey: .panelCount) {
            surfaceCount = count
        } else {
            surfaceCount = try c.decodeIfPresent(Int.self, forKey: .surfaceCount)
        }
        plan = try c.decode(WorkspaceApplyPlan.self, forKey: .plan)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(snapshotId, forKey: .snapshotId)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(c11Version, forKey: .c11Version)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(surfaceCount, forKey: .panelCount)
        try c.encode(plan, forKey: .plan)
    }
}

/// Lightweight list entry returned by `WorkspaceSnapshotStore.list()` and
/// surfaced by `c11 list-snapshots`. Deliberately a subset of the full
/// envelope — callers that need the plan re-read the file by id.
struct WorkspaceSnapshotIndex: Codable, Sendable, Equatable {
    /// ULID from the filename stem.
    var snapshotId: String
    /// Resolved absolute path on disk.
    var path: String
    /// From the envelope.
    var createdAt: Date
    /// Best-effort `WorkspaceSpec.title`, or `nil` if the plan didn't set one.
    var workspaceTitle: String?
    /// Surface count, cached from the plan so `list` doesn't decode the full
    /// `layout` tree for every entry.
    var surfaceCount: Int
    /// Mirrors `WorkspaceSnapshotFile.Origin`.
    var origin: WorkspaceSnapshotFile.Origin
    /// Where the entry was discovered: `current` for `~/.c11-snapshots/`,
    /// `legacy` for the `~/.cmux-snapshots/` read-fallback path.
    var source: Source
    /// Whether the envelope could be decoded. `.ok` is the common case;
    /// `.unreadable(reason)` surfaces files on disk whose JSON could not
    /// be parsed (truncated, corrupted, or not a snapshot envelope) so
    /// operators can see and delete them. Defaults to `.ok` when a wire
    /// producer omits the field, for forward compatibility with older
    /// socket clients.
    var readability: Readability

    enum Source: String, Codable, Sendable, Equatable {
        case current
        case legacy
    }

    /// Parallel `source` discriminator. Tagged Codable: an `.ok` row
    /// encodes as `{"status": "ok"}`; an `.unreadable` row encodes as
    /// `{"status": "unreadable", "reason": "..."}`. Keeps the wire shape
    /// stable and machine-readable.
    enum Readability: Sendable, Equatable {
        case ok
        case unreadable(String)
    }

    init(
        snapshotId: String,
        path: String,
        createdAt: Date,
        workspaceTitle: String?,
        surfaceCount: Int,
        origin: WorkspaceSnapshotFile.Origin,
        source: Source,
        readability: Readability = .ok
    ) {
        self.snapshotId = snapshotId
        self.path = path
        self.createdAt = createdAt
        self.workspaceTitle = workspaceTitle
        self.surfaceCount = surfaceCount
        self.origin = origin
        self.source = source
        self.readability = readability
    }

    private enum CodingKeys: String, CodingKey {
        case snapshotId = "snapshot_id"
        case path
        case createdAt = "created_at"
        case workspaceTitle = "workspace_title"
        // C11-337: read-only alias. This index is a socket response, so its
        // output spelling stays with the wire alias layer (`surface_count`).
        case panelCount = "panel_count"
        case surfaceCount = "surface_count"
        case origin
        case source
        case readability
    }

    private enum ReadabilityKeys: String, CodingKey {
        case status
        case reason
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(snapshotId, forKey: .snapshotId)
        try c.encode(path, forKey: .path)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(workspaceTitle, forKey: .workspaceTitle)
        try c.encode(surfaceCount, forKey: .surfaceCount)
        try c.encode(origin, forKey: .origin)
        try c.encode(source, forKey: .source)
        var r = c.nestedContainer(keyedBy: ReadabilityKeys.self, forKey: .readability)
        switch readability {
        case .ok:
            try r.encode("ok", forKey: .status)
        case .unreadable(let reason):
            try r.encode("unreadable", forKey: .status)
            try r.encode(reason, forKey: .reason)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshotId = try c.decode(String.self, forKey: .snapshotId)
        path = try c.decode(String.self, forKey: .path)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        workspaceTitle = try c.decodeIfPresent(String.self, forKey: .workspaceTitle)
        if c.contains(.panelCount) {
            surfaceCount = try c.decode(Int.self, forKey: .panelCount)
        } else {
            surfaceCount = try c.decode(Int.self, forKey: .surfaceCount)
        }
        origin = try c.decode(WorkspaceSnapshotFile.Origin.self, forKey: .origin)
        source = try c.decode(Source.self, forKey: .source)
        if let r = try? c.nestedContainer(keyedBy: ReadabilityKeys.self, forKey: .readability),
           let status = try? r.decode(String.self, forKey: .status) {
            switch status {
            case "unreadable":
                let reason = (try? r.decode(String.self, forKey: .reason)) ?? ""
                readability = .unreadable(reason)
            default:
                readability = .ok
            }
        } else {
            readability = .ok
        }
    }
}

/// Approximate-ULID generator for snapshot ids. Not a full ULID implementation —
/// Crockford base32 time + 80-bit random — but the output matches the layout
/// (26 chars, base32, time-ordered prefix) and is sufficient for filename
/// stems. Pure; no AppKit.
enum WorkspaceSnapshotID {
    private static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Generate a fresh ULID-shaped id from the given clock and RNG. Both are
    /// injectable for deterministic tests. Defaults use wall-clock and
    /// `SystemRandomNumberGenerator`.
    ///
    /// Random encoding walks 16 bytes (two 64-bit draws, 128 bits) across
    /// the upper 80 bits five at a time through a split accumulator. The
    /// earlier implementation used a single `UInt64` but shifted out 80
    /// bits (16 * 5), so the final four base32 characters drew from
    /// zero-shifted bits — every generated id had a deterministic `'0'`
    /// run near the random-portion suffix, and the effective entropy was
    /// 64 bits, not the documented 80 (Trident I1). Splitting the
    /// accumulator restores the full 80 bits of random.
    static func generate(
        now: Date = Date(),
        random: (() -> UInt64) = Self.defaultRandom
    ) -> String {
        let millis = UInt64(now.timeIntervalSince1970 * 1000)
        var out = ""
        out.reserveCapacity(26)
        // 48-bit time → 10 base32 chars.
        var t = millis
        var timeChars = Array(repeating: Character("0"), count: 10)
        for i in (0..<10).reversed() {
            timeChars[i] = alphabet[Int(t & 0x1F)]
            t >>= 5
        }
        for c in timeChars { out.append(c) }
        // 80-bit random → 16 base32 chars. Split the 80 bits across two
        // accumulators (upper 40 + lower 40, 8 base32 chars each) so we
        // never shift out more than we have.
        let r1 = random()
        let r2 = random()
        // 128 bits laid out as high:r1 low:r2. The top 80 bits are:
        //   r1 (upper 64) + r2's upper 16.
        // Split into two 40-bit halves so each fits in UInt64 with
        // plenty of headroom:
        //   upper40 = r1 >> 24                       // bits [64..104)
        //   lower40 = ((r1 & 0xFFFFFF) << 16) | (r2 >> 48)  // bits [24..64) of r1 + top 16 of r2
        // Then emit 8 chars per half, LSB-first so the shift/mask loop
        // stays in-range.
        let upper40: UInt64 = r1 >> 24
        let lower40: UInt64 = ((r1 & 0xFFFFFF) << 16) | (r2 >> 48)

        var randChars = Array(repeating: Character("0"), count: 16)
        var accLower = lower40
        for i in (8..<16).reversed() {
            randChars[i] = alphabet[Int(accLower & 0x1F)]
            accLower >>= 5
        }
        var accUpper = upper40
        for i in (0..<8).reversed() {
            randChars[i] = alphabet[Int(accUpper & 0x1F)]
            accUpper >>= 5
        }
        for c in randChars { out.append(c) }
        return out
    }

    private static func defaultRandom() -> UInt64 {
        var rng = SystemRandomNumberGenerator()
        return rng.next()
    }
}
