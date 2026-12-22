import Foundation
import CryptoKit

// MARK: - Public types

enum SkillInstallerTarget: String, CaseIterable {
    case claude
    case codex
    case grok
    case kimi
    case opencode
    case copilot
    case pi
    case omp
    case dsh

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .grok: return "Grok Build"
        case .kimi: return "Kimi"
        case .opencode: return "OpenCode"
        case .copilot: return "GitHub Copilot"
        case .pi: return "Pi"
        case .omp: return "oh-my-pi"
        case .dsh: return "DeepSeek Harness"
        }
    }

    /// Root config dir conventionally used by each TUI (`~/.claude`, `~/.codex`, …).
    /// OpenCode uses `~/.config/opencode/` (XDG convention), not `~/.opencode/`.
    /// Pi and oh-my-pi keep their config (and skills) under an `agent/` subdir
    /// of `~/.pi` / `~/.omp`, so they read skills from `~/.<name>/agent/skills/`.
    func configRoot(home: URL) -> URL {
        switch self {
        case .opencode:
            return home.appendingPathComponent(".config/opencode", isDirectory: true)
        case .pi:
            return home.appendingPathComponent(".pi/agent", isDirectory: true)
        case .omp:
            return home.appendingPathComponent(".omp/agent", isDirectory: true)
        default:
            return home.appendingPathComponent(".\(rawValue)", isDirectory: true)
        }
    }

    /// Destination skills dir (`~/.claude/skills`, `~/.codex/skills`, …).
    func skillsDir(home: URL) -> URL {
        configRoot(home: home).appendingPathComponent("skills", isDirectory: true)
    }

    /// c11 never installs plugins into a tool's persistent configuration.
    /// OpenCode's bundled plugin is injected per process by its PATH wrapper.
    var supportsPlugins: Bool {
        false
    }

    func pluginsDir(home: URL) -> URL {
        switch self {
        case .opencode:
            return home.appendingPathComponent(".config/opencode/plugins", isDirectory: true)
        default:
            return configRoot(home: home).appendingPathComponent("plugins", isDirectory: true)
        }
    }

    /// True when the TUI's config root exists — the only signal c11 uses
    /// to infer that a user cares about a given tool.
    func isDetected(home: URL, fileManager: FileManager = .default) -> Bool {
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: configRoot(home: home).path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }
}

struct SkillInstallerPackage: Equatable {
    let name: String
    let version: String
    let description: String?
    let sourceDir: URL
}

struct SkillInstallerRecord: Codable, Equatable {
    /// Bumped when the on-disk manifest schema changes in a backwards-incompatible way.
    static let schemaVersion = 1

    let schema: Int
    let packageName: String
    let skillVersion: String?
    let installedAt: String
    let appVersion: String
    let appBuild: String
    let commitShort: String
    let sourceContentHash: String
    /// Who wrote the copy: `app` (a release c11), `sync`
    /// (`scripts/sync-installed-skills.sh`, from a checkout) or `dev` (a local
    /// development build, or a `C11_SKILLS_SOURCE` override). Absent on stamps
    /// written before the field existed, which were all written by the app.
    var installedBy: String? = nil

    static let installedByApp = "app"
    static let installedBySync = "sync"
    static let installedByDev = "dev"

    /// Written from a checkout rather than a release bundle.
    var isFromCheckout: Bool {
        installedBy == Self.installedBySync || installedBy == Self.installedByDev
    }

    enum CodingKeys: String, CodingKey {
        case schema = "c11_skill_schema"
        case packageName = "package"
        case skillVersion = "skill_version"
        case installedAt = "installed_at"
        case appVersion = "app_version"
        case appBuild = "app_build"
        case commitShort = "commit"
        case sourceContentHash = "source_sha256"
        case installedBy = "installed_by"
    }
}

enum SkillInstallerState: String, Equatable, CaseIterable {
    case notInstalled
    case installedCurrent
    /// The copy is what c11 installed, and the bundle now differs from it.
    case installedOutdated
    /// The copy came from a checkout: the sync script or a development build
    /// wrote it and it is unchanged since, or the folder is a symlink.
    case installedFromCheckout
    /// The copy changed after it was stamped: a hand edit, or a sync by a
    /// script that kept the app's stamp.
    case installedModified
    case installedNoManifest
    case schemaMismatch

    /// A copy someone other than this bundle put in place. c11 keeps it unless
    /// the operator asks for it to be replaced; the bundle may be older.
    var isLocalCopy: Bool {
        self == .installedFromCheckout || self == .installedModified
    }
}

struct SkillInstallerPackageStatus: Equatable {
    let package: SkillInstallerPackage
    let target: SkillInstallerTarget
    let destinationDir: URL
    let state: SkillInstallerState
    let record: SkillInstallerRecord?
    let sourceContentHash: String
}

struct SkillInstallerApplyResult: Equatable {
    let target: SkillInstallerTarget
    let installed: [String]
    let refreshed: [String]
    let skipped: [String]
    /// Local copies (`SkillInstallerState.isLocalCopy`) left in place.
    let keptLocal: [String]
    let destDir: URL
    /// Retired packages (`SkillInstaller.retiredPackages`) whose stamped copy was removed.
    var retired: [String] = []
}

struct SkillInstallerRemoveResult: Equatable {
    let target: SkillInstallerTarget
    let removed: [String]
    let skipped: [String]
    /// Local copies (`SkillInstallerState.isLocalCopy`) left in place.
    let keptLocal: [String]
    let destDir: URL
    /// Retired packages (`SkillInstaller.retiredPackages`) whose stamped copy was removed.
    var retired: [String] = []
}

struct SkillInstallerError: Error, CustomStringConvertible {
    enum Code: String {
        case noSourceFound
        case sourceNotReadable
        case targetNotDetected
        case destUnwritable
        case destNotManaged
        case copyFailed
        case manifestMalformed
        case emptyPackageSet
    }
    let code: Code
    let message: String
    let path: String?

    init(code: Code, message: String, path: String? = nil) {
        self.code = code
        self.message = message
        self.path = path
    }

    var description: String { message }
}

// MARK: - SkillInstaller namespace

enum SkillInstaller {
    static let manifestFilename = ".c11-skill.json"

    /// Packages a bundle no longer ships, mapped to the package that replaced them. The
    /// retired line's sidecar skill folded into `c11` (C11H-269), and `c11-debug-windows`
    /// retired with nothing in its place (C11H-437; the Debug menu windows stay). Asking for
    /// one means `c11`, and installing or removing c11's skills also removes a copy c11
    /// stamped under the old name, so no agent keeps loading it. An unstamped folder of that
    /// name is never touched. `scripts/sync-installed-skills.sh` keeps the same list.
    static let retiredPackages: [String: String] = ["c11h": "c11", "c11-debug-windows": "c11"] // c11-2.0:legacy

    // MARK: Source discovery

    /// Locate the bundled `skills/` directory. Tries (in order):
    ///   1) adjacent to the executable's `Contents/Resources/skills/` (shipped .app)
    ///   2) walking up from the executable to find `<repo>/skills/` (dev)
    ///   3) `C11_SKILLS_SOURCE` (or `CMUX_SKILLS_SOURCE`) env var as an explicit override
    static func defaultSourceURL(
        executableURL: URL?,
        env: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        if let override = env["C11_SKILLS_SOURCE"] ?? env["CMUX_SKILLS_SOURCE"], !override.isEmpty {
            let url = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
            if fileManager.fileExists(atPath: url.path) {
                return url.standardizedFileURL
            }
        }

        guard let executableURL else { return nil }
        var current = executableURL.deletingLastPathComponent().standardizedFileURL
        while true {
            if current.lastPathComponent == "Contents" {
                let bundled = current
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent("skills", isDirectory: true)
                if fileManager.fileExists(atPath: bundled.path) {
                    return bundled.standardizedFileURL
                }
            }

            let projectMarker = current.appendingPathComponent("GhosttyTabs.xcodeproj/project.pbxproj", isDirectory: false)
            let repoSkills = current.appendingPathComponent("skills", isDirectory: true)
            if fileManager.fileExists(atPath: projectMarker.path),
               fileManager.fileExists(atPath: repoSkills.path) {
                return repoSkills.standardizedFileURL
            }

            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Each direct child of `sourceDir` that contains a `SKILL.md` is a skill
    /// candidate. If `sourceDir/MANIFEST.json` declares an `installable` list,
    /// that list filters the candidates (so maintainer-only skills like
    /// `release` are not pushed to user machines). Packages are returned in
    /// stable alphabetical order.
    static func discoverPackages(
        sourceDir: URL,
        only: Set<String>? = nil,
        fileManager: FileManager = .default
    ) throws -> [SkillInstallerPackage] {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw SkillInstallerError(
                code: .noSourceFound,
                message: "Bundled skills directory not found at \(sourceDir.path)."
            )
        }
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: sourceDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SkillInstallerError(
                code: .sourceNotReadable,
                message: "Cannot enumerate skills source: \(error.localizedDescription)"
            )
        }

        // With an explicit `only` the caller is the authority and the bundled MANIFEST is not
        // consulted; without one, the MANIFEST's `installable` list filters the candidates.
        let allowlist: Set<String>? = only == nil
            ? try readInstallableAllowlist(sourceDir: sourceDir, fileManager: fileManager) : nil

        let packages: [SkillInstallerPackage] = children.compactMap { url in
            var childIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &childIsDir), childIsDir.boolValue else {
                return nil
            }
            let skillMd = url.appendingPathComponent("SKILL.md", isDirectory: false)
            guard fileManager.fileExists(atPath: skillMd.path) else { return nil }
            let name = url.lastPathComponent
            if let allowlist, !allowlist.contains(name) { return nil }
            if let only, !only.contains(name) { return nil }
            return SkillInstallerPackage(
                name: name,
                version: readSkillVersion(from: skillMd, fileManager: fileManager) ?? "0",
                description: readSkillDescription(from: skillMd, fileManager: fileManager),
                sourceDir: url.standardizedFileURL
            )
        }
        return packages.sorted { $0.name < $1.name }
    }

    /// Read a YAML frontmatter scalar value by key from a SKILL.md file.
    /// Only matches values on the same line as the key (no folded/literal
    /// scalars). Strips surrounding `"` or `'` and trims whitespace. Returns
    /// nil if the file has no frontmatter, the key is missing, or the value
    /// is empty after trimming. Single-line contract is intentional — see
    /// the C11-111 plan; bundled SKILL.md files are guarded against
    /// multi-line descriptions by BundledSkillsManifestTests.
    private static func readFrontmatterValue(
        for key: String,
        from skillFile: URL,
        fileManager: FileManager
    ) -> String? {
        guard let data = fileManager.contents(atPath: skillFile.path),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        var lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "---" else {
            return nil
        }
        lines.removeFirst()
        let prefix = "\(key):"
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---" { break }
            guard trimmed.hasPrefix(prefix) else { continue }
            let rawValue = String(trimmed.dropFirst(prefix.count))
            let value = rawValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private static func readSkillVersion(from skillFile: URL, fileManager: FileManager) -> String? {
        readFrontmatterValue(for: "version", from: skillFile, fileManager: fileManager)
    }

    private static func readSkillDescription(from skillFile: URL, fileManager: FileManager) -> String? {
        readFrontmatterValue(for: "description", from: skillFile, fileManager: fileManager)
    }

    /// Returns the `installable` allowlist from `MANIFEST.json`, or nil if the
    /// manifest file is absent (in which case every direct-child package is
    /// installable). A present-but-malformed manifest throws — failing closed
    /// so a packaging mistake can never silently broaden what c11 ships.
    private static func readInstallableAllowlist(
        sourceDir: URL,
        fileManager: FileManager
    ) throws -> Set<String>? {
        let manifest = sourceDir.appendingPathComponent("MANIFEST.json", isDirectory: false)
        guard fileManager.fileExists(atPath: manifest.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: manifest)
        } catch {
            throw SkillInstallerError(
                code: .manifestMalformed,
                message: "Cannot read \(manifest.path): \(error.localizedDescription)",
                path: manifest.path
            )
        }
        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SkillInstallerError(
                code: .manifestMalformed,
                message: "\(manifest.path) is not valid JSON: \(error.localizedDescription)",
                path: manifest.path
            )
        }
        guard let dict = obj as? [String: Any] else {
            throw SkillInstallerError(
                code: .manifestMalformed,
                message: "\(manifest.path) must be a JSON object.",
                path: manifest.path
            )
        }
        guard let raw = dict["installable"] else {
            // `installable` key missing — treat as "no filtering" to stay
            // forward-compatible with manifests that only carry metadata.
            return nil
        }
        guard let list = raw as? [String] else {
            throw SkillInstallerError(
                code: .manifestMalformed,
                message: "\(manifest.path) 'installable' must be an array of strings.",
                path: manifest.path
            )
        }
        return Set(list)
    }

    // MARK: Hashing

    /// Deterministic SHA-256 over a directory. Each file contributes
    ///   UInt64BE(path_len) || path_bytes || UInt64BE(content_len) || content_bytes
    /// to a running SHA-256. Length-prefixing ensures the hash is unambiguous
    /// for arbitrary file bytes — two different directory shapes cannot
    /// produce colliding byte streams the way NUL-delimited framing could.
    /// Finder's `.DS_Store` files are not content and are skipped, so opening
    /// an installed copy in Finder doesn't make it look edited.
    /// `scripts/sync-installed-skills.sh` computes the same hash; keep them in step.
    ///
    /// - Parameters:
    ///   - dir: directory to hash.
    ///   - skipInstallerManifest: when true, the on-disk manifest file
    ///     (`.c11-skill.json`) at the top level is excluded from the hash.
    ///     Used on destination dirs so the manifest's presence doesn't
    ///     invalidate a comparison against the source hash. Defaults to false
    ///     so source hashes include every file (including dotfiles) and
    ///     changes to hidden source files perturb the hash as expected.
    static func contentHash(
        of dir: URL,
        skipInstallerManifest: Bool = false,
        fileManager: FileManager = .default
    ) throws -> String {
        let base = dir.standardizedFileURL
        let basePath = base.path
        guard let enumerator = fileManager.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            throw SkillInstallerError(
                code: .sourceNotReadable,
                message: "Cannot enumerate directory: \(base.path)"
            )
        }
        var entries: [(rel: String, absolute: URL)] = []
        for case let fileURL as URL in enumerator {
            let resolved = fileURL.standardizedFileURL
            let rel = String(resolved.path.dropFirst(basePath.count).drop(while: { $0 == "/" }))
            if rel.isEmpty { continue }
            if skipInstallerManifest && rel == manifestFilename { continue }
            if resolved.lastPathComponent == ".DS_Store" { continue }
            let values = try resolved.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            entries.append((rel, resolved))
        }
        entries.sort { $0.rel < $1.rel }

        var hasher = SHA256()
        for entry in entries {
            let relBytes = Data(entry.rel.utf8)
            hasher.update(data: uint64BigEndian(UInt64(relBytes.count)))
            hasher.update(data: relBytes)
            let fileData = try Data(contentsOf: entry.absolute)
            hasher.update(data: uint64BigEndian(UInt64(fileData.count)))
            hasher.update(data: fileData)
        }
        let digest = hasher.finalize()
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func uint64BigEndian(_ value: UInt64) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    // MARK: Status

    static func status(
        for target: SkillInstallerTarget,
        home: URL,
        sourceDir: URL,
        only: Set<String>? = nil,
        fileManager: FileManager = .default
    ) throws -> [SkillInstallerPackageStatus] {
        let packages = try discoverPackages(sourceDir: sourceDir, only: only, fileManager: fileManager)
        let destRoot = target.skillsDir(home: home)
        return try packages.map { package in
            let destDir = destRoot.appendingPathComponent(package.name, isDirectory: true)
            let sourceHash = try contentHash(of: package.sourceDir, fileManager: fileManager)
            let manifest = destDir.appendingPathComponent(manifestFilename, isDirectory: false)
            var destExists: ObjCBool = false
            let destPresent = fileManager.fileExists(atPath: destDir.path, isDirectory: &destExists) && destExists.boolValue
            let manifestPresent = fileManager.fileExists(atPath: manifest.path)
            // A package folder linked into a checkout is managed there; replacing
            // it would delete the link.
            let destIsLink = (try? fileManager.attributesOfItem(atPath: destDir.path))?[.type] as? FileAttributeType
                == .typeSymbolicLink

            if !destPresent {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .notInstalled,
                    record: nil,
                    sourceContentHash: sourceHash
                )
            }
            if destIsLink {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .installedFromCheckout,
                    record: manifestPresent
                        ? (try? JSONDecoder().decode(SkillInstallerRecord.self, from: Data(contentsOf: manifest)))
                        : nil,
                    sourceContentHash: sourceHash
                )
            }
            if !manifestPresent {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .installedNoManifest,
                    record: nil,
                    sourceContentHash: sourceHash
                )
            }
            let record: SkillInstallerRecord
            do {
                let data = try Data(contentsOf: manifest)
                record = try JSONDecoder().decode(SkillInstallerRecord.self, from: data)
            } catch {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .installedNoManifest,
                    record: nil,
                    sourceContentHash: sourceHash
                )
            }
            if record.schema != SkillInstallerRecord.schemaVersion {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .schemaMismatch,
                    record: record,
                    sourceContentHash: sourceHash
                )
            }
            if record.packageName != package.name {
                // Manifest's package doesn't match the directory it lives in —
                // treat as tampered/unmanaged.
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .installedNoManifest,
                    record: record,
                    sourceContentHash: sourceHash
                )
            }
            // `.installedCurrent` iff the manifest says our source hash AND the
            // on-disk destination content (excluding the manifest itself) also
            // hashes to it. Otherwise the stamp decides who owns the copy: one
            // that still matches its stamp's hash is unchanged since it was
            // written, so an app-written copy is outdated and a sync-written one
            // came from a checkout. A copy that no longer matches its stamp was
            // edited after it was written. Neither local kind is offered as an
            // update, because the bundle may be the older copy.
            let destHash: String
            do {
                destHash = try contentHash(
                    of: destDir,
                    skipInstallerManifest: true,
                    fileManager: fileManager
                )
            } catch {
                return SkillInstallerPackageStatus(
                    package: package,
                    target: target,
                    destinationDir: destDir,
                    state: .installedOutdated,
                    record: record,
                    sourceContentHash: sourceHash
                )
            }
            let state: SkillInstallerState
            if record.sourceContentHash == sourceHash && destHash == sourceHash {
                state = .installedCurrent
            } else if destHash == sourceHash {
                // Bundled content under a stale stamp: rewriting it changes no file.
                state = .installedOutdated
            } else if destHash != record.sourceContentHash {
                state = .installedModified
            } else if record.isFromCheckout {
                state = .installedFromCheckout
            } else {
                state = .installedOutdated
            }
            return SkillInstallerPackageStatus(
                package: package,
                target: target,
                destinationDir: destDir,
                state: state,
                record: record,
                sourceContentHash: sourceHash
            )
        }
    }

    // MARK: Install

    struct AppIdentity {
        let version: String
        let build: String
        let commitShort: String
        /// A Debug or tagged build, or a `C11_SKILLS_SOURCE` override: its skills
        /// come from a checkout, so its copies are stamped `dev`, not `app`.
        var isDevelopmentBuild: Bool = false

        static var current: AppIdentity {
            let info = Bundle.main.infoDictionary ?? [:]
            let version = (info["CFBundleShortVersionString"] as? String) ?? "0.0.0"
            let build = (info["CFBundleVersion"] as? String) ?? "0"
            let commit = (info["CMUXCommit"] as? String) ?? ""
            return AppIdentity(
                version: version,
                build: build,
                commitShort: commit,
                isDevelopmentBuild: isDevelopmentBuild(environment: ProcessInfo.processInfo.environment)
            )
        }

        static func isDevelopmentBuild(environment: [String: String], isDebug: Bool = isCompiledDebug) -> Bool {
            if isDebug { return true }
            func present(_ key: String) -> Bool {
                !(environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if ["C11_TAG", "CMUX_TAG"].contains(where: present) { return true }
            // An override counts only when `defaultSourceURL` would use it.
            return ["C11_SKILLS_SOURCE", "CMUX_SKILLS_SOURCE"].contains { key in
                guard present(key), let raw = environment[key] else { return false }
                return FileManager.default.fileExists(atPath: (raw as NSString).expandingTildeInPath)
            }
        }

        static var isCompiledDebug: Bool {
            #if DEBUG
            true
            #else
            false
            #endif
        }
    }

    /// Copy every bundled package into `<home>/.<target>/skills/<package>/`, writing
    /// a manifest per package. Idempotent: packages whose source hash matches the
    /// manifest are skipped unless `force` is true. Local copies (synced from a
    /// checkout, or edited) are kept unless `force` is true. `packages` limits
    /// the call to those names; the UI always passes the rows it showed.
    static func install(
        target: SkillInstallerTarget,
        home: URL,
        sourceDir: URL,
        force: Bool,
        packages: Set<String>? = nil,
        appIdentity: AppIdentity = .current,
        now: () -> Date = Date.init,
        only: Set<String>? = nil,
        fileManager: FileManager = .default
    ) throws -> SkillInstallerApplyResult {
        let statuses = try status(for: target, home: home, sourceDir: sourceDir, only: only, fileManager: fileManager)
        if statuses.isEmpty {
            throw SkillInstallerError(
                code: .emptyPackageSet,
                message: "No installable skill packages found in \(sourceDir.path). Check the bundled skills/MANIFEST.json.",
                path: sourceDir.path
            )
        }
        let destRoot = target.skillsDir(home: home)
        do {
            try fileManager.createDirectory(at: destRoot, withIntermediateDirectories: true)
        } catch {
            throw SkillInstallerError(
                code: .destUnwritable,
                message: "Cannot create \(destRoot.path): \(error.localizedDescription)",
                path: destRoot.path
            )
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let timestamp = isoFormatter.string(from: now())

        var installed: [String] = []
        var refreshed: [String] = []
        var skipped: [String] = []
        var keptLocal: [String] = []

        for st in statuses {
            if let packages, !packages.contains(st.package.name) { continue }
            let dest = st.destinationDir
            let isUpToDate = (st.state == .installedCurrent)
            if isUpToDate && !force {
                skipped.append(st.package.name)
                continue
            }
            if st.state.isLocalCopy && !force {
                keptLocal.append(st.package.name)
                continue
            }

            // Safety: a destination directory without a valid c11 manifest
            // is presumed user-owned — refuse to clobber it unless the
            // operator explicitly passes --force. `.schemaMismatch` means an
            // older manifest version that we can't safely migrate; treat the
            // same way. This is the symmetry referenced by `remove()`: if a
            // directory is unsafe to uninstall, it is unsafe to replace.
            if (st.state == .installedNoManifest || st.state == .schemaMismatch) && !force {
                throw SkillInstallerError(
                    code: .destNotManaged,
                    message: "\(dest.path) already exists but is not a c11-managed skill. Re-run with --force to replace it.",
                    path: dest.path
                )
            }

            // Remove any prior copy to avoid leaving orphaned files behind.
            if fileManager.fileExists(atPath: dest.path) {
                do {
                    try fileManager.removeItem(at: dest)
                } catch {
                    throw SkillInstallerError(
                        code: .copyFailed,
                        message: "Cannot remove existing \(dest.path): \(error.localizedDescription)",
                        path: dest.path
                    )
                }
            }
            do {
                try fileManager.copyItem(at: st.package.sourceDir, to: dest)
            } catch {
                throw SkillInstallerError(
                    code: .copyFailed,
                    message: "Cannot copy \(st.package.name) to \(dest.path): \(error.localizedDescription)",
                    path: dest.path
                )
            }

            let record = SkillInstallerRecord(
                schema: SkillInstallerRecord.schemaVersion,
                packageName: st.package.name,
                skillVersion: st.package.version,
                installedAt: timestamp,
                appVersion: appIdentity.version,
                appBuild: appIdentity.build,
                commitShort: appIdentity.commitShort,
                sourceContentHash: st.sourceContentHash,
                installedBy: appIdentity.isDevelopmentBuild
                    ? SkillInstallerRecord.installedByDev
                    : SkillInstallerRecord.installedByApp
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(record)
            try data.write(to: dest.appendingPathComponent(manifestFilename, isDirectory: false), options: .atomic)

            switch st.state {
            case .notInstalled:
                installed.append(st.package.name)
            case .installedCurrent, .installedOutdated, .installedFromCheckout, .installedModified,
                 .installedNoManifest, .schemaMismatch:
                refreshed.append(st.package.name)
            }
        }

        return SkillInstallerApplyResult(
            target: target,
            installed: installed,
            refreshed: refreshed,
            skipped: skipped,
            keptLocal: keptLocal,
            destDir: destRoot
        )
    }

    // MARK: Remove

    /// Remove c11-installed skill packages from a target. Only removes a
    /// package dir if its `.c11-skill.json` manifest is present — protects
    /// directories the user created themselves. Local copies (synced from a
    /// checkout, or edited) are kept unless `force` is true.
    static func remove(
        target: SkillInstallerTarget,
        home: URL,
        sourceDir: URL,
        force: Bool = false,
        packages named: Set<String>? = nil,
        only: Set<String>? = nil,
        fileManager: FileManager = .default
    ) throws -> SkillInstallerRemoveResult {
        let packages = try discoverPackages(sourceDir: sourceDir, only: only, fileManager: fileManager)
            .filter { named?.contains($0.name) ?? true }
        let destRoot = target.skillsDir(home: home)
        var removed: [String] = []
        var skipped: [String] = []
        var keptLocal: [String] = []
        let localCopies = force ? [] : Set(
            try status(for: target, home: home, sourceDir: sourceDir, only: only, fileManager: fileManager)
                .filter { $0.state.isLocalCopy }
                .map(\.package.name)
        )

        for pkg in packages {
            let dest = destRoot.appendingPathComponent(pkg.name, isDirectory: true)
            if localCopies.contains(pkg.name) {
                keptLocal.append(pkg.name)
                continue
            }
            let manifest = dest.appendingPathComponent(manifestFilename, isDirectory: false)
            guard fileManager.fileExists(atPath: dest.path) else {
                skipped.append(pkg.name)
                continue
            }
            guard fileManager.fileExists(atPath: manifest.path) else {
                // User-owned; don't touch.
                skipped.append(pkg.name)
                continue
            }
            // Decode and verify the manifest before deleting: a file named
            // `.c11-skill.json` alone is not proof of c11 ownership.
            // Require current schema and a matching package name, or skip.
            let record: SkillInstallerRecord
            do {
                let data = try Data(contentsOf: manifest)
                record = try JSONDecoder().decode(SkillInstallerRecord.self, from: data)
            } catch {
                skipped.append(pkg.name)
                continue
            }
            guard record.schema == SkillInstallerRecord.schemaVersion,
                  record.packageName == pkg.name else {
                skipped.append(pkg.name)
                continue
            }
            do {
                try fileManager.removeItem(at: dest)
            } catch {
                throw SkillInstallerError(
                    code: .copyFailed,
                    message: "Cannot remove \(dest.path): \(error.localizedDescription)",
                    path: dest.path
                )
            }
            removed.append(pkg.name)
        }
        return SkillInstallerRemoveResult(
            target: target,
            removed: removed,
            skipped: skipped,
            keptLocal: keptLocal,
            destDir: destRoot
        )
    }

    // MARK: - c11 entry points

    /// What the app and the CLI call: the bundled skills `MANIFEST.json` lists, as c11 1.x
    /// installed them, plus the cleanup of `retiredPackages`.
    static func c11Status(
        for target: SkillInstallerTarget, home: URL, sourceDir: URL,
        fileManager: FileManager = .default
    ) throws -> [SkillInstallerPackageStatus] {
        try status(for: target, home: home, sourceDir: sourceDir, fileManager: fileManager)
    }

    /// Installs `packages` (nil: every bundled one). A retired package is retired only when
    /// its replacement is among those installed.
    static func c11Install(
        target: SkillInstallerTarget, home: URL, sourceDir: URL, force: Bool,
        packages: Set<String>? = nil, appIdentity: AppIdentity = .current,
        now: () -> Date = Date.init, fileManager: FileManager = .default
    ) throws -> SkillInstallerApplyResult {
        var result = try install(target: target, home: home, sourceDir: sourceDir, force: force,
                                 packages: packages, appIdentity: appIdentity, now: now,
                                 fileManager: fileManager)
        let retiring = Set(retiredPackages.filter { packages?.contains($0.value) ?? true }.keys)
        let retirement = try retireStaleCopies(target: target, home: home, names: retiring,
                                               force: force, fileManager: fileManager)
        result.retired = retirement.retired
        if !retirement.keptLocal.isEmpty {
            result = SkillInstallerApplyResult(
                target: result.target, installed: result.installed, refreshed: result.refreshed,
                skipped: result.skipped, keptLocal: result.keptLocal + retirement.keptLocal,
                destDir: result.destDir, retired: result.retired)
        }
        return result
    }

    /// Removes `packages` (nil: every bundled one) and retires the copies named in `retiring`
    /// (nil: every retired package when no packages are named, none otherwise).
    static func c11Remove(
        target: SkillInstallerTarget, home: URL, sourceDir: URL, force: Bool = false,
        packages: Set<String>? = nil, retiring: Set<String>? = nil,
        fileManager: FileManager = .default
    ) throws -> SkillInstallerRemoveResult {
        var result = try remove(target: target, home: home, sourceDir: sourceDir, force: force,
                                packages: packages, fileManager: fileManager)
        let names = retiring ?? (packages == nil ? Set(retiredPackages.keys) : [])
        let retirement = try retireStaleCopies(target: target, home: home, names: names,
                                               force: force, fileManager: fileManager)
        result.retired = retirement.retired
        if !retirement.keptLocal.isEmpty {
            result = SkillInstallerRemoveResult(
                target: result.target, removed: result.removed, skipped: result.skipped,
                keptLocal: result.keptLocal + retirement.keptLocal, destDir: result.destDir,
                retired: result.retired)
        }
        return result
    }

    /// Removes each named `retiredPackages` copy whose `.c11-skill.json` stamp names that
    /// package under the current schema. A local copy (edited since it was stamped, written
    /// from a checkout, a symlink, or holding local structure) is kept unless `force`, by the
    /// rule `status` applies to bundled packages. A folder without a valid stamp is never
    /// touched. `scripts/sync-installed-skills.sh` retires by the same rule.
    static func retireStaleCopies(
        target: SkillInstallerTarget, home: URL, names: Set<String>, force: Bool,
        fileManager: FileManager = .default
    ) throws -> (retired: [String], keptLocal: [String]) {
        let destRoot = target.skillsDir(home: home)
        var retired: [String] = []
        var keptLocal: [String] = []
        for name in names.intersection(retiredPackages.keys).sorted() {
            let dest = destRoot.appendingPathComponent(name, isDirectory: true)
            let stamp = dest.appendingPathComponent(manifestFilename, isDirectory: false)
            guard let data = try? Data(contentsOf: stamp),
                  let record = try? JSONDecoder().decode(SkillInstallerRecord.self, from: data),
                  record.schema == SkillInstallerRecord.schemaVersion,
                  record.packageName == name else { continue }
            if !force {
                let isLink = (try? fileManager.destinationOfSymbolicLink(atPath: dest.path)) != nil
                let destHash = try? contentHash(of: dest, skipInstallerManifest: true, fileManager: fileManager)
                if isLink || record.isFromCheckout || holdsLocalStructure(dest, fileManager: fileManager)
                    || destHash != record.sourceContentHash {
                    keptLocal.append(name)
                    continue
                }
            }
            do {
                try fileManager.removeItem(at: dest)
            } catch {
                throw SkillInstallerError(
                    code: .copyFailed,
                    message: "Cannot remove \(dest.path): \(error.localizedDescription)",
                    path: dest.path
                )
            }
            retired.append(name)
        }
        return (retired, keptLocal)
    }

    /// Whether a copy holds anything an installer never writes: a symlink (the stamp
    /// included) or a FIFO, socket or device. The content hash reads only regular files, so a
    /// copy carrying one of these was changed by hand even when its hash still matches.
    static func holdsLocalStructure(_ dir: URL, fileManager: FileManager = .default) -> Bool {
        guard let entries = fileManager.enumerator(atPath: dir.path) else { return true }
        for case let rel as String in entries {
            let path = dir.appendingPathComponent(rel).path
            guard let type = (try? fileManager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType,
                  type == .typeRegular || type == .typeDirectory else { return true }
        }
        return false
    }

    // MARK: - Plugin install/remove (OpenCode)

    /// Result type for plugin install/remove operations.
    struct SkillInstallerPluginResult: Equatable {
        let target: SkillInstallerTarget
        let installed: [String]
        let removed: [String]
        let skipped: [String]
        let destDir: URL
    }

    /// Discover bundled plugin files under `<sourceDir>/opencode-plugins/`.
    /// Each `.js` file is a plugin candidate. Returns sorted by filename.
    static func discoverPlugins(
        sourceDir: URL,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        let pluginSourceDir = sourceDir.appendingPathComponent("opencode-plugins", isDirectory: true)
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: pluginSourceDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        let children = try fileManager.contentsOfDirectory(
            at: pluginSourceDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        return children
            .filter { $0.pathExtension == "js" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// SHA-256 hash of a single file. Used for plugin content comparison.
    static func fileContentHash(
        of file: URL,
        fileManager: FileManager = .default
    ) throws -> String {
        guard let data = fileManager.contents(atPath: file.path) else {
            throw SkillInstallerError(
                code: .sourceNotReadable,
                message: "Cannot read file: \(file.path)"
            )
        }
        let digest = SHA256.hash(data: data)
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Compatibility entrypoint: persistent plugin installation is disabled.
    /// Do not inspect or modify tenant files, even for a direct or forced call.
    /// The OpenCode wrapper continues loading the bundled per-process plugin.
    static func installPlugins(
        target: SkillInstallerTarget,
        home: URL,
        sourceDir: URL,
        force: Bool,
        appIdentity: AppIdentity = .current,
        now: () -> Date = Date.init,
        fileManager: FileManager = .default
    ) throws -> SkillInstallerPluginResult {
        SkillInstallerPluginResult(
            target: target, installed: [], removed: [], skipped: [], destDir: target.pluginsDir(home: home)
        )
    }

    /// Compatibility entrypoint: old plugin copies belong to the operator.
    /// A historical c11 sidecar cannot authorize deletion of tenant files.
    static func removePlugins(
        target: SkillInstallerTarget,
        home: URL,
        sourceDir: URL,
        fileManager: FileManager = .default
    ) throws -> SkillInstallerPluginResult {
        SkillInstallerPluginResult(
            target: target, installed: [], removed: [], skipped: [], destDir: target.pluginsDir(home: home)
        )
    }
}
