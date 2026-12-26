import CryptoKit
import Darwin
import Foundation
import OSLog

/// The file a running program was started from: its volume and file number.
struct HCRunningFile: Equatable, Sendable {
    let device: UInt32
    let inode: UInt64

    /// Whether `file`, now at the program's path, is no longer what a process
    /// started at `startedMicroseconds` was started from: another file, or this
    /// one written to since. A date in the future says nothing (the restarted
    /// core would look replaced too), nor does a write that kept an old date.
    func wasReplaced(by file: HCFileIdentity, startedMicroseconds: UInt64, now: Date = Date()) -> Bool {
        guard device == UInt32(truncatingIfNeeded: file.device), inode == file.inode else { return true }
        let written = Double(file.modifiedSeconds) + Double(file.modifiedNanoseconds) / 1e9
        return written > Double(startedMicroseconds) / 1e6 && written <= now.timeIntervalSince1970
    }
}

/// All file hashing and kernel inspection runs on this actor, never a native
/// callback or main. A changed file identity invalidates the cached digest.
actor HCBuildVerifier {
    private static let logger = Logger(subsystem: "com.stage11.c11", category: "hc.identity")
    private var hashes: [String: (HCFileIdentity, String)] = [:]
    private let executablePath: @Sendable (Int32) -> String?
    private let runningFile: @Sendable (Int32, String) -> HCRunningFile?

    /// `executablePath` is the kernel's answer (`proc_pidpath`) and `runningFile`
    /// the file it has mapped for that path; tests give both so they never have
    /// to run ad hoc code to stand in for a core.
    init(executablePath: @escaping @Sendable (Int32) -> String? = { HCBuildVerifier.kernelExecutablePath($0) },
         runningFile: @escaping @Sendable (Int32, String) -> HCRunningFile? = { HCBuildVerifier.kernelRunningFile($0, path: $1) }) {
        self.executablePath = executablePath
        self.runningFile = runningFile
    }

    static func kernelExecutablePath(_ pid: Int32) -> String? {
        #if !os(macOS)
        return LinuxProc.executablePath(pid)
        #else
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
        #endif
    }

    /// The file process `pid` runs as `path`, from its mapped program. After the
    /// file at `path` is replaced this is still the old one, while
    /// `proc_pidpath` goes on naming the path. Nil when the kernel does not say.
    static func kernelRunningFile(_ pid: Int32, path: String) -> HCRunningFile? {
        #if !os(macOS)
        return nil
        #else
        var address: UInt64 = 0
        // The program's own segments come first; the bound only stops a scan
        // of a process that maps no file under this path.
        for _ in 0..<64 {
            var region = proc_regionwithpathinfo()
            let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { return nil }
            let file = region.prp_vip.vip_vi.vi_stat
            let mapped = withUnsafeBytes(of: region.prp_vip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if file.vst_ino != 0, mapped == path { return HCRunningFile(device: file.vst_dev, inode: file.vst_ino) }
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard next > address else { return nil }
            address = next
        }
        return nil
        #endif
    }

    func validateOwnedState(_ configuration: HCLaunchConfiguration, coreID: String) throws {
        try Self.verifyStateEndpoint(configuration, expectedCoreID: coreID)
    }

    func verifyPin(_ configuration: HCLaunchConfiguration) throws -> HCFileIdentity {
        let (identity, hash) = try fingerprint(configuration.executableURL)
        guard hash == configuration.pin.executableSHA256 else { throw HCUnavailableReason.pinMismatch }
        return identity
    }

    func verify(_ peer: HCPeerEvidence, configuration: HCLaunchConfiguration) throws -> HCVerifiedPeer {
        guard peer.uid == getuid(), peer.pid > 0, peer.pid == peer.statusPID else { throw HCUnavailableReason.foreignSession }
        guard peer.protocolGeneration == configuration.pin.protocolGeneration,
              peer.features.contains("framed"),
              Set(["server.restart", "terminal.run", "terminal.attach", "events.subscribe"]).isSubset(of: peer.methods) else {
            throw HCUnavailableReason.incompatibleProtocol
        }
        try Self.verifyStateEndpoint(configuration, expectedCoreID: peer.coreID)
        var socketInfo = stat()
        guard lstat(configuration.socketURL.path, &socketInfo) == 0,
              socketInfo.st_uid == getuid(), socketInfo.st_mode & S_IFMT == S_IFSOCK else {
            throw HCUnavailableReason.foreignSession
        }
        let before = try Self.processIdentity(peer.pid)
        _ = try verifyPin(configuration)
        // C11H-441: an update that replaces the app in place (Sparkle swaps the
        // bundle, then deletes the old one) leaves the previous release's core
        // running from a file that no longer exists. The kernel then names no
        // path for it (proc_pidpath fails with ENOENT), or a path already gone.
        var served: (executable: URL, file: HCFileIdentity, hash: String)?
        if let path = executablePath(peer.pid) {
            let executable = URL(fileURLWithPath: path)
            do {
                let (file, hash) = try fingerprint(executable)
                // C11-786: the path can hold another file by now, with the very
                // same bytes (the same build copied over itself, or rebuilt). hc
                // knows its build by the file and its date, so a core left on the
                // old one refuses every holder it starts from the new one, and
                // with none running every new terminal, whatever the hash says.
                if let running = runningFile(peer.pid, path),
                   running.wasReplaced(by: file, startedMicroseconds: before.startTimeMicroseconds) {
                    Self.logger.notice("hc_serving_executable_replaced pid=\(peer.pid)")
                } else {
                    served = (executable, file, hash)
                }
            } catch HCUnavailableReason.coreUnreachable {}
        }
        guard try Self.processIdentity(peer.pid) == before else { throw HCUnavailableReason.connectionLost }
        guard let served else {
            // Still this session's core (uid, pid, socket, core.lock and core.json
            // checked above), so a same-session foreign build: the planned restart
            // hands it to this build's pin, and the holder keeps every program
            // running. Nothing is hashed, so it is never adopted as pinned.
            Self.logger.notice("hc_serving_executable_gone served_version=\(peer.version, privacy: .public) pid=\(peer.pid) start_us=\(before.startTimeMicroseconds)")
            let unknown = HCPin(version: peer.version, archiveSHA256: "", executableSHA256: "", protocolGeneration: peer.protocolGeneration)
            return HCVerifiedPeer(identity: HCBuildIdentity(pin: unknown, executablePath: "",
                fileIdentity: HCFileIdentity(device: 0, inode: 0, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0),
                process: before, coreID: peer.coreID, protocolGeneration: peer.protocolGeneration),
                isPinnedBuild: false)
        }
        let (executable, file, hash) = served
        // L2: the serving binary is the launch binary, or one the tuple accepts
        // as already serving (C11H-66's transition from M1's external pin).
        let accepted = configuration.servingBinaries.first { serving in
            executable.standardizedFileURL == serving.executableURL.standardizedFileURL
                && hash == serving.pin.executableSHA256 && peer.version == serving.pin.version
        }
        let pinned = accepted != nil
        if !pinned {
            Self.logger.error("hc_serving_build_refused expected_version=\(configuration.pin.version, privacy: .public) expected_sha256=\(configuration.pin.executableSHA256, privacy: .public) served_version=\(peer.version, privacy: .public) served_sha256=\(hash, privacy: .public) pid=\(peer.pid) start_us=\(before.startTimeMicroseconds)")
        }
        let observedPin = accepted?.pin ?? HCPin(version: peer.version, archiveSHA256: "",
            executableSHA256: hash, protocolGeneration: peer.protocolGeneration)
        return HCVerifiedPeer(identity: HCBuildIdentity(pin: observedPin, executablePath: executable.path,
            fileIdentity: file, process: before, coreID: peer.coreID, protocolGeneration: peer.protocolGeneration),
            isPinnedBuild: pinned)
    }

    static func processIdentity(_ pid: Int32) throws -> HCProcessIdentity {
        #if !os(macOS)
        guard pid > 0, let stat = LinuxProc.stat(pid), stat.state != "Z", LinuxProc.uid(pid) == getuid() else {
            throw HCUnavailableReason.connectionLost
        }
        return HCProcessIdentity(pid: pid, startTimeMicroseconds: LinuxProc.epochMicroseconds(stat))
        #else
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { throw HCUnavailableReason.connectionLost }
        return HCProcessIdentity(pid: pid,
            startTimeMicroseconds: UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec))
        #endif
    }

    /// Exact incarnation only. A recycled pid means the original process exited.
    static func isRunning(_ process: HCProcessIdentity) -> Bool {
        (try? processIdentity(process.pid)) == process
    }

    static func verifyStateEndpoint(_ configuration: HCLaunchConfiguration, expectedCoreID: String? = nil) throws {
        let lock = configuration.stateDirectory.appendingPathComponent("core.lock")
        do {
            let data = try PrivateFileWriter.readPrivateFile(at: lock, maxBytes: 4096)
            guard data == Data(configuration.socketURL.path.utf8) else { throw HCUnavailableReason.foreignSession }
        } catch let error as POSIXError where error.code == .ENOENT {
            guard expectedCoreID == nil else { throw HCUnavailableReason.foreignSession }
        }
        if let expectedCoreID {
            struct Identity: Decodable { let id: String }
            let data = try PrivateFileWriter.readPrivateFile(at: configuration.stateDirectory.appendingPathComponent("core.json"), maxBytes: 65536)
            guard !expectedCoreID.isEmpty, try JSONDecoder().decode(Identity.self, from: data).id == expectedCoreID else {
                throw HCUnavailableReason.foreignSession
            }
        }
    }

    private func fingerprint(_ url: URL) throws -> (HCFileIdentity, String) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw HCUnavailableReason.coreUnreachable }
            throw HCUnavailableReason.pinMismatch
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_uid == getuid() || info.st_uid == 0,
              info.st_size >= 0 else { throw HCUnavailableReason.pinMismatch }
        let identity = Self.fileIdentity(info)
        if let cached = hashes[url.path], cached.0 == identity { return cached }
        var digest = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw HCUnavailableReason.pinMismatch }
            if count == 0 { break }
            digest.update(data: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, Self.fileIdentity(after) == identity else { throw HCUnavailableReason.pinMismatch }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        hashes[url.path] = (identity, hash)
        return (identity, hash)
    }

    private static func fileIdentity(_ info: stat) -> HCFileIdentity {
        HCFileIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino), size: UInt64(info.st_size),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec))
    }
}
