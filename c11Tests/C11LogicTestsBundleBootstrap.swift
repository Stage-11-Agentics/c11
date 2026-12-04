import Foundation
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// Initializes shared logic-test state before a fresh xctest worker runs its
/// first test. In particular, TerminalNotificationStore must capture the
/// hostless XCTest environment before workspace construction initializes
/// AppKit, or its lazy notification-center lookup can target Xcode's agent
/// bundle and abort the worker.
@MainActor
@objc(C11LogicTestsBundleBootstrap)
final class C11LogicTestsBundleBootstrap: NSObject {
    override init() {
        super.init()
        _ = TerminalNotificationStore.shared
        // C11H-377: a linked machine's show URL is judged by what its name
        // resolves to. Logic tests never touch real DNS: every name answers a
        // documentation address unless a test sets its own lookup.
        ShowHostResolver.lookup = { _ in ["203.0.113.10"] }
        // c11 ignores SIGPIPE from launch (Ghostty's global init) and so does
        // its CLI; this hostless runner did not. A fake server answering a
        // client that already exited then killed the whole worker, and XCTest
        // blamed whichever test was running ("crashed with signal pipe").
        // Ignored here as in the app, the write fails with EPIPE instead.
        signal(SIGPIPE, SIG_IGN)
    }
}

final class C11LogicTestsBundleBootstrapTests: XCTestCase {
    /// A reply written after its peer closed fails with EPIPE and the worker
    /// lives on, as in the app. Without the bootstrap's SIGPIPE setting this
    /// write ends the process.
    func testAWriteToAClosedPeerFailsInsteadOfEndingTheWorker() {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { close(ends[1]) }
        close(ends[0])
        let byte: [UInt8] = [0x0A]
        let written = byte.withUnsafeBytes { write(ends[1], $0.baseAddress, 1) }
        let error = errno
        XCTAssertEqual(written, -1)
        XCTAssertEqual(error, EPIPE)
    }
}
