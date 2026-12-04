import XCTest
import Darwin

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class JournalSpoolTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("journal-spool-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private var layout: JournalStorageLayout { JournalStorageLayout(directory: directory) }
    /// A drain stops at its wall-clock window (two seconds by default), which a
    /// loaded host can spend before the first file. Only the files decide here.
    private let drainWindowMs: UInt64 = 10_000

    // Offline delivery and ambiguous acknowledgement repeat the exact original event ID.
    func testOfflineDraftDrainsOnceAndLostDeleteReturnsOriginalReceipt() throws {
        let spool = JournalTestData.spool(layout)
        let draft = JournalTestData.draft(.questionRequested)
        XCTAssertTrue(spool.write(draft))
        let store = try JournalStore(layout: layout, clock: { 1000 })
        var receipts: [JournalReceipt] = []
        let first = spool.drain(durationMs: drainWindowMs, now: 1000) { receipts.append(try store.append(draft: $0, context: JournalContext(eligible: true, historical: true)).receipt) }
        XCTAssertEqual(first.committed, 1)
        XCTAssertEqual(try store.current(owner: draft.owner!)?.confirmation, .unconfirmed)
        XCTAssertTrue(spool.write(draft)) // Models a crash after commit, before consumed file deletion.
        _ = spool.drain(durationMs: drainWindowMs, now: 1000) { receipts.append(try store.append(draft: $0, context: JournalContext(eligible: true, historical: true)).receipt) }
        XCTAssertEqual(receipts.map(\.sequence), [1, 1])
        XCTAssertTrue(receipts.count == 2 && receipts[1].replayed)
        XCTAssertEqual(spool.drain(durationMs: drainWindowMs, now: 1000) { _ in XCTFail("already drained") }.committed, 0)
    }

    // Audit truncated tail: never execute an incomplete JSON line.
    func testPartialTailIsDiscardedWithoutExecutingIt() throws {
        try layout.prepare()
        let draft = JournalTestData.draft(.questionRequested)
        let path = layout.spool.appendingPathComponent("\(getpid()).\(UUID().uuidString).ready")
        var data = try draft.canonicalData(); data.append(10); data.append(contentsOf: "{\"event_id\":".utf8)
        try data.write(to: path)
        var ids: [UUID] = []
        let counts = JournalSpool(layout: layout).drain(durationMs: drainWindowMs, now: 1000) { ids.append($0.eventID) }
        XCTAssertEqual(ids, [draft.eventID])
        XCTAssertEqual(counts.partial, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    // Unknown/stale attribution is retained diagnostically, never rebound to a live tab.
    func testUnattributedSpoolDoesNotCreateCurrentState() throws {
        let draft = JournalTestData.draft(.questionRequested)
        let spool = JournalTestData.spool(layout)
        XCTAssertTrue(spool.write(draft))
        let store = try JournalStore(layout: layout, clock: { 1000 })
        _ = spool.drain(durationMs: drainWindowMs, now: 1000) { _ = try store.append(draft: $0, context: JournalContext(eligible: false, historical: true)) }
        XCTAssertTrue(try store.baselines().isEmpty)
        XCTAssertEqual(try store.readPage(after: 0).first?.effect, .unattributed)
    }

    // The CLI's spool write is bounded: past its wall-clock budget it gives up
    // and leaves nothing behind, rather than holding the agent.
    func testAWriteOverItsBudgetGivesUpAndSpoolsNothing() throws {
        var spool = JournalSpool(layout: layout)
        spool.budgets.spoolWriteNanos = 0
        XCTAssertFalse(spool.write(JournalTestData.draft(.questionRequested)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: layout.spool.path).filter { !$0.hasPrefix(".") }, [])
    }

    func testSymlinkSpoolEntryIsNeverReadOrRemoved() throws {
        try layout.prepare()
        let outside = directory.appendingPathComponent("private-sentinel")
        try Data("PRIVATE-SENTINEL".utf8).write(to: outside)
        let link = layout.spool.appendingPathComponent("\(getpid()).\(UUID().uuidString).ready")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        _ = JournalSpool(layout: layout).drain(durationMs: drainWindowMs, now: 1000) { _ in XCTFail("symlink followed") }
        XCTAssertEqual(try String(contentsOf: outside), "PRIVATE-SENTINEL")
    }
}
