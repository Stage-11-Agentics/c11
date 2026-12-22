import Darwin
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// Where the bundled CLI gets its socket password: the flag, the environment,
/// then the app's password file, and nowhere else. The CLI used to read a
/// Keychain item nothing writes, on every call (C11-745).
///
/// Each test runs the built CLI against a stand-in socket that applies the
/// app's password gate, with a temporary home, so no test reads this
/// machine's password file.
final class CLISocketPasswordTests: XCTestCase {
    private var root: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-745-\(UUID().uuidString.prefix(8))", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: no password anywhere

    func testWithoutAPasswordTheCLISendsNoAuthAndAnOpenSocketStillAnswers() throws {
        let socket = try FakeAppSocket(mode: .open)
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"])

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertFalse(socket.lines.contains { $0.hasPrefix("auth") || $0.contains("auth.login") },
                       "the CLI found a password with no flag, variable or file: \(socket.lines)")
        XCTAssertTrue(socket.lines.contains("ping"), "\(socket.lines)")
    }

    func testWithoutAPasswordAPasswordSocketRefusesTheCommand() throws {
        let socket = try FakeAppSocket(mode: .password(verify: { $0 == "expected" }))
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"])

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("Authentication required"), result.stderr)
        XCTAssertFalse(socket.lines.contains { $0.hasPrefix("auth") || $0.contains("auth.login") }, "\(socket.lines)")
        XCTAssertEqual(socket.servedAfterLogin, 0)
    }

    /// The built CLI imports no Keychain item call and no LocalAuthentication
    /// class, so its own code cannot call the Keychain. A binary stores the
    /// name of every symbol it imports as plain bytes, so a name that is
    /// nowhere in the file is not imported.
    func testTheBuiltCLILinksNoKeychainCall() throws {
        let binary = try Data(contentsOf: Self.bundledCLI(), options: .mappedIfSafe)
        XCTAssertNotNil(binary.range(of: Data("_swift_release".utf8)), "this is not the CLI's compiled image")
        for name in ["_SecItem", "_SecKeychain", "LAContext"] {
            XCTAssertNil(binary.range(of: Data(name.utf8)), "the CLI links \(name) again")
        }
    }

    // MARK: the password file

    func testThePasswordFileAuthenticatesOnAPasswordSocket() throws {
        let file = try savePasswordFile("from-the-file")
        let socket = try FakeAppSocket(mode: .password(verify: { candidate in
            SocketControlPasswordStore.verify(password: candidate, environment: [:], fileURL: file)
        }))
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"])

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertEqual(socket.lines.first, "auth from-the-file", "\(socket.lines)")
        XCTAssertGreaterThanOrEqual(socket.servedAfterLogin, 1, "\(socket.lines)")
    }

    /// A Claude hook resolves the password under its aggregate deadline, which
    /// takes the bounded file read.
    func testAHookUnderItsDeadlineAuthenticatesFromThePasswordFile() throws {
        let file = try savePasswordFile("from-the-file")
        let socket = try FakeAppSocket(mode: .password(verify: { candidate in
            SocketControlPasswordStore.verify(password: candidate, environment: [:], fileURL: file)
        }))
        defer { socket.stop() }

        // Widen the hook's quarter-second socket window for a loaded host.
        let result = try runPermissionHook(socket: socket, environment: ["C11_CLI_TEST_TIME_BUDGET_MS": "5000"])

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(socket.lines.first, "auth from-the-file", "\(socket.lines)")
        XCTAssertGreaterThanOrEqual(socket.servedAfterLogin, 1, "\(socket.lines)")
    }

    /// The file read is the one step that can wait on a disk. A Debug CLI's
    /// test seam holds it for ten seconds here. The hook must still answer at
    /// its quarter-second deadline, and send no login: the late read is dropped.
    func testAHookAnswersAtItsDeadlineWhenThePasswordFileReadStalls() throws {
        try savePasswordFile("from-the-file")
        // A CLI without the seam reads the file at once and logs in, which this refuses.
        let socket = try FakeAppSocket(mode: .password(verify: { _ in false }))
        defer { socket.stop() }

        let started = Date()
        let result = try runPermissionHook(
            socket: socket, environment: ["C11_CLI_TEST_PASSWORD_READ_STALL_MS": "10000"])
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        XCTAssertLessThan(elapsed, 5, "the hook waited on the password file read")
        XCTAssertFalse(socket.lines.contains { $0.hasPrefix("auth") }, "\(socket.lines)")
        XCTAssertEqual(socket.servedAfterLogin, 0)
    }

    // MARK: the environment

    func testTheLegacyVariableAuthenticatesAndBeatsTheFile() throws {
        try savePasswordFile("from-the-file")
        let variables = ["CMUX_SOCKET_PASSWORD": "from-the-legacy-variable"]
        let noFile = root.appendingPathComponent("no-file")
        let socket = try FakeAppSocket(mode: .password(verify: { candidate in
            SocketControlPasswordStore.verify(password: candidate, environment: variables, fileURL: noFile)
        }))
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"], environment: variables)

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertEqual(socket.lines.first, "auth from-the-legacy-variable", "\(socket.lines)")
    }

    /// `C11_SOCKET_PASSWORD` set to nothing: the app does not fall back to the
    /// legacy twin and expects the file's password, so the CLI must send that.
    func testAnEmptyCanonicalVariableHidesItsLegacyTwinAsInTheApp() throws {
        let file = try savePasswordFile("from-the-file")
        let variables = ["C11_SOCKET_PASSWORD": "", "CMUX_SOCKET_PASSWORD": "from-the-legacy-variable"]
        let socket = try FakeAppSocket(mode: .password(verify: { candidate in
            SocketControlPasswordStore.verify(password: candidate, environment: variables, fileURL: file)
        }))
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"], environment: variables)

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertEqual(socket.lines.first, "auth from-the-file", "\(socket.lines)")
    }

    /// Both names set to different values, which the app settles in favour of
    /// `C11_SOCKET_PASSWORD`: only a CLI that reads that name itself, first,
    /// sends the password the app expects.
    func testTheCanonicalVariableAuthenticatesAndBeatsItsLegacyTwin() throws {
        let variables = ["C11_SOCKET_PASSWORD": "from-the-variable", "CMUX_SOCKET_PASSWORD": "stale"]
        let noFile = root.appendingPathComponent("no-file")
        let socket = try FakeAppSocket(mode: .password(verify: { candidate in
            SocketControlPasswordStore.verify(password: candidate, environment: variables, fileURL: noFile)
        }))
        defer { socket.stop() }

        let result = try runCLI(["--socket", socket.path, "ping"], environment: variables)

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertEqual(socket.lines.first, "auth from-the-variable", "\(socket.lines)")
    }

    // MARK: the flag

    func testTheFlagBeatsTheEnvironmentAndTheFile() throws {
        try savePasswordFile("from-the-file")
        let socket = try FakeAppSocket(mode: .password(verify: { $0 == "from-the-flag" }))
        defer { socket.stop() }

        let result = try runCLI(
            ["--socket", socket.path, "--password", "from-the-flag", "ping"],
            environment: ["C11_SOCKET_PASSWORD": "from-the-variable", "CMUX_SOCKET_PASSWORD": "from-the-variable"])

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "PONG")
        XCTAssertEqual(socket.lines.first, "auth from-the-flag", "\(socket.lines)")
    }

    /// `claude-teams --password` hands the password to everything it launches.
    /// Those processes read `C11_SOCKET_PASSWORD` first, so it must carry the
    /// flag's value even when this process started with another one there.
    func testClaudeTeamsHandsTheFlagPasswordToItsTeammatesUnderBothNames() throws {
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let seen = root.appendingPathComponent("seen-by-claude")
        let claude = bin.appendingPathComponent("claude")
        try Data("""
        #!/bin/sh
        printf '%s|%s' "${C11_SOCKET_PASSWORD-unset}" "${CMUX_SOCKET_PASSWORD-unset}" > "$SEEN_BY_CLAUDE"

        """.utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)

        let result = try runCLI(
            ["--socket", "/tmp/c11-745-\(UUID().uuidString.prefix(8)).sock",
             "--password", "from-the-flag", "claude-teams", "--version"],
            environment: [
                "PATH": "\(bin.path):/usr/bin:/bin",
                "SEEN_BY_CLAUDE": seen.path,
                "C11_SOCKET_PASSWORD": "stale",
                "CMUX_SOCKET_PASSWORD": "stale",
            ])

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(try String(contentsOf: seen, encoding: .utf8), "from-the-flag|from-the-flag")
    }

    // MARK: harness

    /// Writes the password where a CLI whose home is `home` reads it, with the
    /// app's own writer and the app's own folder and file names.
    @discardableResult
    private func savePasswordFile(_ password: String) throws -> URL {
        try SocketControlPasswordStore.savePassword(password, fileURL: passwordFile)
        return passwordFile
    }

    /// The password file of a CLI whose home is `home`, from the app's own
    /// folder and file names.
    private var passwordFile: URL {
        home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(SocketControlPasswordStore.directoryName, isDirectory: true)
            .appendingPathComponent(SocketControlPasswordStore.fileName, isDirectory: false)
    }

    /// Runs a `PermissionRequest` hook, which arms the hook's aggregate
    /// deadline before it connects and logs in.
    private func runPermissionHook(
        socket: FakeAppSocket,
        environment overrides: [String: String] = [:]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        var environment = [
            "CMUX_BUNDLE_ID": "com.stage11.c11.password-test",
            "CMUX_CLAUDE_HOOK_STATE_PATH": root.appendingPathComponent("hook-state.json").path,
        ]
        environment.merge(overrides) { _, new in new }
        return try runCLI(
            ["--socket", socket.path, "claude-hook", "permission-request",
             "--workspace", UUID().uuidString, "--tab", UUID().uuidString],
            environment: environment,
            stdin: #"{"session_id":"c11-745","tool_name":"Bash","tool_use_id":"tool-1","tool_input":{"command":"true"}}"#
        )
    }

    private func runCLI(
        _ arguments: [String],
        environment overrides: [String: String] = [:],
        stdin: String = ""
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = try Self.bundledCLI()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("C11_") || key.hasPrefix("CMUX_") || key.hasPrefix("CLAUDE") {
            environment.removeValue(forKey: key)
        }
        environment["HOME"] = home.path
        environment["CFFIXED_USER_HOME"] = home.path
        environment["CMUX_CLI_SENTRY_DISABLED"] = "1"
        environment["CMUX_CLAUDE_HOOK_SENTRY_DISABLED"] = "1"
        environment["C11_QUIET_DISCOVERY"] = "1"
        // A CLI that cannot connect records the launch instead of opening an app.
        environment["C11_CLI_TEST_LAUNCH_LOG"] = root.appendingPathComponent("launches").path
        environment.merge(overrides) { _, new in new }
        process.environment = environment
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // Armed before the reads below, which wait for the CLI to close its
        // pipes: a CLI that hangs is ended here, and the reads then return.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        defer { watchdog.cancel() }
        if !stdin.isEmpty {
            input.fileHandleForWriting.write(Data(stdin.utf8))
        }
        try? input.fileHandleForWriting.close()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        guard exited.wait(timeout: .now() + 20) == .success, process.terminationReason == .exit else {
            if process.isRunning { process.terminate() }
            throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "c11 did not exit within 15 s"])
        }
        return (process.terminationStatus, String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
    }

    private static func bundledCLI() throws -> URL {
        var products = Bundle(for: CLISocketPasswordTests.self).bundleURL
        for _ in 0..<6 {
            for appName in ["c11 DEV.app", "c11.app"] {
                let cli = products.appendingPathComponent(appName + "/Contents/Resources/bin/c11")
                if FileManager.default.isExecutableFile(atPath: cli.path) { return cli }
            }
            products.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "bundled c11 CLI near \(products.path)"])
    }

    /// A stand-in for the app's socket. In password mode it applies the app's
    /// gate: until a connection logs in with `auth <password>`, every other
    /// line is refused. Each line is recorded before it is answered.
    private final class FakeAppSocket {
        enum Mode {
            case open
            case password(verify: (String) -> Bool)
        }

        let path = "/tmp/c11-745-\(UUID().uuidString.prefix(8)).sock"
        private let listener: Int32
        private let mode: Mode
        private let lock = NSLock()
        private var stopped = false
        private var received: [String] = []
        private var served = 0

        /// Every line received, in order.
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return received }
        /// Commands answered on a connection that had logged in.
        var servedAfterLogin: Int { lock.lock(); defer { lock.unlock() }; return served }

        init(mode: Mode) throws {
            self.mode = mode
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path) - 1
            path.withCString { source in
                withUnsafeMutablePointer(to: &address.sun_path) {
                    _ = strncpy(UnsafeMutableRawPointer($0).assumingMemoryBound(to: CChar.self), source, capacity)
                }
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 8) == 0 else {
                Darwin.close(fd)
                throw POSIXError(.EADDRINUSE)
            }
            listener = fd
            let acceptor = Thread { [self] in acceptLoop() }
            acceptor.stackSize = 1 << 18
            acceptor.start()
        }

        func stop() {
            lock.lock(); stopped = true; lock.unlock()
            Darwin.shutdown(listener, SHUT_RDWR)
            Darwin.close(listener)
            Darwin.unlink(path)
        }

        private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

        private func acceptLoop() {
            while !isStopped {
                var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, 200)
                if ready < 0, errno == EINTR || errno == EAGAIN { continue }
                guard ready >= 0 else { return }
                guard descriptor.revents & Int16(POLLIN) != 0, !isStopped else { continue }
                let client = Darwin.accept(listener, nil, nil)
                guard client >= 0 else { continue }
                // A CLI that has gone must not end the test process with SIGPIPE.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let worker = Thread { [self] in serve(client) }
                worker.stackSize = 1 << 18
                worker.start()
            }
        }

        private func serve(_ client: Int32) {
            defer { Darwin.close(client) }
            var loggedIn = false
            var pending = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(client, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return }
                pending.append(contentsOf: bytes[0..<count])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending.removeSubrange(...newline)
                    write(reply(to: line, loggedIn: &loggedIn), to: client)
                }
            }
        }

        private func reply(to line: String, loggedIn: inout Bool) -> String {
            lock.lock(); received.append(line); lock.unlock()
            let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            if case .password(let verify) = mode {
                if line == "auth" || line.hasPrefix("auth ") {
                    guard verify(String(line.dropFirst(5))) else { return "ERROR: Invalid password" }
                    loggedIn = true
                    return "OK: Authenticated"
                }
                guard loggedIn else {
                    guard let request else { return "ERROR: Authentication required — send auth <password> first" }
                    return json(["id": request["id"] ?? NSNull(), "ok": false, "error": [
                        "code": "auth_required", "message": "Authentication required. Send auth <password> first."]])
                }
                lock.lock(); served += 1; lock.unlock()
            }
            if let request {
                return json(["id": request["id"] ?? NSNull(), "ok": true, "result": [String: Any]()])
            }
            if line == "ping" { return "PONG" }
            return line.hasPrefix("auth") ? "OK: Authentication not required" : "OK"
        }

        private func json(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }

        private func write(_ text: String, to client: Int32) {
            let data = Array((text + "\n").utf8)
            var offset = 0
            while offset < data.count {
                let written = data[offset...].withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
                if written < 0, errno == EINTR { continue }
                if written <= 0 { return }
                offset += written
            }
        }
    }
}
