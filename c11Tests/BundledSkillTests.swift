import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class BundledSkillTests: XCTestCase {
    /// Exercise the actual copied CLI + bundled resources in the existing
    /// c11-logic CI gate. This never launches the app or connects to its socket.
    func testBuiltCLIPrintsOfflineGuide() throws {
        let products = Bundle(for: BundledSkillTests.self).bundleURL.deletingLastPathComponent()
        let appName: String
        #if DEBUG
        appName = "c11 DEV.app"
        #else
        appName = "c11.app"
        #endif
        let cli = products.appendingPathComponent(appName + "/Contents/Resources/bin/c11")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cli.path), "Missing built CLI at \(cli.path)")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tests_v2/test_guide_and_features.py")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--offline"]
        var environment = ProcessInfo.processInfo.environment
        environment["C11_CLI"] = cli.path
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    /// C11H-50: the built CLI's `--version`, `version` and `hc-diagnostics` show the version
    /// line. The script answers hc-diagnostics from a disposable socket; no app is launched.
    func testBuiltCLIPrintsC11VersionLine() throws {
        let products = Bundle(for: BundledSkillTests.self).bundleURL.deletingLastPathComponent()
        let appName: String
        #if DEBUG
        appName = "c11 DEV.app"
        #else
        appName = "c11.app"
        #endif
        let cli = products.appendingPathComponent(appName + "/Contents/Resources/bin/c11")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cli.path), "Missing built CLI at \(cli.path)")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tests_v2/test_c11_version_line.py")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "--offline"]
        var environment = ProcessInfo.processInfo.environment
        environment["C11_CLI"] = cli.path
        // c11's build and version, from this test bundle's own generated Info.plist: the same
        // CURRENT_PROJECT_VERSION and MARKETING_VERSION the app is built with, expanded apart
        // from the app's Info.plist, so a wrong base in the app's CFBundleVersion is caught.
        let testInfo = Bundle(for: BundledSkillTests.self).infoDictionary ?? [:]
        environment["C11_EXPECTED_BUILD"] = testInfo["CFBundleVersion"] as? String ?? ""
        environment["C11_EXPECTED_VERSION"] = testInfo["CFBundleShortVersionString"] as? String ?? ""
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    func testBundlePagesAndTraversal() throws {
        try withFixture { root in
            let skill = "---\nname: c11\nversion: 7\n---\n# Fixture skill\n"
            try skill.write(to: root.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            let references = root.appendingPathComponent("references")
            try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
            try "Fixture API\n".write(to: references.appendingPathComponent("api.md"), atomically: true, encoding: .utf8)
            let loader = BundledSkill(root: root)
            XCTAssertEqual(try loader.load().body, skill)
            XCTAssertEqual(try loader.load().version, "7")
            XCTAssertEqual(try loader.load(page: "api").body, "Fixture API\n")
            for page in ["../SKILL", "references/api", "..", "", "missing"] {
                XCTAssertThrowsError(try loader.load(page: page))
            }
        }
    }

    func testMissingSkillIsAnError() throws {
        try withFixture { root in
            XCTAssertThrowsError(try BundledSkill(root: root).load())
        }
    }

    func testIdentityUsesInjectedBundleMetadata() {
        let info: [String: Any] = [
            "C11Commit": "ABCDEF0123456789",
            "CFBundleShortVersionString": "1.2",
            "CFBundleVersion": "42",
        ]
        let identity = C11BuildIdentity(info: info)
        XCTAssertEqual(identity.commit, "abcdef0123456789")
        XCTAssertEqual(identity.shortVersion, "1.2")
        XCTAssertEqual(identity.build, "42")
        XCTAssertNil(C11BuildIdentity(info: [:]).commit)
        XCTAssertEqual(C11BuildIdentity(info: ["CMUXCommit": "abcdef012"]).commit, "abcdef012")
        XCTAssertEqual(C11BuildIdentity(info: ["C11Commit": "abcdef012", "CMUXCommit": "111111111"]).commit, "abcdef012")
    }

    func testVersionLineIsC11VersionElseThePlainVersion() {
        let full = C11BuildIdentity(info: [
            "CFBundleShortVersionString": "1.7.6", "C11Version": "1.7.6-h3",
            "CFBundleVersion": "142", "C11Commit": "abcdef012",
        ])
        XCTAssertEqual(full.versionLine, "1.7.6-h3")
        XCTAssertEqual(full.shortVersion, "1.7.6")
        XCTAssertEqual(full.summary, "c11 1.7.6-h3 (142) [abcdef012]")
        XCTAssertEqual(full.payload["version_line"] as? String, "1.7.6-h3")
        XCTAssertEqual(full.payload["short_version"] as? String, "1.7.6")

        let plain = C11BuildIdentity(info: ["CFBundleShortVersionString": "1.6.0"])
        XCTAssertEqual(plain.versionLine, "1.6.0")
        XCTAssertEqual(plain.summary, "c11 1.6.0")

        let unexpanded = C11BuildIdentity(info: [
            "CFBundleShortVersionString": "1.6.0", "C11Version": "$(MARKETING_VERSION)-h3",
        ])
        XCTAssertEqual(unexpanded.versionLine, "1.6.0")
        XCTAssertNil(C11BuildIdentity.c11VersionLine(info: ["C11Version": "  "]))
        XCTAssertNil(C11BuildIdentity(info: [:]).versionLine)
        XCTAssertEqual(C11BuildIdentity(info: [:]).summary, "c11 version unknown")
    }

    func testCommitResolverUsesC11BundleStampBeforeLegacyAndEnvironment() {
        let info: [String: Any] = ["C11Commit": "ABCDEF012", "CMUXCommit": "111111111"]
        let environment = ["C11_COMMIT": "222222222", "CMUX_COMMIT": "333333333"]

        XCTAssertEqual(C11BuildIdentity.resolveCommit(info: info, environment: environment), "abcdef012")
        XCTAssertEqual(C11BuildIdentity.resolveCommit(info: ["CMUXCommit": "111111111"], environment: environment), "111111111")
        XCTAssertEqual(C11BuildIdentity.resolveCommit(info: [:], environment: environment), "222222222")
        XCTAssertEqual(C11BuildIdentity.resolveCommit(info: [:], environment: ["CMUX_COMMIT": "333333333"]), "333333333")
    }

    func testCommitResolverSkipsEmptyValuesAndReturnsNilWhenNoCommitExists() {
        XCTAssertEqual(
            C11BuildIdentity.resolveCommit(
                info: ["C11Commit": "", "CMUXCommit": "444444444"],
                environment: ["C11_COMMIT": "555555555", "CMUX_COMMIT": "666666666"]
            ),
            "444444444"
        )
        XCTAssertEqual(
            C11BuildIdentity.resolveCommit(
                info: ["C11Commit": "  ", "CMUXCommit": ""],
                environment: ["C11_COMMIT": "", "CMUX_COMMIT": "777777777"]
            ),
            "777777777"
        )
        XCTAssertNil(C11BuildIdentity.resolveCommit(info: ["C11Commit": "", "CMUXCommit": ""], environment: [:]))
    }

    func testCommitComparisonUsesBothStamps() {
        XCTAssertEqual(C11BuildIdentity.commitsMatch("ABCDEF012", "abcdef0123456789"), true)
        XCTAssertEqual(C11BuildIdentity.commitsMatch("abcdef012", "111111111"), false)
        XCTAssertNil(C11BuildIdentity.commitsMatch(nil, "abcdef012"))
        XCTAssertNil(C11BuildIdentity.commitsMatch("unknown", "abcdef012"))
    }

    func testSymlinkedCLIUsesItsContainingAppOnly() throws {
        try withFixture { root in
            let bundle = root.appendingPathComponent("Fixture.app")
            let bin = bundle.appendingPathComponent("Contents/Resources/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let executable = bin.appendingPathComponent("c11")
            try Data().write(to: executable)
            let link = root.appendingPathComponent("c11")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
            XCTAssertEqual(BundledSkill.containingBundle(executableURL: link), bundle.resolvingSymlinksInPath())
            XCTAssertNil(BundledSkill.containingBundle(executableURL: root.appendingPathComponent("standalone")))
        }
    }
}

/// Its own class, so the parallel logic suite runs it beside the others.
final class BundledActivityAnalysisTests: XCTestCase {
    /// `c11 usage` and `c11 report`, by the CLI in the built app. PR checks on Linux have no
    /// built CLI, so this is where a PR meets tests/test_cli_activity_analysis.py (C11-769).
    func testBuiltCLIPassesItsActivityAnalysisScript() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        #if DEBUG
        let appName = "c11 DEV.app"
        #else
        let appName = "c11.app"
        #endif
        let bin = products.appendingPathComponent(appName + "/Contents/Resources/bin")
        let cli = bin.appendingPathComponent("c11")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cli.path), "Missing built CLI at \(cli.path)")
        // The script stages its own reader; an installed c11 finds the one shipped beside it.
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: bin.appendingPathComponent("dsh-usage.mjs").path),
                      "The app must ship dsh-usage.mjs beside its CLI")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tests/test_cli_activity_analysis.py")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["C11_CLI_BIN": cli.path]) { $1 }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }
}
