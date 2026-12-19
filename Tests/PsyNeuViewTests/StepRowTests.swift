import AppKit
import SwiftUI
import XCTest
@testable import PsyNeuView

/// A step's note on the starting window is never cut off (#153): one too
/// long to sit beside the step's name drops to its own line under the row.
@MainActor
final class StepRowTests: XCTestCase {

    /// The width the starting window gives the checklist (StartingView).
    private let windowWidth: CGFloat = 460

    /// The longest note the app writes: an environment reused from another
    /// PsyNeuView, named by its folder when it has no version stamp. A long
    /// prerelease name stands in for the worst case.
    private var longestNote: String {
        let tree = URL(fileURLWithPath: "/nowhere/psyneuview-0.6.30-rc12.dev20261219+g1a2b3c4d")
        return InstallProgressView.skippedNote("reused from \(EnvironmentCarry.describe(tree: tree))")
    }

    private func height(title: String, note: String, width: CGFloat) -> CGFloat {
        let row = StepRow(
            icon: Image(systemName: "minus.circle"), title: title, titleStyle: .secondary,
            note: note, noteStyle: AnyShapeStyle(.secondary))
            .frame(width: width)
        let host = NSHostingView(rootView: row)
        host.layout()
        return host.fittingSize.height
    }

    func testTheReusedEnvironmentNoteNamesTheVersion() {
        XCTAssertEqual(
            longestNote, "skipped — reused from PsyNeuView 0.6.30-rc12.dev20261219+g1a2b3c4d")
    }

    func testAShortNoteStaysBesideTheName() {
        let oneLine = height(title: "Set up Python", note: "0:02", width: windowWidth)
        let noNote = height(title: "Set up Python", note: "", width: windowWidth)
        XCTAssertEqual(oneLine, noNote, accuracy: 1)
    }

    func testTheLongestNoteDropsUnderTheRowInsteadOfBeingCut() {
        let title = ProgressStep.createEnvironment.title
        let short = height(title: title, note: "0:02", width: windowWidth)
        let long = height(title: title, note: longestNote, width: windowWidth)
        // A second line, not one clipped line.
        XCTAssertGreaterThan(long, short * 1.6)
    }

    func testTheSameNoteStaysBesideTheNameWhenThereIsRoom() {
        let title = ProgressStep.createEnvironment.title
        let short = height(title: title, note: "0:02", width: 1200)
        let long = height(title: title, note: longestNote, width: 1200)
        XCTAssertEqual(long, short, accuracy: 1)
    }

    func testANoteLongerThanTheWindowWrapsRatherThanClips() {
        let title = ProgressStep.installPackages.title
        let note = InstallProgressView.skippedNote(String(repeating: "a very long reason ", count: 8))
        let below = height(title: title, note: longestNote, width: windowWidth)
        let wrapped = height(title: title, note: note, width: windowWidth)
        XCTAssertGreaterThan(wrapped, below)
    }
}
