import AppKit
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// A terminal is drawn by whichever SwiftUI host holds its portal lease. These
/// cover the lease changing hands while SwiftUI rebuilds an area. The surfaces
/// are built without a native handle; nothing is launched.
@MainActor
final class TerminalPortalHostLeaseTests: XCTestCase {
    private func makeSurface() -> TerminalSurface {
        TerminalSurface(workspaceId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
                        configTemplate: nil, workingDirectory: nil)
    }

    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// An area collapsing: SwiftUI mounts the surviving terminal's new host,
    /// then a transient host that never reaches a window takes the lease. The
    /// survivor lands and lays out while the lease is held, so its claims are
    /// refused, and its geometry has settled by the time the transient host is
    /// dismantled. Unless the lease is offered again, the terminal stays drawn
    /// at its old frame until a workspace switch remounts it.
    func testDismantledHolderReoffersTheLeaseToTheSurvivingHost() async {
        let surface = makeSurface()
        defer { surface.teardownSurface() }
        let survivor = NSView(), transient = NSView()
        let survivorOrder = TerminalSurface.allocatePortalHostOrder()
        let transientOrder = TerminalSurface.allocatePortalHostOrder()
        var survivorInWindow = false
        var reclaims = 0
        func claimSurvivor() -> Bool {
            surface.claimPortalHost(
                hostId: ObjectIdentifier(survivor), order: survivorOrder,
                inWindow: survivorInWindow,
                bounds: survivorInWindow ? CGRect(x: 0, y: 0, width: 460, height: 757) : .zero,
                reason: "test"
            )
        }

        XCTAssertTrue(claimSurvivor())
        surface.registerPortalHostCandidate(survivor, order: survivorOrder) {
            reclaims += 1
            _ = claimSurvivor()
        }
        XCTAssertTrue(surface.claimPortalHost(hostId: ObjectIdentifier(transient), order: transientOrder,
                                              inWindow: false, bounds: .zero, reason: "test"))
        surface.registerPortalHostCandidate(transient, order: transientOrder) {
            XCTFail("A dismantled host is never offered the lease")
        }
        survivorInWindow = true
        XCTAssertFalse(claimSurvivor(), "Precondition: the survivor is refused while the transient host holds the lease")

        XCTAssertTrue(surface.releasePortalHostIfOwned(hostId: ObjectIdentifier(transient), order: transientOrder,
                                                       reason: "dismantle"))
        await nextMainTurn()

        XCTAssertEqual(reclaims, 1)
        XCTAssertEqual(surface.debugPortalHostLease().hostId, String(describing: ObjectIdentifier(survivor)),
                       "The surviving host takes the lease back with no further geometry change")
    }

    /// A replacement SwiftUI mounts in the same transaction claims through its
    /// own update first. The offer then finds the lease held and asks no older
    /// host, so the terminal never visits a stale host on its way.
    func testReleasedLeaseIsNotOfferedOverASuccessorThatClaimedIt() async {
        let surface = makeSurface()
        defer { surface.teardownSurface() }
        let bounds = CGRect(x: 0, y: 0, width: 460, height: 757)
        let older = NSView(), holder = NSView(), successor = NSView()
        let olderOrder = TerminalSurface.allocatePortalHostOrder()
        let holderOrder = TerminalSurface.allocatePortalHostOrder()
        let successorOrder = TerminalSurface.allocatePortalHostOrder()
        surface.registerPortalHostCandidate(older, order: olderOrder) {
            XCTFail("A held lease is not offered to an older host")
        }

        XCTAssertTrue(surface.claimPortalHost(hostId: ObjectIdentifier(holder), order: holderOrder,
                                              inWindow: true, bounds: bounds, reason: "test"))
        XCTAssertTrue(surface.releasePortalHostIfOwned(hostId: ObjectIdentifier(holder), order: holderOrder,
                                                       reason: "dismantle"))
        XCTAssertTrue(surface.claimPortalHost(hostId: ObjectIdentifier(successor), order: successorOrder,
                                              inWindow: false, bounds: .zero, reason: "test"))
        await nextMainTurn()

        XCTAssertEqual(surface.debugPortalHostLease().hostId, String(describing: ObjectIdentifier(successor)))
    }
}
