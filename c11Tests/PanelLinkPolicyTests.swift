import XCTest
import CoreGraphics
import AppKit
import WebKit

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class PanelLinkPolicyTests: XCTestCase {
    private let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!

    @MainActor
    func testExternalGetURLConsumesC11BeforeSceneFallback() {
        let inputs = ["c11://panel/\(id)", " C11://workspace/\(id) ", "c11:invalid",
                      "c11://%", "c11://panel/\(id)?run=x", "c11:" + String(repeating: "x", count: 10_000),
                      "c11h://panel/\(id)", " C11H://workspace/\(id) ", "c11h:invalid", // c11-2.0:keep (hidden alias)
                      "c11h:" + String(repeating: "x", count: 10_000)] // c11-2.0:keep (hidden alias)
        var consumed: [String] = []
        var forwarded: [URL] = []
        for input in inputs {
            AppDelegate.routeExternalGetURL(input, panelLink: { consumed.append($0) }, otherURL: { forwarded.append($0) })
        }
        XCTAssertEqual(consumed, inputs)
        XCTAssertTrue(forwarded.isEmpty)
        // An oversized whitespace prefix cannot hide c11 from classification
        // and reach the scene fallback.
        AppDelegate.routeExternalGetURL(String(repeating: " ", count: 1000) + "c11:invalid",
            panelLink: { consumed.append($0) }, otherURL: { forwarded.append($0) })
        XCTAssertTrue(forwarded.isEmpty)
    }

    @MainActor
    func testExternalGetURLPreservesOtherURLRouteAndDropsMissingPayload() throws {
        let inputs = ["http://localhost:1234/a", "https://example.com/c11:notes", "file:///tmp/example",
                      "https://example.com/" + String(repeating: "x", count: 2000)]
        var forwarded: [URL] = []
        for input in inputs {
            AppDelegate.routeExternalGetURL(input, panelLink: { XCTFail("Unexpected c11 consumption: \($0)") },
                otherURL: { forwarded.append($0) })
        }
        XCTAssertEqual(forwarded, try inputs.map { try XCTUnwrap(URL(string: $0)) })
        let missing: [String?] = [nil, "", String(repeating: " ", count: 1000)]
        for input in missing {
            AppDelegate.routeExternalGetURL(input, panelLink: { _ in XCTFail("Missing payload cannot navigate") },
                otherURL: { _ in XCTFail("Missing payload cannot create a scene") })
        }
    }

    /// C11H-51: both browser delegate guards (main-frame navigation and popups)
    /// cancel through this one check, and the external opener refuses both
    /// panel-link schemes, so scripted c11h:// navigation never leaves the app. // c11-2.0:keep (hidden alias)
    func testBrowserGuardsCancelPanelLinksAndNeverOpenThemExternally() {
        for href in ["c11h://panel/\(id)", "C11H://workspace/\(id)", "c11h:invalid", "c11h://panel/\(id)?run=x", // c11-2.0:keep (hidden alias)
                     "c11://panel/\(id)", "c11:notes"] {
            let url = URL(string: href)!
            XCTAssertTrue(browserCancelsPanelLinkNavigation(url), href)
            XCTAssertFalse(browserShouldOpenURLExternally(url), href)
        }
        for href in ["https://example.com/c11h:x", "discord://channels/1", "c11hx://panel/\(id)", "c110://panel/\(id)"] { // c11-2.0:keep (hidden alias)
            XCTAssertFalse(browserCancelsPanelLinkNavigation(URL(string: href)!), href)
        }
        XCTAssertFalse(browserCancelsPanelLinkNavigation(nil))
        XCTAssertTrue(browserShouldOpenURLExternally(URL(string: "discord://channels/1")!))
    }

    func testTerminalConsumesEveryInternalSchemeBeforeExternalResolution() {
        for link in ["c11://panel/\(id)", "C11:panel/\(id)", "c11:notes", "c11://%", "c11://panel/not-a-uuid", " c11://workspace/\(id) ",
                     "c11h://panel/\(id)", "C11H:panel/\(id)", "c11h:notes", "c11h://panel/not-a-uuid"] { // c11-2.0:keep (hidden alias)
            XCTAssertTrue(PanelLinkTarget.usesScheme(link), link)
            XCTAssertNil(resolveTerminalOpenURLTarget(link), link)
        }
        XCTAssertFalse(PanelLinkTarget.usesScheme("https://example.com/c11:notes"))
        XCTAssertFalse(PanelLinkTarget.usesScheme("c110://panel/\(id)"))
        XCTAssertFalse(PanelLinkTarget.usesScheme("c11hx://panel/\(id)"))
        XCTAssertEqual(resolveTerminalOpenURLTarget("mailto:test@example.com"), .external(URL(string: "mailto:test@example.com")!))
        XCTAssertEqual(resolveTerminalOpenURLTarget("https://example.com"), .embeddedBrowser(URL(string: "https://example.com")!))
    }

    func testTerminalRequiresNativeCommandClickAndNeverSocketAuthority() {
        let valid = TerminalPanelLinkPolicy(isNativeClick: true, isSocketCommand: false, isKeyWindow: true, isVisible: true)
        XCTAssertNil(valid.refusalReason)
        var value = valid
        value.isNativeClick = false
        XCTAssertEqual(value.refusalReason, "missing_native_input")
        value = valid
        value.isSocketCommand = true
        XCTAssertEqual(value.refusalReason, "socket_command")
        value = valid
        value.isKeyWindow = false
        XCTAssertEqual(value.refusalReason, "window_not_key")
        value = valid
        value.isVisible = false
        XCTAssertEqual(value.refusalReason, "view_hidden")
    }

    // C11H-325: a program holding the mouse (Claude Code fullscreen) hides
    // links from Ghostty, so c11 takes a plain or Cmd click on its own links.
    func testCapturedClickOnAC11LinkIsTakenFromTheProgram() {
        let origin = CGPoint(x: 40, y: 12)
        for href in ["c11://panel/\(id)", "c11h://workspace/\(id)"] { // c11-2.0:keep (hidden alias)
            for modifiers: NSEvent.ModifierFlags in [[], .command, .capsLock, [.command, .capsLock]] {
                for startsClickSequence in [true, false] {
                    let press = PanelLinkPress.begin(modifiers: modifiers, startsClickSequence: startsClickSequence, at: origin,
                                                     mouseCaptured: { true }, hrefAtPointer: { href }, plainClickFollows: { true })
                    XCTAssertEqual(press, .held(CapturedPanelLinkClick(href: href, origin: origin)),
                                   "\(href) \(modifiers) \(startsClickSequence)")
                }
            }
        }
        // A malformed c11 target is still ours, so it reaches the invalid
        // notice instead of the program.
        let malformed = "c11:" + String(repeating: "x", count: 508)
        XCTAssertEqual(PanelLinkPress.begin(modifiers: [], startsClickSequence: true, at: origin,
                                            mouseCaptured: { true }, hrefAtPointer: { malformed }, plainClickFollows: { true }),
                       .held(CapturedPanelLinkClick(href: malformed, origin: origin)))
    }

    func testCapturedClickLeavesEveryOtherClickToTheProgram() {
        let link = "c11://panel/\(id)"
        var reads = 0
        // Shift is Ghostty's grab release; Option and Control chords are the
        // program's. Neither the capture nor the cell is read.
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control, [.command, .shift],
                                                 [.command, .option], [.command, .control]] {
            XCTAssertNil(PanelLinkPress.begin(
                modifiers: modifiers, startsClickSequence: true, at: .zero,
                mouseCaptured: { reads += 1; return true }, hrefAtPointer: { reads += 1; return link }, plainClickFollows: { true }),
                "\(modifiers)")
        }
        XCTAssertEqual(reads, 0)
        // Another scheme, a bare cell or a lookalike scheme stays the program's.
        for href in ["https://example.com", "file:///tmp/x", "c110://panel/\(id)", "", nil] as [String?] {
            XCTAssertNil(PanelLinkPress.begin(modifiers: [], startsClickSequence: true, at: .zero,
                                              mouseCaptured: { true }, hrefAtPointer: { href }, plainClickFollows: { true }),
                         "\(String(describing: href))")
        }
    }

    // C11H-427: with the mouse uncaptured (a plain shell), Ghostty opens an
    // OSC 8 link only on Cmd-click, so c11 holds a plain click that starts a
    // click sequence on its own links, as it does under capture.
    func testUncapturedPlainClickOnAC11LinkIsHeld() {
        let origin = CGPoint(x: 40, y: 12)
        let malformed = "c11:" + String(repeating: "x", count: 508)
        for href in ["c11://panel/\(id)", "c11h://workspace/\(id)", malformed] { // c11-2.0:keep (hidden alias)
            for modifiers: NSEvent.ModifierFlags in [[], .capsLock, .function] {
                let press = PanelLinkPress.begin(modifiers: modifiers, startsClickSequence: true, at: origin,
                                                 mouseCaptured: { false }, hrefAtPointer: { href }, plainClickFollows: { true })
                XCTAssertEqual(press, .heldPlain(CapturedPanelLinkClick(href: href, origin: origin)),
                               "\(href) \(modifiers)")
            }
        }
    }

    func testUncapturedClickLeavesEveryOtherClickToGhostty() {
        let link = "c11://panel/\(id)"
        var cellReads = 0
        var captureReads = 0
        // Cmd stays Ghostty's own link rule: the capture is read (a captured
        // Cmd-click would be held), the cell never is.
        XCTAssertNil(PanelLinkPress.begin(modifiers: .command, startsClickSequence: true, at: .zero,
                                          mouseCaptured: { captureReads += 1; return false },
                                          hrefAtPointer: { cellReads += 1; return link }, plainClickFollows: { true }))
        XCTAssertEqual(captureReads, 1)
        XCTAssertEqual(cellReads, 0)
        // Shift extends a selection; Option and Control are Ghostty's.
        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control, [.shift, .capsLock]] {
            XCTAssertNil(PanelLinkPress.begin(modifiers: modifiers, startsClickSequence: true, at: .zero,
                                              mouseCaptured: { captureReads += 1; return false },
                                              hrefAtPointer: { cellReads += 1; return link }, plainClickFollows: { true }),
                         "\(modifiers)")
        }
        // A press that continues Ghostty's click sequence (the second or
        // third press of a double or triple click) selects.
        XCTAssertNil(PanelLinkPress.begin(modifiers: [], startsClickSequence: false, at: .zero,
                                          mouseCaptured: { false },
                                          hrefAtPointer: { cellReads += 1; return link }, plainClickFollows: { true }))
        XCTAssertEqual(cellReads, 0)
        XCTAssertEqual(captureReads, 1, "Shift, Option and Control never read the capture")
        // https and every other scheme keep Cmd-click; bare text has no target.
        for href in ["https://example.com", "http://c11.app", "file:///tmp/x", "c110://panel/\(id)", "", nil] as [String?] {
            XCTAssertNil(PanelLinkPress.begin(modifiers: [], startsClickSequence: true, at: .zero,
                                              mouseCaptured: { false }, hrefAtPointer: { href }, plainClickFollows: { true }),
                         "\(String(describing: href))")
        }
    }

    // C11-727: in a terminal on another machine, a plain click on a c11 link
    // is a click on text, captured or not, and a Cmd-click still follows it.
    // Where the terminal runs is asked only for a plain press on a c11 link.
    func testOnlyCmdClickFollowsAC11LinkPrintedOnAnotherMachine() {
        let origin = CGPoint(x: 40, y: 12)
        let link = "c11://panel/\(id)"
        var asked = 0
        let elsewhere: () -> Bool = { asked += 1; return false }
        func press(_ modifiers: NSEvent.ModifierFlags, captured: Bool, href: String? = link,
                   follows: @escaping () -> Bool) -> PanelLinkPress? {
            PanelLinkPress.begin(modifiers: modifiers, startsClickSequence: true, at: origin,
                                 mouseCaptured: { captured }, hrefAtPointer: { href }, plainClickFollows: follows)
        }
        for modifiers: NSEvent.ModifierFlags in [[], .capsLock] {
            for captured in [false, true] {
                XCTAssertNil(press(modifiers, captured: captured, follows: elsewhere),
                             "a plain click followed a link from another machine (\(modifiers), captured \(captured))")
            }
        }
        XCTAssertEqual(asked, 4)
        // A Cmd-click under capture is held and navigates when released on its link.
        let held = press(.command, captured: true, follows: elsewhere)
        XCTAssertEqual(held, .held(CapturedPanelLinkClick(href: link, origin: origin)))
        if case .held(let click) = held {
            XCTAssertEqual(click.finish(hrefAtPointer: { link }), link)
        }
        // Without capture a Cmd-click is Ghostty's own link path, which follows
        // a native click as before.
        XCTAssertNil(press(.command, captured: false, follows: elsewhere))
        XCTAssertNil(TerminalPanelLinkPolicy(isNativeClick: true, isSocketCommand: false,
                                             isKeyWindow: true, isVisible: true).refusalReason)
        // Text and other links never ask.
        XCTAssertNil(press([], captured: false, href: "https://example.com", follows: elsewhere))
        XCTAssertNil(press([], captured: false, href: nil, follows: elsewhere))
        XCTAssertEqual(asked, 4, "a Cmd-click, text or an https link asked where the terminal runs")
        // On this Mac a plain click is held as before.
        XCTAssertEqual(press([], captured: false, follows: { true }),
                       .heldPlain(CapturedPanelLinkClick(href: link, origin: origin)))
        XCTAssertEqual(press([], captured: true, follows: { true }),
                       .held(CapturedPanelLinkClick(href: link, origin: origin)))
    }

    // C11H-427: the wait, and what counts as a double click, follow Ghostty's
    // own click-repeat-interval, not AppKit's.
    func testClickSequenceFollowsGhosttysRepeatInterval() {
        XCTAssertEqual(TerminalClickSequence.repeatInterval(configuredMilliseconds: 1000, systemInterval: 0.5), 1.0)
        XCTAssertEqual(TerminalClickSequence.repeatInterval(configuredMilliseconds: 200, systemInterval: 0.5), 0.2)
        XCTAssertEqual(TerminalClickSequence.repeatInterval(configuredMilliseconds: 0, systemInterval: 0.5), 0.5,
                       "unset resolves to the system interval, as Ghostty does")
        XCTAssertEqual(TerminalClickSequence.repeatInterval(configuredMilliseconds: nil, systemInterval: 0.42), 0.42)

        let here = CGPoint(x: 100, y: 100)
        var slow = TerminalClickSequence()
        XCTAssertTrue(slow.press(at: 10.0, point: here, interval: 1.0, cellWidth: 8))
        XCTAssertFalse(slow.press(at: 10.7, point: here, interval: 1.0, cellWidth: 8),
                       "a 700 ms second press is Ghostty's double click at 1000 ms")
        XCTAssertFalse(slow.press(at: 11.4, point: here, interval: 1.0, cellWidth: 8), "and a triple")
        XCTAssertTrue(slow.press(at: 12.5, point: here, interval: 1.0, cellWidth: 8))

        var quick = TerminalClickSequence()
        XCTAssertTrue(quick.press(at: 20.0, point: here, interval: 0.2, cellWidth: 8))
        XCTAssertTrue(quick.press(at: 20.3, point: here, interval: 0.2, cellWidth: 8),
                      "past a 200 ms interval Ghostty counts a new click")

        // A fourth press within the interval wraps to a new click, as Ghostty's does.
        var run = TerminalClickSequence()
        XCTAssertEqual((0..<4).map { run.press(at: 30 + Double($0) * 0.1, point: here, interval: 0.5, cellWidth: 8) },
                       [true, false, false, true])
    }

    // C11H-427: Ghostty restarts its count for a press more than one cell
    // from the previous one, so a quick click elsewhere and then on a link
    // makes the link click a single click.
    func testClickSequenceRestartsMoreThanACellAway() {
        var sequence = TerminalClickSequence()
        XCTAssertTrue(sequence.press(at: 1.0, point: CGPoint(x: 100, y: 100), interval: 1.0, cellWidth: 8))
        XCTAssertTrue(sequence.press(at: 1.3, point: CGPoint(x: 100, y: 140), interval: 1.0, cellWidth: 8),
                      "a press five rows down is a new click")
        XCTAssertFalse(sequence.press(at: 1.5, point: CGPoint(x: 105, y: 146), interval: 1.0, cellWidth: 8),
                       "within one cell (7.8 pt) it continues")
        XCTAssertEqual(sequence.countAfterPress(at: 1.6, point: CGPoint(x: 114, y: 146), interval: 1.0, cellWidth: 8), 1,
                       "nine points across an 8 pt cell restarts")
    }

    // C11H-427: c11 can't see how Ghostty counts a Shift press (selection
    // extension, mouse-shift-capture, a program's XTSHIFTESCAPE) or a press
    // while the mouse is captured (mouse-reporting). It fails safe: the next
    // press within that press's window is never held; outside it, it is.
    func testShiftPressMakesTheNextPressInItsWindowGoToGhostty() {
        let link = CGPoint(x: 120, y: 60)
        // The mirror reads no selection and no shift-capture setting, so one
        // rule covers Shift with a selection, without one, and with Shift
        // capture on.
        for shiftAt in [2.5, 0.5] {
            var sequence = TerminalClickSequence()
            XCTAssertTrue(sequence.press(at: 0, point: CGPoint(x: 40, y: 12), interval: 1.0, cellWidth: 8))
            XCTAssertFalse(sequence.press(at: shiftAt, point: link, interval: 1.0, cellWidth: 8, shift: true))
            XCTAssertTrue(sequence.isUncertain)
            XCTAssertEqual(sequence.lastPress?.time, shiftAt)
            XCTAssertFalse(sequence.press(at: shiftAt + 0.3, point: link, interval: 1.0, cellWidth: 8),
                           "a plain press on the link within the window is not held")
            XCTAssertTrue(sequence.isUncertain, "and the press after it is in its window too")
            XCTAssertEqual(sequence.lastPress?.time, shiftAt + 0.3)
            XCTAssertTrue(sequence.press(at: shiftAt + 1.5, point: link, interval: 1.0, cellWidth: 8),
                          "outside the window the mirror starts fresh")
            XCTAssertFalse(sequence.isUncertain)
            XCTAssertEqual(sequence.count, 1)
        }
        // A press more than a cell away is outside the window as well.
        var away = TerminalClickSequence()
        XCTAssertFalse(away.press(at: 1.0, point: link, interval: 1.0, cellWidth: 8, shift: true))
        XCTAssertTrue(away.press(at: 1.2, point: CGPoint(x: 120, y: 80), interval: 1.0, cellWidth: 8))
        XCTAssertEqual(away.count, 1)

        // The v4 review's gesture: drag-select, wait, Shift-extend onto the
        // link, then a triple click there. None of the three presses is held,
        // so Ghostty selects the line.
        var gesture = TerminalClickSequence()
        XCTAssertTrue(gesture.press(at: 1.0, point: CGPoint(x: 40, y: 12), interval: 1.0, cellWidth: 8))
        XCTAssertFalse(gesture.press(at: 2.5, point: link, interval: 1.0, cellWidth: 8, shift: true))
        XCTAssertEqual([2.8, 2.95, 3.1].map { gesture.press(at: $0, point: link, interval: 1.0, cellWidth: 8) },
                       [false, false, false])
    }

    func testCapturedPressMakesTheNextUncapturedPressInItsWindowGoToGhostty() {
        let here = CGPoint(x: 40, y: 12)
        var sequence = TerminalClickSequence()
        XCTAssertFalse(sequence.press(at: 1.0, point: here, interval: 1.0, cellWidth: 8, mouseCaptured: true))
        XCTAssertTrue(sequence.isUncertain)
        XCTAssertEqual(sequence.lastPress?.time, 1.0)
        XCTAssertFalse(sequence.press(at: 1.4, point: here, interval: 1.0, cellWidth: 8),
                       "capture just ended: the next press in the window goes to Ghostty")
        XCTAssertTrue(sequence.press(at: 2.6, point: here, interval: 1.0, cellWidth: 8),
                      "outside the window it starts a click")
        XCTAssertEqual(sequence.count, 1)
        XCTAssertFalse(sequence.isUncertain)
    }

    // C11H-427: a press while a held plain click waits replays that click to
    // Ghostty only when the press continues its sequence and no key came after
    // its release; otherwise Ghostty never sees it.
    func testHeldClickIsReplayedOnlyIntoItsOwnSequence() {
        XCTAssertTrue(TerminalClickSequence.replaysHeldClick(keyAfterRelease: false, pressContinuesIt: true))
        XCTAssertFalse(TerminalClickSequence.replaysHeldClick(keyAfterRelease: true, pressContinuesIt: true),
                       "a key typed after the release: replaying would move the shell's cursor after it")
        XCTAssertFalse(TerminalClickSequence.replaysHeldClick(keyAfterRelease: false, pressContinuesIt: false))

        // Held 1.2 s, released, then a Shift-click on the same cell 0.3 s
        // later, at 1000 ms: 1.5 s after the held press it continues nothing,
        // so the held click is dropped and the Shift-click stays a single click.
        var sequence = TerminalClickSequence()
        let link = CGPoint(x: 40, y: 12)
        XCTAssertTrue(sequence.press(at: 5.0, point: link, interval: 1.0, cellWidth: 8))
        XCTAssertEqual(sequence.countAfterPress(at: 6.5, point: link, interval: 1.0, cellWidth: 8), 1)
        XCTAssertFalse(TerminalClickSequence.replaysHeldClick(
            keyAfterRelease: false,
            pressContinuesIt: sequence.countAfterPress(at: 6.5, point: link, interval: 1.0, cellWidth: 8) > 1))
    }

    // C11H-427: an open that waited out the interval runs only if it is still
    // the operator's latest intent.
    func testPendingOpenStandsDownForANewerKeyOrFocusElsewhere() {
        let released = Date(timeIntervalSinceReferenceDate: 1000)
        let intent = PendingPanelLinkOpenIntent(releasedAt: released)
        XCTAssertTrue(intent.isCurrent(viewIsFirstResponder: true, lastKeyAt: nil))
        XCTAssertTrue(intent.isCurrent(viewIsFirstResponder: true, lastKeyAt: released.addingTimeInterval(-5)),
                      "typing before the click doesn't cancel it")
        XCTAssertFalse(intent.isCurrent(viewIsFirstResponder: true, lastKeyAt: released.addingTimeInterval(0.01)),
                       "a key after the release cancels it")
        XCTAssertFalse(intent.isCurrent(viewIsFirstResponder: false, lastKeyAt: nil),
                       "focus elsewhere cancels it")
    }

    func testHeldPressBecomesTheProgramsDragPastTheThreshold() {
        let click = CapturedPanelLinkClick(href: "c11://panel/\(id)", origin: CGPoint(x: 100, y: 100))
        for point in [CGPoint(x: 100, y: 100), CGPoint(x: 101, y: 101), CGPoint(x: 102, y: 100), CGPoint(x: 100, y: 97.5)] {
            XCTAssertFalse(click.becomesDrag(at: point), "a click's jitter stays a click: \(point)")
        }
        for point in [CGPoint(x: 103, y: 100), CGPoint(x: 100, y: 96), CGPoint(x: 160, y: 140)] {
            XCTAssertTrue(click.becomesDrag(at: point), "a drag goes to the program: \(point)")
        }
    }

    func testCapturedClickNavigatesOnlyWhenReleasedOnItsLink() {
        let link = "c11://panel/\(id)"
        let click = CapturedPanelLinkClick(href: link, origin: .zero)
        XCTAssertEqual(click.finish(hrefAtPointer: { link }), link)
        XCTAssertNil(click.finish(hrefAtPointer: { nil }), "released off any link")
        XCTAssertNil(click.finish(hrefAtPointer: { "c11://workspace/\(self.id)" }), "released on another link")
        XCTAssertNil(click.finish(hrefAtPointer: { "https://example.com" }))
    }

    func testCapturedPreviewNeedsCommandAlone() {
        XCTAssertTrue(CapturedPanelLinkClick.previewsWith(.command))
        XCTAssertTrue(CapturedPanelLinkClick.previewsWith([.command, .capsLock]))
        for modifiers: NSEvent.ModifierFlags in [[], .shift, [.command, .shift], [.command, .option], [.command, .control]] {
            XCTAssertFalse(CapturedPanelLinkClick.previewsWith(modifiers), "\(modifiers)")
        }
    }

    func testCapturedHoverSkipsWorkOnlyForTheSameTargetAndPreviewState() {
        let link = Array("c11://panel/\(id)".utf8)
        let shown = CapturedPanelLinkHover(target: link, shown: true)
        link.withUnsafeBytes { bytes in
            XCTAssertTrue(shown.covers(bytes, previewShowing: true), "a move within the same link does nothing")
            XCTAssertFalse(shown.covers(bytes, previewShowing: false),
                           "a preview cleared some other way is shown again on the same link")
        }
        Array("c11://workspace/\(id)".utf8).withUnsafeBytes { other in
            XCTAssertFalse(shown.covers(other, previewShowing: true), "another link is read")
        }
        [UInt8]().withUnsafeBytes { none in
            XCTAssertFalse(shown.covers(none, previewShowing: true), "leaving the link clears the preview")
            XCTAssertTrue(CapturedPanelLinkHover(target: [], shown: false).covers(none, previewShowing: false),
                          "moves over cells with no link do nothing")
        }
        let https = Array("https://example.com".utf8)
        https.withUnsafeBytes { bytes in
            XCTAssertTrue(CapturedPanelLinkHover(target: https, shown: false).covers(bytes, previewShowing: false),
                          "an https link is not decoded again on every move")
        }
    }

    func testTerminalRefusalNoticeNeverCallsALiveTargetUnavailable() {
        // C11-533 #2: a click that only reached a non-key window or a hidden
        // view says nothing about the target, so it shows no notice.
        let base = TerminalPanelLinkPolicy(isNativeClick: true, isSocketCommand: false, isKeyWindow: true, isVisible: true)
        var notKey = base
        notKey.isKeyWindow = false
        var hidden = base
        hidden.isVisible = false
        for policy in [notKey, hidden] {
            XCTAssertNil(PanelLinkNotice.forTerminalRefusal(policy.refusalReason ?? ""))
        }
        var plainClick = base
        plainClick.isNativeClick = false
        XCTAssertEqual(PanelLinkNotice.forTerminalRefusal(plainClick.refusalReason ?? ""), .terminalActivation)
        var socket = base
        socket.isSocketCommand = true
        XCTAssertEqual(PanelLinkNotice.forTerminalRefusal(socket.refusalReason ?? ""), .terminalActivation)
    }

    func testExactUUIDLinksAreCaseInsensitive() {
        XCTAssertEqual(PanelLinkTarget("c11://panel/\(id.uuidString)"), .panel(id))
        XCTAssertEqual(PanelLinkTarget("C11://WORKSPACE/\(id.uuidString.lowercased())"), .workspace(id))
        XCTAssertEqual(PanelLinkTarget(" \tc11://panel/\(id)\n "), .panel(id))
    }

    func testMalformedAndDecoratedLinksAreRefused() {
        for link in [
            "c11://panel/", "c11://panel/not-a-uuid", "c11://panel/panel:10",
            "c11://panel/\(id)/extra", "c11://panel/\(id)/", "c11://panel//\(id)",
            "c11://panel/\(id)?", "c11://panel/\(id)?a=1", "c11://panel/\(id)#",
            "c11://panel/\(id)#fragment", "c11://user@panel/\(id)", "c11://panel:80/\(id)",
            "c11://window/\(id)", "https://panel/\(id)", "c11:panel/\(id)",
            "c11://panel/%30\(id.uuidString.dropFirst())", "c11://panel/%2F\(id)"
        ] {
            XCTAssertNil(PanelLinkTarget(link), link)
        }
    }

    func testOnlyLinkPrefixInterceptsSearchInputWhileAllSchemeURLsStayBlocked() {
        XCTAssertTrue(PanelLinkTarget.isLink(" \nC11://panel/\(id) "))
        XCTAssertTrue(PanelLinkTarget.isLink(" \nC11H://panel/\(id) ")) // c11-2.0:keep (hidden alias)
        XCTAssertFalse(PanelLinkTarget.isLink("c11h:notes")) // c11-2.0:keep (hidden alias)
        XCTAssertTrue(PanelLinkTarget.usesScheme(URL(string: "c11h://panel/\(id)")!)) // c11-2.0:keep (hidden alias)
        XCTAssertFalse(PanelLinkTarget.isLink("c11: notes"))
        XCTAssertFalse(PanelLinkTarget.isLink("c11:notes"))
        XCTAssertNil(resolveBrowserNavigableURL("c11: notes"))
        XCTAssertTrue(PanelLinkTarget.usesScheme(URL(string: "c11:notes")!))
        XCTAssertTrue(PanelLinkTarget.usesScheme(URL(string: "c11://panel/\(id)")!))
        XCTAssertFalse(PanelLinkTarget.usesScheme(URL(string: "https://localhost")!))
    }

    func testActivationRefusalReportsFirstFailedCondition() {
        let intent = PanelLinkNativeIntent(kind: .pointer, uptime: 10, point: CGPoint(x: 100, y: 200))
        let valid = PanelLinkActivationPolicy(trusted: true, supported: true, isMainFrame: true,
                                             isSocketCommand: false, isKeyWindow: true, isVisible: true, sameDocument: true)
        func reason(_ policy: PanelLinkActivationPolicy) -> String? {
            policy.refusalReason(kind: .pointer, intent: intent, point: intent.point, now: 10.2)
        }
        XCTAssertNil(reason(valid))
        for (key, value, expected) in [
            (\PanelLinkActivationPolicy.trusted, false, "untrusted_event"),
            (\PanelLinkActivationPolicy.supported, false, "unsupported_activation"),
            (\PanelLinkActivationPolicy.isMainFrame, false, "subframe"),
            (\PanelLinkActivationPolicy.isSocketCommand, true, "socket_command"),
            (\PanelLinkActivationPolicy.isKeyWindow, false, "window_not_key"),
            (\PanelLinkActivationPolicy.isVisible, false, "view_hidden"),
            (\PanelLinkActivationPolicy.sameDocument, false, "document_changed")
        ] {
            var policy = valid
            policy[keyPath: key] = value
            XCTAssertEqual(reason(policy), expected)
        }
        var overlapping = valid
        overlapping.trusted = false
        overlapping.isMainFrame = false
        XCTAssertEqual(reason(overlapping), "untrusted_event")
        XCTAssertEqual(valid.refusalReason(kind: nil, intent: intent, point: intent.point, now: 10.2), "invalid_activation_kind")
        XCTAssertEqual(valid.refusalReason(kind: .pointer, intent: nil, point: intent.point, now: 10.2), "missing_native_input")
        XCTAssertEqual(valid.refusalReason(kind: .keyboard, intent: intent, point: nil, now: 10.2), "input_kind_mismatch")
        XCTAssertEqual(valid.refusalReason(kind: .pointer, intent: intent, point: intent.point, now: 12), "input_expired")
        XCTAssertEqual(valid.refusalReason(kind: .pointer, intent: intent, point: nil, now: 10.2), "input_point_missing")
        XCTAssertEqual(valid.refusalReason(kind: .pointer, intent: intent, point: .zero, now: 10.2), "input_point_mismatch")
    }

    func testOnlyMainFrameLocalOriginsAreAllowed() {
        XCTAssertTrue(PanelLinkOriginPolicy.allows(scheme: "file", host: "", isMainFrame: true))
        for scheme in ["http", "https"] {
            for host in ["localhost", "LOCALHOST", "127.0.0.1", "::1", "[::1]"] {
                XCTAssertTrue(PanelLinkOriginPolicy.allows(scheme: scheme, host: host, isMainFrame: true))
                XCTAssertFalse(PanelLinkOriginPolicy.allows(scheme: scheme, host: host, isMainFrame: false))
            }
        }
        for host in ["", "127.0.0.2", "localhost.example.com", "example.com", "192.168.64.2", "localhost."] {
            XCTAssertFalse(PanelLinkOriginPolicy.allows(scheme: "http", host: host, isMainFrame: true))
        }
        for scheme in ["data", "about", "javascript", "c11md", "c11", "ftp"] {
            XCTAssertFalse(PanelLinkOriginPolicy.allows(scheme: scheme, host: "localhost", isMainFrame: true))
        }
        XCTAssertFalse(PanelLinkOriginPolicy.allows(scheme: "file", host: "", isMainFrame: false))
    }

    func testNativeIntentMustMatchKindLocationAndLifetime() {
        let pointer = PanelLinkNativeIntent(kind: .pointer, uptime: 10, point: CGPoint(x: 100, y: 200))
        XCTAssertTrue(pointer.matches(kind: .pointer, point: CGPoint(x: 100, y: 200), now: 10.2))
        XCTAssertFalse(pointer.matches(kind: .pointer, point: CGPoint(x: 120, y: 200), now: 10.2))
        XCTAssertFalse(pointer.matches(kind: .pointer, point: nil, now: 10.2))
        XCTAssertFalse(pointer.matches(kind: .keyboard, point: nil, now: 10.2))
        XCTAssertFalse(pointer.matches(kind: .pointer, point: CGPoint(x: 100, y: 200), now: 13))
        XCTAssertFalse(pointer.matches(kind: .pointer, point: CGPoint(x: 100, y: 200), now: 9))
        let keyboard = PanelLinkNativeIntent(kind: .keyboard, uptime: 10, point: nil)
        XCTAssertTrue(keyboard.matches(kind: .keyboard, point: nil, now: 10.2))
        XCTAssertFalse(keyboard.matches(kind: .pointer, point: CGPoint(x: 0, y: 0), now: 10.2))
    }
}

/// C11-735: web origins the operator lists in Settings may open panel links
/// from their top-level pages, on the same native click a local page needs.
final class PanelLinkListedOriginTests: XCTestCase {
    /// Collects the frames a page reports, and the reason if its load fails.
    @MainActor
    private final class FrameProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var frames: [WKFrameInfo] = []
        var loadFailure: String?
        var main: WKFrameInfo? { frames.first { $0.isMainFrame } }
        var sub: WKFrameInfo? { frames.first { !$0.isMainFrame } }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            frames.append(message.frameInfo)
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            loadFailure = "load failed: \(error)"
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            loadFailure = "load failed: \(error)"
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            loadFailure = "web content process ended"
        }
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "PanelLinkListedOriginTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func listed(_ raw: String) -> Set<String> {
        defaults.set(raw, forKey: PanelLinkOriginSettings.key)
        return PanelLinkOriginSettings.listedOrigins(defaults: defaults)
    }

    /// A real, trusted pointer click whose native mouse-up matches; only the
    /// frame and the page's origin vary.
    private func click(_ scheme: String, _ host: String, port: Int = 0, page: String?,
                       isMainFrame: Bool = true, kind: PanelLinkNativeIntent.Kind = .pointer) -> PanelLinkWebClick {
        let point: CGPoint? = kind == .pointer ? CGPoint(x: 40, y: 12) : nil
        return PanelLinkWebClick(
            policy: PanelLinkActivationPolicy(trusted: true, supported: true, isMainFrame: isMainFrame,
                                              isSocketCommand: false, isKeyWindow: true, isVisible: true,
                                              sameDocument: true),
            kind: kind, intent: PanelLinkNativeIntent(kind: kind, uptime: 10, point: point), point: point,
            now: 10.2, originScheme: scheme, originHost: host, originPort: port,
            pageURL: page.flatMap(URL.init(string:)))
    }

    private func verdict(_ click: PanelLinkWebClick, _ listed: Set<String>,
                         markdown: Bool = false) -> PanelLinkWebClick.Verdict {
        click.verdict(isMarkdownRenderer: markdown, refusesPanelLinks: false, listedOrigins: listed)
    }

    func testAListedOriginsTopLevelClickOpensThePanel() {
        let list = listed(" HTTPS://Mail.Example.com \nhttps://tools.example.net:8443\nhttps://hub.example.org:443/")
        XCTAssertEqual(list, ["https://mail.example.com", "https://tools.example.net:8443", "https://hub.example.org"])
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "https://mail.example.com/inbox?id=4"), list),
                       .admitted(.pointer))
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "https://mail.example.com/", kind: .keyboard), list),
                       .admitted(.keyboard))
        XCTAssertEqual(verdict(click("https", "tools.example.net", port: 8443, page: "https://tools.example.net:8443/a"), list),
                       .admitted(.pointer))
        XCTAssertEqual(verdict(click("https", "hub.example.org", page: "https://hub.example.org/"), list), .admitted(.pointer))
        // The same verdict a localhost page gets: what follows is the one
        // navigation-only open, with no extra prompt.
        XCTAssertEqual(verdict(click("http", "localhost", port: 3000, page: "http://localhost:3000/"), list),
                       verdict(click("https", "mail.example.com", page: "https://mail.example.com/"), list))
    }

    func testAnUnlistedOriginIsRefused() {
        let list = listed("https://mail.example.com")
        for (host, page) in [("other.example.com", "https://other.example.com/"),
                             ("example.org", "https://example.org/mail.example.com")] {
            XCTAssertEqual(verdict(click("https", host, page: page), list), .originRefused(.pointer), host)
        }
        // A real input is still needed: a synthetic click on a listed page is
        // refused before its origin is read, exactly as on a local page.
        var synthetic = click("https", "mail.example.com", page: "https://mail.example.com/")
        synthetic.policy.trusted = false
        XCTAssertEqual(verdict(synthetic, list), .refused("untrusted_event"))
        // The markdown renderer never takes the list.
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "https://mail.example.com/"), list, markdown: true),
                       .originRefused(.pointer))
    }

    func testAPageTheListedOriginRedirectedToIsRefused() {
        let list = listed("https://mail.example.com")
        // After a redirect the page and its origin are the new site's.
        XCTAssertEqual(verdict(click("https", "elsewhere.example.net", page: "https://elsewhere.example.net/"), list),
                       .originRefused(.pointer))
        // The frame's origin and the page shown must both be the listed origin.
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "https://elsewhere.example.net/"), list),
                       .originRefused(.pointer))
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "blob:https://mail.example.com/1"), list),
                       .originRefused(.pointer))
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: nil), list), .originRefused(.pointer))
    }

    func testAListedOriginInASubframeIsRefused() {
        let list = listed("https://mail.example.com")
        XCTAssertEqual(verdict(click("https", "mail.example.com", page: "https://mail.example.com/", isMainFrame: false), list),
                       .refused("subframe"))
        XCTAssertFalse(PanelLinkOriginPolicy.allowsListed(scheme: "https", host: "mail.example.com", port: 0,
                                                          pageURL: URL(string: "https://mail.example.com/"),
                                                          isMainFrame: false, listed: list))
    }

    func testHTTPAndNearMissOriginsAreRefused() {
        let list = listed("https://mail.example.com\nhttps://tools.example.net:8443\nhttp://plain.example.com")
        XCTAssertEqual(list, ["https://mail.example.com", "https://tools.example.net:8443"])
        let refused: [(String, String, Int)] = [
            ("http", "mail.example.com", 0), ("http", "plain.example.com", 0),
            ("https", "mail.example.com.attacker.test", 0), ("https", "evilmail.example.com", 0),
            ("https", "sub.mail.example.com", 0), ("https", "example.com", 0), ("https", "mail.example.co", 0),
            ("https", "mail.example.com", 8443), ("https", "tools.example.net", 0), ("https", "tools.example.net", 8444)
        ]
        for (scheme, host, port) in refused {
            let page = "\(scheme)://\(host)\(port > 0 ? ":\(port)" : "")/"
            XCTAssertEqual(verdict(click(scheme, host, port: port, page: page), list), .originRefused(.pointer), page)
        }
        // An http entry that reached the store by hand still admits nothing.
        XCTAssertFalse(PanelLinkOriginPolicy.allowsListed(scheme: "http", host: "plain.example.com", port: 0,
                                                          pageURL: URL(string: "http://plain.example.com/"),
                                                          isMainFrame: true, listed: ["http://plain.example.com"]))
        for line in ["http://mail.example.com", "mail.example.com", "https://*.example.com", "*.example.com",
                     "https://mail.example.com/inbox", "https://user@mail.example.com", "https://mail.example.com?a=1",
                     "https://mail.example.com#top", "https://mail.example.com:0", "https://mail.example.com:70000",
                     "wss://mail.example.com", "https://", "https:mail.example.com", "https://mail example.com",
                     "https://m%61il.example.com", "https://..", "https://mail..example.com", "https://0x7f.1",
                     "https://2130706433", "https://127.1", "https://010.0.0.1", "https://[2001:0db8::1]",
                     "https://[::ffff:1.2.3.4]"] {
            XCTAssertNil(PanelLinkOriginSettings.canonicalOrigin(line), line)
        }
        // Each accepted line names exactly the origin WebKit reports for it.
        for (line, origin) in [("https://xn--bcher-kva.example", "https://xn--bcher-kva.example"),
                               ("https://bücher.example", "https://xn--bcher-kva.example"),
                               ("https://mail.example.com.", "https://mail.example.com."),
                               ("https://192.168.64.2:8443", "https://192.168.64.2:8443"),
                               ("https://[2001:db8::1]", "https://[2001:db8::1]"),
                               ("HTTPS://[2001:DB8::1]:8443", "https://[2001:db8::1]:8443")] {
            XCTAssertEqual(PanelLinkOriginSettings.canonicalOrigin(line), origin, line)
        }
    }

    func testTheEmptyDefaultChangesNothing() {
        XCTAssertTrue(PanelLinkOriginSettings.listedOrigins(defaults: defaults).isEmpty)
        let cases: [(String, String, Int, String?)] = [
            ("file", "", 0, "file:///tmp/page.html"), ("http", "localhost", 3000, "http://localhost:3000/"),
            ("https", "127.0.0.1", 8443, "https://127.0.0.1:8443/"), ("http", "::1", 0, "http://[::1]/"),
            ("https", "mail.example.com", 0, "https://mail.example.com/"), ("http", "example.com", 0, "http://example.com/"),
            ("data", "", 0, nil)
        ]
        for list in [PanelLinkOriginSettings.listedOrigins(defaults: defaults), listed(""), listed("\n  \n")] {
            XCTAssertTrue(list.isEmpty)
            for (scheme, host, port, page) in cases {
                let expected: PanelLinkWebClick.Verdict =
                    PanelLinkOriginPolicy.allows(scheme: scheme, host: host, isMainFrame: true) ? .admitted(.pointer) : .originRefused(.pointer)
                XCTAssertEqual(verdict(click(scheme, host, port: port, page: page), list), expected, "\(scheme)://\(host)")
            }
        }
    }

    /// The values the handler reads come from WebKit itself here: a real
    /// page's frame origin (port 0 for a default port, IDNA host) and the
    /// URL the web view shows, through the same reader the handler uses.
    @MainActor
    func testWebKitsOwnFrameOriginsMatchTheListExactly() throws {
        let list = listed("https://mail.example.com:8443\nhttps://hub.example.org\nhttps://bücher.example")
        let cases: [(String, Bool)] = [
            ("https://mail.example.com:8443/inbox", true), ("https://hub.example.org/", true),
            ("https://xn--bcher-kva.example/", true), ("https://mail.example.com/inbox", false),
            ("https://mail.example.com:8444/", false), ("https://hub.example.org.attacker.test/", false)
        ]
        let html = "<script>webkit.messageHandlers.probe.postMessage('main')</script>"
            + "<iframe srcdoc=\"<script>webkit.messageHandlers.probe.postMessage('sub')</script>\"></iframe>"
        // Each page starts its own web content process, the first from cold, which
        // a loaded host can hold for many seconds. The wait ends when both frames
        // report or the load fails; the bound is for a hang, and stays under the
        // suite's 60 s limit so the failure names the page.
        let started = Date()
        let deadline = started.addingTimeInterval(50) // shared by all six pages
        for (base, admitted) in cases {
            let probe = FrameProbe()
            let configuration = WKWebViewConfiguration()
            configuration.userContentController.add(probe, name: "probe")
            defer { configuration.userContentController.removeScriptMessageHandler(forName: "probe") }
            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = probe
            webView.loadHTMLString(html, baseURL: URL(string: base))
            while probe.main == nil || probe.sub == nil, probe.loadFailure == nil, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            let outcome = "\(probe.loadFailure ?? "no message"), \(Int(Date().timeIntervalSince(started))) s into the test"
            let main = try XCTUnwrap(probe.main, "\(base) main frame: \(outcome)")
            let sub = try XCTUnwrap(probe.sub, "\(base) subframe: \(outcome)")
            for frame in [main, sub] {
                let click = PanelLinkWebClick(
                    policy: PanelLinkActivationPolicy(trusted: true, supported: true, isMainFrame: frame.isMainFrame,
                                                      isSocketCommand: false, isKeyWindow: true, isVisible: true,
                                                      sameDocument: true),
                    kind: .keyboard, intent: PanelLinkNativeIntent(kind: .keyboard, uptime: 10, point: nil),
                    point: nil, now: 10.2, frame: frame, pageURL: webView.url)
                let expected: PanelLinkWebClick.Verdict = !frame.isMainFrame ? .refused("subframe")
                    : admitted ? .admitted(.keyboard) : .originRefused(.keyboard)
                XCTAssertEqual(verdict(click, list), expected, "\(base) main=\(frame.isMainFrame)")
            }
        }
    }

    func testSettingsAddsAndRemovesOriginsAndRefusesALineThatCanNeverMatch() {
        var draft = PanelLinkOriginsDraft(saved: "")
        draft.text = "https://mail.example.com\nhttp://mail.example.com"
        XCTAssertEqual(draft.invalidLine, PanelLinkOriginsDraft.InvalidLine(number: 2, text: "http://mail.example.com"))
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(draft.save(to: defaults))
        XCTAssertTrue(PanelLinkOriginSettings.listedOrigins(defaults: defaults).isEmpty)
        draft.text = "https://mail.example.com\n\nhttps://tools.example.net:8443"
        XCTAssertTrue(draft.save(to: defaults))
        XCTAssertEqual(PanelLinkOriginSettings.listedOrigins(defaults: defaults),
                       ["https://mail.example.com", "https://tools.example.net:8443"])
        draft.text = "https://tools.example.net:8443"
        XCTAssertTrue(draft.save(to: defaults))
        XCTAssertEqual(PanelLinkOriginSettings.listedOrigins(defaults: defaults), ["https://tools.example.net:8443"])
        // Saved and shown in the form it is matched in: a look-alike host
        // (Cyrillic a) reads as the punycode host it really names.
        let lookAlike = "https://m\u{0430}il.example.com"
        draft.text = "HTTPS://Hub.Example.org:443/\n\(lookAlike)"
        XCTAssertTrue(draft.save(to: defaults))
        let shown = draft.text.components(separatedBy: "\n")
        XCTAssertEqual(shown.first, "https://hub.example.org")
        XCTAssertTrue(shown.last?.hasPrefix("https://xn--") == true, draft.text)
        XCTAssertEqual(defaults.string(forKey: PanelLinkOriginSettings.key), draft.text)
        XCTAssertEqual(PanelLinkOriginsDraft(saved: "\(lookAlike)\nnot an origin").text, shown.last)
    }
}

/// C11-739: a browser viewer of a linked machine's show opens no c11 panel
/// link, from a listed origin or a local page, as its markdown viewer does
/// (C11-719). Each case reads the handler the real panel installs.
@MainActor
final class PanelLinkShowViewerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var list: Set<String> = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        suiteName = "PanelLinkShowViewerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set("https://mail.example.com", forKey: PanelLinkOriginSettings.key)
        list = PanelLinkOriginSettings.listedOrigins(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func activation(_ origin: ShowOrigin?, source: ShowSourceSpec = .url("https://mail.example.com/inbox"))
        throws -> PanelLinkActivation {
        let session = origin.map {
            ShowViewerSession(caller: UUID(), source: source, origin: $0, fetcher: nil, callerTitle: "A")
        }
        let panel = BrowserPanel(workspaceId: UUID(), showViewer: session)
        return try XCTUnwrap((panel.webView as? CmuxWebView)?.panelLinkActivation)
    }

    /// The handler's own verdict on a main-frame page, with the origin
    /// WebKit reports for it (a default port is 0).
    private func admits(_ activation: PanelLinkActivation, _ page: String) -> Bool {
        let url = URL(string: page)
        let host = (url?.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return activation.admitsLink(pageURL: url, originScheme: url?.scheme ?? "", originHost: host,
                                     originPort: url?.port ?? 0, listedOrigins: list)
    }

    private let localPages = ["http://localhost:3000/", "https://127.0.0.1:8443/", "http://[::1]/", "file:///tmp/page.html"]

    func testALinkedMachinesBrowserViewerRefusesAListedOriginAndLocalPages() throws {
        XCTAssertEqual(list, ["https://mail.example.com"])
        for source in [ShowSourceSpec.url("https://mail.example.com/inbox"), .path("/home/agent/page.html")] {
            for container in [nil, "web"] as [String?] {
                let viewer = try activation(.remote(machine: "studio", container: container), source: source)
                XCTAssertTrue(viewer.refusesPanelLinks, "\(source.target) \(container ?? "-")")
                XCTAssertFalse(admits(viewer, "https://mail.example.com/inbox"),
                               "a linked machine's viewer opened a panel link from a listed origin")
                for page in localPages {
                    XCTAssertFalse(admits(viewer, page), "a linked machine's viewer opened a panel link from \(page)")
                }
            }
        }
    }

    func testAnOrdinaryBrowserPanelStillOpensAListedOrigin() throws {
        let panel = try activation(nil)
        XCTAssertFalse(panel.refusesPanelLinks)
        XCTAssertTrue(admits(panel, "https://mail.example.com/inbox"))
        for page in localPages { XCTAssertTrue(admits(panel, page), page) }
        XCTAssertFalse(admits(panel, "https://other.example.com/"))
    }

    /// A show from this Mac behaves as before, as an ordinary browser panel:
    /// a listed origin and a local page open panel links; an unlisted origin
    /// and its own `c11-show:` page do not.
    func testAShowFromThisMacBehavesAsBefore() throws {
        for source in [ShowSourceSpec.url("https://mail.example.com/inbox"), .path("/tmp/page.html")] {
            let viewer = try activation(.local, source: source)
            XCTAssertFalse(viewer.refusesPanelLinks, source.target)
            XCTAssertTrue(admits(viewer, "https://mail.example.com/inbox"), source.target)
            for page in localPages { XCTAssertTrue(admits(viewer, page), "\(source.target) \(page)") }
            XCTAssertFalse(admits(viewer, "https://other.example.com/"), source.target)
            XCTAssertFalse(admits(viewer, "c11-show://local/tmp/page.html"), source.target)
        }
    }
}

@MainActor
final class ExternalPanelLinkRequestTests: XCTestCase {
    private let panelID = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private let workspaceID = UUID(uuidString: "11234567-89AB-CDEF-0123-456789ABCDEF")!

    private var destination: ExternalPanelLinkDestination {
        ExternalPanelLinkDestination(target: .panel(panelID), workspaceID: workspaceID,
                                     workspaceTitle: "Workspace A", panelTitle: "Panel A")
    }

    func testRequestDoesNothingUntilConfirmAndCanBeConsumedOnlyOnce() throws {
        let expected = destination
        var opened: [PanelLinkTarget] = []
        var clock: TimeInterval = 100
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in expected },
                                              open: { opened.append($0); return true })
        let prompt = try XCTUnwrap(request.receive(expected.url))
        XCTAssertEqual(prompt.destination, expected)
        XCTAssertTrue(opened.isEmpty)
        clock = 101
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "opened")
        XCTAssertEqual(opened, [expected.target])
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "stale_confirmation")
        XCTAssertEqual(opened.count, 1)
    }

    func testBurstCannotQueueOrReplacePromptAndCooldownStartsAtDismissal() throws {
        let expected = destination
        var clock: TimeInterval = 100
        var resolutions = 0
        var opens = 0
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in resolutions += 1; return expected },
                                              open: { _ in opens += 1; return true })
        let first = try XCTUnwrap(request.receive(expected.url))
        for _ in 0..<50 { XCTAssertNil(request.receive("c11://workspace/\(UUID())")) }
        XCTAssertEqual(request.pending?.id, first.id)
        XCTAssertEqual(request.pending?.destination, expected)
        XCTAssertEqual(resolutions, 1)
        clock = 110
        XCTAssertEqual(request.finish(id: first.id, confirm: false), "cancelled")
        XCTAssertNil(request.pending)
        clock = 111.99
        XCTAssertNil(request.receive(expected.url))
        clock = 112
        XCTAssertNotNil(request.receive(expected.url))
        XCTAssertEqual(opens, 0)
    }

    func testMalformedAndOversizedOutsideInputsNeverResolveOrOpen() throws {
        let url = destination.url
        for href in ["c11:notes", "c11://panel/panel:1", "c11://panel/not-a-uuid",
                     url + "?", url + "#", url + "?command=touch%20/tmp/no",
                     url + "/extra", url + "/", "c11://user@panel/\(panelID)",
                     "c11://panel:10/\(panelID)", "c11://panel/%30\(panelID.uuidString.dropFirst())",
                     "c11://panel/" + String(repeating: "a", count: 100_000),
                     String(repeating: " ", count: 100_000) + url] {
            var resolved = false
            var opened = false
            let request = ExternalPanelLinkRequest(now: { 100 }, armingDelay: 0.75, resolve: { _ in resolved = true; return self.destination },
                                                  open: { _ in opened = true; return true })
            let prompt = try XCTUnwrap(request.receive(href))
            XCTAssertNil(prompt.destination)
            XCTAssertEqual(prompt.notice?.text, PanelLinkNotice.invalid.text)
            XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "unavailable")
            XCTAssertFalse(resolved, href.prefix(100).description)
            XCTAssertFalse(opened)
        }
    }

    func testUnknownClosedOrMovedTargetNeverUsesFallback() throws {
        let expected = destination
        var live: ExternalPanelLinkDestination? = nil
        var opens = 0
        var clock: TimeInterval = 100
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in live },
                                              open: { _ in opens += 1; return true })
        let unknown = try XCTUnwrap(request.receive(expected.url))
        XCTAssertEqual(unknown.notice?.text, PanelLinkNotice.unavailable.text)
        request.finish(id: unknown.id, confirm: false)
        for replacement in [nil,
                            ExternalPanelLinkDestination(target: expected.target, workspaceID: UUID(),
                                workspaceTitle: "Workspace A", panelTitle: "Panel A")] {
            clock += 3
            live = expected
            let prompt = try XCTUnwrap(request.receive(expected.url))
            live = replacement
            clock += 1
            XCTAssertEqual(request.finish(id: prompt.id, confirm: true), replacement == nil ? "unavailable" : "destination_changed")
        }
        XCTAssertEqual(opens, 0)
    }

    func testExpiredOrSocketConfirmationCannotNavigate() throws {
        let expected = destination
        var clock: TimeInterval = 100
        var opens = 0
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in expected },
                                              open: { _ in opens += 1; return true })
        let prompt = try XCTUnwrap(request.receive(expected.url))
        clock = 160
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "expired")
        clock = 162
        let second = try XCTUnwrap(request.receive(expected.url))
        clock = 163
        XCTAssertEqual(request.finish(id: second.id, confirm: true, isSocketCommand: true), "socket_command")
        XCTAssertEqual(opens, 0)
    }

    func testStaleTimerCannotDismissNewPromptAndFailureNoticeKeepsAdmission() throws {
        let expected = destination
        var clock: TimeInterval = 100
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in expected }, open: { _ in false })
        let first = try XCTUnwrap(request.receive(expected.url))
        clock = 101
        XCTAssertEqual(request.finish(id: first.id, confirm: true), "unavailable")
        let notice = request.showNotice(.unavailable)
        XCTAssertNil(request.receive(expected.url))
        XCTAssertEqual(request.finish(id: first.id, confirm: false), "stale_confirmation")
        XCTAssertEqual(request.pending?.id, notice.id)
        request.finish(id: notice.id, confirm: false)
        clock = 103
        let second = try XCTUnwrap(request.receive(expected.url))
        XCTAssertEqual(request.finish(id: notice.id, confirm: false), "stale_confirmation")
        XCTAssertEqual(request.pending?.id, second.id)
    }

    func testMixedURLEventIsExclusiveEvenWhenPendingInvalidExpiredOrRateLimited() throws {
        let expected = destination
        let folder = URL(fileURLWithPath: "/tmp", isDirectory: true)
        var clock: TimeInterval = 100
        var folders: [[URL]] = []
        var opens = 0
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in expected },
                                              open: { _ in opens += 1; return true })
        func route(_ urls: [URL]) {
            AppDelegate.routeExternalOpenURLs(urls, panelLink: { request.receive($0.absoluteString) },
                                               directories: { folders.append($0) })
        }
        for href in [expected.url, "c11:invalid", "c11://panel/panel:1"] {
            let url = try XCTUnwrap(URL(string: href))
            for urls in [[url, folder], [folder, url]] {
                route(urls)
                route(urls) // Already pending, still no folder action.
                clock += 61
                route(urls) // Expired but not dismissed, still no folder action.
                let pending = try XCTUnwrap(request.pending)
                request.finish(id: pending.id, confirm: false)
                route(urls) // In cooldown, still no folder action.
                clock += 3
            }
        }
        XCTAssertTrue(folders.isEmpty)
        XCTAssertEqual(opens, 0)
        route([folder])
        XCTAssertEqual(folders, [[folder]])
    }

    func testRequestArmingIgnoresEarlyConfirmAndAllowsOrdinaryTitleChanges() throws {
        let expected = destination
        var clock: TimeInterval = 100
        var live = expected
        var opens = 0
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in live },
                                              open: { _ in opens += 1; return true })
        let prompt = try XCTUnwrap(request.receive(expected.url))
        clock = 100.2
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "not_armed")
        XCTAssertEqual(request.pending?.id, prompt.id)
        XCTAssertEqual(opens, 0)
        live = ExternalPanelLinkDestination(target: expected.target, workspaceID: expected.workspaceID,
                                            workspaceTitle: "Renamed workspace", panelTitle: "Live build title changed")
        clock = 101
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "opened")
        XCTAssertEqual(opens, 1)
    }

    func testColdStartupHoldsOneBoundedURLAndPreservesOriginalDeadline() throws {
        let expected = destination
        var hold = ExternalPanelLinkStartupHold()
        let first = try XCTUnwrap(hold.capture(expected.url, now: 100))
        XCTAssertNil(hold.capture("c11:other", now: 101))
        let delivered = try XCTUnwrap(hold.take(now: 159))
        XCTAssertEqual(delivered.href, expected.url)
        XCTAssertEqual(delivered.expiresAt, 160)
        XCTAssertNil(hold.take(now: 159))
        var clock: TimeInterval = 159
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { _ in expected }, open: { _ in XCTFail("expired"); return true })
        let prompt = try XCTUnwrap(request.receive(delivered.href, expiresAt: delivered.expiresAt))
        clock = 160
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "expired")
        let second = try XCTUnwrap(hold.capture(String(repeating: "x", count: 100_000), now: 200))
        XCTAssertEqual(second.href, "c11:invalid")
        hold.expire(id: first.id, now: 260)
        XCTAssertEqual(hold.pending?.id, second.id)
        hold.expire(id: second.id, now: 259)
        XCTAssertNotNil(hold.pending)
        hold.expire(id: second.id, now: 260)
        XCTAssertNil(hold.pending)
        _ = hold.capture(expected.url, now: 300)
        XCTAssertNil(hold.take(now: 360))
        XCTAssertNil(hold.pending)
    }

    func testWorkspaceLinkConfirmsExactWorkspaceWithoutInventingPanel() throws {
        let expected = ExternalPanelLinkDestination(target: .workspace(workspaceID), workspaceID: workspaceID,
                                                   workspaceTitle: "Workspace B", panelTitle: nil)
        var opened: PanelLinkTarget?
        var clock: TimeInterval = 100
        let request = ExternalPanelLinkRequest(now: { clock }, armingDelay: 0.75, resolve: { target in
            XCTAssertEqual(target, .workspace(self.workspaceID)); return expected
        }, open: { opened = $0; return true })
        let prompt = try XCTUnwrap(request.receive(expected.url))
        XCTAssertNil(prompt.destination?.panelTitle)
        XCTAssertNil(opened)
        clock = 101
        XCTAssertEqual(request.finish(id: prompt.id, confirm: true), "opened")
        XCTAssertEqual(opened, .workspace(workspaceID))
    }
}

final class ExternalPanelLinkGestureTests: XCTestCase {
    func testLongerSystemDoubleClickIntervalSetsArmingDeadline() {
        var gate = ExternalPanelLinkGesture(presentedAt: 100, doubleClickInterval: 1.0, pointerInside: false)
        XCTAssertFalse(gate.isArmed(at: 100.999))
        XCTAssertFalse(gate.begin(at: 100.999, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.isArmed(at: 101))
        XCTAssertTrue(gate.begin(at: 101, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.end(at: 101.1, plain: true, clickCount: 1, inside: true))
    }

    func testDelayFreshPlainClickAndSingleClickAreRequired() {
        var gate = ExternalPanelLinkGesture(presentedAt: 100, doubleClickInterval: 0.5, pointerInside: false)
        XCTAssertFalse(gate.isArmed(at: 100.49))
        XCTAssertFalse(gate.begin(at: 100.49, plain: true, clickCount: 1, inside: true))
        XCTAssertFalse(gate.end(at: 100.6, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.isArmed(at: 100.75))
        XCTAssertFalse(gate.begin(at: 100.8, plain: true, clickCount: 2, inside: true))
        XCTAssertFalse(gate.begin(at: 100.8, plain: false, clickCount: 1, inside: true))
        XCTAssertFalse(gate.begin(at: 100.8, plain: true, clickCount: 1, inside: false))
        XCTAssertTrue(gate.begin(at: 100.8, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.end(at: 100.9, plain: true, clickCount: 1, inside: true))
        XCTAssertFalse(gate.end(at: 100.9, plain: true, clickCount: 1, inside: true))
    }

    func testPointerAlreadyOverButtonMustLeaveThenReenter() {
        var gate = ExternalPanelLinkGesture(presentedAt: 100, doubleClickInterval: 0.7, pointerInside: true)
        gate.pointer(inside: true)
        XCTAssertFalse(gate.isArmed(at: 101))
        XCTAssertFalse(gate.begin(at: 101, plain: true, clickCount: 1, inside: true))
        gate.pointer(inside: false)
        XCTAssertFalse(gate.isArmed(at: 101))
        gate.pointer(inside: true)
        XCTAssertTrue(gate.isArmed(at: 101))
        XCTAssertTrue(gate.begin(at: 101, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.end(at: 101.1, plain: true, clickCount: 1, inside: true))
    }

    func testReleaseOutsideModifiersAndCancelledPressCannotConfirm() {
        var gate = ExternalPanelLinkGesture(presentedAt: 100, doubleClickInterval: 0.5, pointerInside: false)
        XCTAssertTrue(gate.begin(at: 101, plain: true, clickCount: 1, inside: true))
        XCTAssertFalse(gate.end(at: 101.1, plain: false, clickCount: 1, inside: true))
        XCTAssertTrue(gate.begin(at: 101.2, plain: true, clickCount: 1, inside: true))
        XCTAssertFalse(gate.end(at: 101.3, plain: true, clickCount: 1, inside: false))
        XCTAssertTrue(gate.begin(at: 101.4, plain: true, clickCount: 1, inside: true))
        XCTAssertFalse(gate.end(at: 101.3, plain: true, clickCount: 1, inside: true))
        XCTAssertTrue(gate.begin(at: 102, plain: true, clickCount: 1, inside: true))
        gate.cancelPress()
        XCTAssertFalse(gate.end(at: 102.1, plain: true, clickCount: 1, inside: true))
    }
}

@MainActor
final class ExternalPanelLinkButtonRowTests: XCTestCase {
    /// C11-562: Cancel is the rightmost button and the only Return default;
    /// Confirm sits left of it, disabled until its gesture arms.
    func testConfirmSitsLeftOfCancelAndCancelKeepsReturn() throws {
        let row = ExternalPanelLinkPresenter.makeButtonRow(requestID: UUID(), hasDestination: true, target: nil)
        let ids = row.stack.arrangedSubviews.map { $0.accessibilityIdentifier() }
        XCTAssertEqual(ids, ["c11.external-link.confirm", "c11.external-link.cancel"])
        let confirm = try XCTUnwrap(row.confirm)
        XCTAssertTrue(row.stack.arrangedSubviews.last === row.cancel)
        XCTAssertEqual(row.cancel.keyEquivalent, "\r")
        XCTAssertEqual(confirm.keyEquivalent, "")
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertTrue(row.cancel.isEnabled)
    }

    /// C11-565: Return and Escape go through the window's key gate, so no
    /// button holds Escape and no hidden twin remains in the row.
    func testNoButtonHoldsEscape() {
        for hasDestination in [true, false] {
            let row = ExternalPanelLinkPresenter.makeButtonRow(requestID: UUID(), hasDestination: hasDestination, target: nil)
            XCTAssertEqual(row.stack.subviews.filter { ($0 as? NSButton)?.keyEquivalent == "\u{1b}" }.count, 0)
            XCTAssertEqual(row.stack.subviews.count, row.stack.arrangedSubviews.count)
            for case let button as NSButton in row.stack.subviews {
                XCTAssertTrue(button.refusesFirstResponder)
            }
        }
    }

    func testNoticeShowsCancelAlone() {
        let row = ExternalPanelLinkPresenter.makeButtonRow(requestID: UUID(), hasDestination: false, target: nil)
        XCTAssertNil(row.confirm)
        XCTAssertEqual(row.stack.arrangedSubviews.map { $0.accessibilityIdentifier() }, ["c11.external-link.cancel"])
        XCTAssertEqual(row.cancel.keyEquivalent, "\r")
    }
}

final class ExternalPanelLinkKeyGateTests: XCTestCase {
    private func cancels(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
        ExternalPanelLinkKeyGate.isCancelPress(keyCode: code, characters: chars, flags: flags)
    }

    func testFreshCancelPressCancelsOnKeyUpOnly() {
        for code: UInt16 in [36, 76, 53, 13] {
            var gate = ExternalPanelLinkKeyGate()
            gate.keyDown(keyCode: code, isRepeat: false, cancels: true)
            XCTAssertTrue(gate.keyUp(keyCode: code))
            XCTAssertFalse(gate.keyUp(keyCode: code))
        }
    }

    func testHeldKeyFromBeforeThePromptDoesNothing() {
        var gate = ExternalPanelLinkKeyGate()
        gate.keyDown(keyCode: 36, isRepeat: true, cancels: true)
        gate.keyDown(keyCode: 36, isRepeat: true, cancels: true)
        XCTAssertFalse(gate.keyUp(keyCode: 36))
        XCTAssertFalse(gate.keyUp(keyCode: 53))
    }

    func testHoldingReturnCancelsOnceOnRelease() {
        var gate = ExternalPanelLinkKeyGate()
        gate.keyDown(keyCode: 36, isRepeat: false, cancels: true)
        for _ in 0..<30 { gate.keyDown(keyCode: 36, isRepeat: true, cancels: true) }
        XCTAssertTrue(gate.keyUp(keyCode: 36))
        XCTAssertFalse(gate.keyUp(keyCode: 36))
    }

    func testOtherAndInterleavedKeysDoNotCancel() {
        var gate = ExternalPanelLinkKeyGate()
        for code: UInt16 in [49, 48, 0] { // Space, Tab, A
            gate.keyDown(keyCode: code, isRepeat: false, cancels: false)
            XCTAssertFalse(gate.keyUp(keyCode: code))
        }
        gate.keyDown(keyCode: 53, isRepeat: false, cancels: true)
        gate.keyDown(keyCode: 0, isRepeat: false, cancels: false)
        XCTAssertFalse(gate.keyUp(keyCode: 53))
    }

    func testWhichPressesCancel() {
        XCTAssertTrue(cancels(36, "\r"))
        XCTAssertTrue(cancels(76, "\u{3}"))
        XCTAssertTrue(cancels(53, "\u{1b}"))
        XCTAssertTrue(cancels(36, "\r", [.shift]))
        XCTAssertTrue(cancels(13, "w", [.command]))
        XCTAssertTrue(cancels(47, ".", [.command]))
        XCTAssertTrue(cancels(99, "W", [.command, .shift]))   // by character, any layout
        XCTAssertFalse(cancels(36, "\r", [.command]))
        XCTAssertFalse(cancels(53, "\u{1b}", [.option]))
        XCTAssertFalse(cancels(36, "\r", [.control]))
        XCTAssertFalse(cancels(13, "w", [.command, .option]))
        XCTAssertFalse(cancels(12, "q", [.command]))
        XCTAssertFalse(cancels(4, "h", [.command]))
        XCTAssertFalse(cancels(13, "w"))
        XCTAssertFalse(cancels(49, " "))
        XCTAssertFalse(cancels(48, "\t"))
    }
}

@MainActor
final class ExternalPanelLinkWindowKeyTests: XCTestCase {
    // c11LogicTests has no host app; windows need the shared application.
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ chars: String,
                     repeating: Bool = false, flags: NSEvent.ModifierFlags = [], window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: repeating, keyCode: code)!
    }

    private func makeWindow() -> ExternalPanelLinkWindow {
        let window = ExternalPanelLinkWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                             styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.takesKeyFocus = true
        return window
    }

    /// Key only for a prompt shown while another app was active; never main.
    func testPromptBecomesKeyOnlyWhenShownFromAnotherApp() {
        let window = makeWindow()
        XCTAssertTrue(window.canBecomeKey)
        window.takesKeyFocus = false
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
    }

    func testReturnAndEscapeCancelOnKeyUpThroughSendEvent() {
        for (code, chars) in [(UInt16(36), "\r"), (53, "\u{1b}"), (76, "\u{3}")] {
            let window = makeWindow()
            var cancels = 0
            window.onCancelKey = { cancels += 1 }
            window.sendEvent(key(.keyDown, code, chars, window: window))
            XCTAssertEqual(cancels, 0, "key-down alone must not cancel")
            window.sendEvent(key(.keyDown, code, chars, repeating: true, window: window))
            window.sendEvent(key(.keyUp, code, chars, window: window))
            XCTAssertEqual(cancels, 1)
            window.sendEvent(key(.keyUp, code, chars, window: window))
            XCTAssertEqual(cancels, 1)
        }
    }

    /// Command-W and Command-period cancel; the key-up may arrive only through
    /// the presenter's monitor, which calls noteKeyUp. Other chords never do.
    func testCommandWAndPeriodCancelOtherChordsDoNot() {
        for (code, chars, expected) in [(UInt16(13), "w", 1), (47, ".", 1), (12, "q", 0), (4, "h", 0), (17, "t", 0)] {
            let window = makeWindow()
            var cancels = 0
            window.onCancelKey = { cancels += 1 }
            window.sendEvent(key(.keyDown, code, chars, flags: [.command], window: window))
            window.noteKeyUp(key(.keyUp, code, chars, flags: [.command], window: window))
            window.sendEvent(key(.keyUp, code, chars, flags: [.command], window: window))
            XCTAssertEqual(cancels, expected, chars)
        }
    }

    /// Grok review: the key-equivalent path while the prompt is key. Command-W
    /// and Command-period cancel once on key-up; Return through
    /// performKeyEquivalent never fires the default button; other chords are
    /// claimed and do nothing.
    func testWhileKeyChordsAreClaimedAndOnlyCancelChordsCancel() throws {
        final class Recorder: NSObject { var fired = 0; @objc func fire(_ sender: Any?) { fired += 1 } }
        let window = makeWindow()
        let recorder = Recorder()
        let button = NSButton(title: "Cancel", target: recorder, action: #selector(Recorder.fire(_:)))
        button.keyEquivalent = "\r"
        window.contentView?.addSubview(button)
        window.defaultButtonCell = button.cell as? NSButtonCell
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try XCTSkipUnless(window.isKeyWindow, "the runner could not make the prompt key")
        var cancels = 0
        window.onCancelKey = { cancels += 1 }
        XCTAssertTrue(window.performKeyEquivalent(with: key(.keyDown, 36, "\r", window: window)))
        XCTAssertEqual(recorder.fired, 0)
        for (code, chars) in [(UInt16(12), "q"), (4, "h"), (17, "t")] {
            XCTAssertTrue(window.performKeyEquivalent(with: key(.keyDown, code, chars, flags: [.command], window: window)))
            window.noteKeyUp(key(.keyUp, code, chars, flags: [.command], window: window))
        }
        XCTAssertEqual(cancels, 0)
        for (code, chars) in [(UInt16(13), "w"), (47, ".")] {
            XCTAssertTrue(window.performKeyEquivalent(with: key(.keyDown, code, chars, flags: [.command], window: window)))
            XCTAssertTrue(window.performKeyEquivalent(with: key(.keyDown, code, chars, repeating: true, flags: [.command], window: window)))
            window.noteKeyUp(key(.keyUp, code, chars, flags: [.command], window: window))
            window.sendEvent(key(.keyUp, code, chars, flags: [.command], window: window))
        }
        XCTAssertEqual(cancels, 2)
        XCTAssertEqual(recorder.fired, 0)
    }

    func testRepeatOrReleaseWithoutFreshPressDoesNotCancel() {
        let window = makeWindow()
        var cancels = 0
        window.onCancelKey = { cancels += 1 }
        window.sendEvent(key(.keyDown, 36, "\r", repeating: true, window: window))
        window.sendEvent(key(.keyUp, 36, "\r", window: window))
        window.sendEvent(key(.keyDown, 36, "\r", flags: [.command], window: window))
        window.sendEvent(key(.keyUp, 36, "\r", window: window))
        XCTAssertEqual(cancels, 0)
    }

    /// The default button's Return must never fire on key-down: that path would
    /// close the prompt mid-press and hand autorepeat to the window behind.
    func testKeyEquivalentsNeverReachTheDefaultButton() {
        final class Recorder: NSObject { var fired = 0; @objc func fire(_ sender: Any?) { fired += 1 } }
        let window = makeWindow()
        let recorder = Recorder()
        let button = NSButton(title: "Cancel", target: recorder, action: #selector(Recorder.fire(_:)))
        button.keyEquivalent = "\r"
        window.contentView?.addSubview(button)
        window.defaultButtonCell = button.cell as? NSButtonCell
        // Not key: the prompt claims nothing, so a terminal's key equivalents pass by.
        XCTAssertFalse(window.performKeyEquivalent(with: key(.keyDown, 36, "\r", window: window)))
        window.sendEvent(key(.keyDown, 36, "\r", window: window))
        window.sendEvent(key(.keyDown, 49, " ", window: window))
        window.sendEvent(key(.keyDown, 48, "\t", window: window))
        XCTAssertEqual(recorder.fired, 0)
    }
}

@MainActor
final class ExternalPanelLinkPresenterKeyTests: XCTestCase {
    // c11LogicTests has no host app; windows need the shared application.
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ chars: String, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    /// C11-565 review: dismissing never moves key focus. With the operator in
    /// another window while the prompt is up, cancel and expiry leave key there.
    func testDismissalLeavesKeyWhereTheOperatorPutIt() throws {
        let target = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        // Nonactivating panels can take key in the inactive bare runner, where
        // an ordinary NSWindow cannot; the restore bug is the same either way.
        func window() -> NSWindow {
            let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
            (w as? NSPanel)?.becomesKeyOnlyIfNeeded = false
            w.isReleasedWhenClosed = false
            return w
        }
        let first = window(), second = window()
        defer { first.orderOut(nil); second.orderOut(nil) }
        for viaExpiry in [false, true] {
            first.makeKeyAndOrderFront(nil)
            let presenter = ExternalPanelLinkPresenter(
                resolve: { ExternalPanelLinkDestination(target: $0, workspaceID: target, workspaceTitle: "W", panelTitle: "P") },
                open: { _ in XCTFail("nothing opens"); return true })
            presenter.receive("c11://panel/\(target.uuidString)", expiresAt: viaExpiry ? ProcessInfo.processInfo.systemUptime + 0.5 : nil)
            let prompt = try XCTUnwrap(presenter.presentedWindow)
            second.makeKeyAndOrderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            // isKeyWindow, not NSApp.keyWindow: the latter is nil while the
            // runner is inactive, which would make this check vacuous.
            try XCTSkipUnless(second.isKeyWindow, "the runner could not make a window key")
            if viaExpiry {
                let deadline = Date().addingTimeInterval(10) // the prompt expires at 0.5 s; only a hang reaches this
                while presenter.isPresenting, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            } else {
                prompt.performClose(nil)
            }
            XCTAssertFalse(presenter.isPresenting)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertTrue(second.isKeyWindow, "viaExpiry=\(viaExpiry)")
            XCTAssertFalse(first.isKeyWindow, "viaExpiry=\(viaExpiry)")
            RunLoop.main.run(until: Date().addingTimeInterval(2.1)) // past the cooldown
        }
    }

    /// Grok review: switching to c11 while a from-another-app prompt is up
    /// makes it click-only and takes key off it; the prompt stays up.
    func testActivationMakesThePromptClickOnly() throws {
        let target = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let presenter = ExternalPanelLinkPresenter(
            resolve: { ExternalPanelLinkDestination(target: $0, workspaceID: target, workspaceTitle: "W", panelTitle: "P") },
            open: { _ in XCTFail("nothing opens"); return true })
        presenter.receive("c11://panel/\(target.uuidString)")
        let prompt = try XCTUnwrap(presenter.presentedWindow)
        defer { prompt.performClose(nil) }
        // Force the from-another-app shape regardless of the runner's activation.
        prompt.takesKeyFocus = true
        prompt.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(prompt.takesKeyFocus)
        XCTAssertFalse(prompt.canBecomeKey)
        XCTAssertFalse(prompt.isKeyWindow)
        XCTAssertTrue(presenter.isPresenting)
        XCTAssertTrue(prompt.isVisible)
    }

    /// C11-565 acceptance 1 and 2: Return and Escape cancel a live prompt;
    /// no key, including Return, Space and Tab after arming, confirms it.
    func testKeysCancelThePromptAndNeverConfirm() throws {
        let target = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        for (code, chars) in [(UInt16(36), "\r"), (53, "\u{1b}")] {
            var opened = 0
            let presenter = ExternalPanelLinkPresenter(
                resolve: { ExternalPanelLinkDestination(target: $0, workspaceID: target, workspaceTitle: "W", panelTitle: "P") },
                open: { _ in opened += 1; return true })
            let wasActive = NSApp.isActive
            presenter.receive("c11://panel/\(target.uuidString)")
            let window = try XCTUnwrap(presenter.presentedWindow)
            XCTAssertTrue(presenter.isPresenting)
            // Decided once at presentation; the bare runner's activation can move after.
            XCTAssertEqual(window.takesKeyFocus, !wasActive)
            RunLoop.main.run(until: Date().addingTimeInterval(1.0)) // past the arming delay
            for (other, otherChars) in [(UInt16(49), " "), (48, "\t")] {
                window.sendEvent(key(.keyDown, other, otherChars, window: window))
                window.sendEvent(key(.keyUp, other, otherChars, window: window))
            }
            XCTAssertTrue(presenter.isPresenting)
            window.sendEvent(key(.keyDown, code, chars, window: window))
            XCTAssertTrue(presenter.isPresenting, "cancel waits for key-up")
            window.sendEvent(key(.keyUp, code, chars, window: window))
            XCTAssertFalse(presenter.isPresenting)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(opened, 0)
        }
    }
}

/// C11H-365 (N4): a markdown status pill's link follows the mail drawer's
/// rule. Any agent can write a pill, including one on a linked machine through
/// the relay, so a `file:`, `ssh:`, Settings or app-scheme link opens nothing;
/// c11 panel links and plain web links still open. Fails with the rule
/// widened to every scheme.
final class SidebarStatusLinkRuleTests: XCTestCase {
    func testOnlyPanelAndWebLinksOpen() throws {
        let refused = ["file:///System/Applications/Calculator.app", "ssh://studio", "shortcuts://run-shortcut?name=x",
                       "x-apple.systempreferences:com.apple.preference.security", "someapp://open?x=1",
                       "javascript:alert(1)", "http://user:pw@example.com/"]
        for href in refused {
            let url = try XCTUnwrap(URL(string: href), href)
            XCTAssertEqual(SidebarStatusLinkRule.decision(for: url), .refused, "\(href) must open nothing")
        }
        for href in ["https://github.com/Stage-11-Agentics/c11/pull/1", "http://127.0.0.1:18080/n4"] {
            XCTAssertEqual(SidebarStatusLinkRule.decision(for: try XCTUnwrap(URL(string: href))), .web, href)
        }
        let scheme = try XCTUnwrap(PanelLinkFormat.acceptedSchemes.first)
        XCTAssertEqual(SidebarStatusLinkRule.decision(for: try XCTUnwrap(URL(string: "\(scheme)://panel/123"))), .panelLink)
    }
}
