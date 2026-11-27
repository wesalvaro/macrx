import Testing
import Foundation
@testable import MacrxCore

@Suite struct WorkspaceModelTests {
    let d1 = Display(id: DisplayID(1), frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
    let d2 = Display(id: DisplayID(2), frame: CGRect(x: 1000, y: 0, width: 1000, height: 800))

    @Test func InitialDisplaysGetWorkspaces() {
        let m = WorkspaceModel(displays: [d1, d2])
        #expect(m.visibleWorkspace(on: d1.id)?.id == 0)
        #expect(m.visibleWorkspace(on: d2.id)?.id == 1)
        #expect(m.focusedDisplay == d1.id)
    }

    @Test func FirstWorkspaceIDIsConfigurable() {
        var m = WorkspaceModel(displays: [d1, d2], firstWorkspaceID: 1)
        #expect(m.visibleWorkspace(on: d1.id)?.id == 1)
        #expect(m.visibleWorkspace(on: d2.id)?.id == 2)
        // Changing it later only affects workspaces created from then on.
        m.firstWorkspaceID = 10
        let d3 = Display(id: DisplayID(3), frame: CGRect(x: 2000, y: 0, width: 1000, height: 800))
        m.setDisplays([d1, d2, d3])
        #expect(m.visibleWorkspace(on: d1.id)?.id == 1)
        #expect(m.visibleWorkspace(on: d3.id)?.id == 10)
    }

    @Test func AddToWorkspaceRestoresPlacement() {
        var m = WorkspaceModel(displays: [d1])
        // Workspace 1: w1 and w2 stacked; then switch to workspace 0 with w3 focused.
        m.focusWorkspace(1)
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        m.focusWorkspace(0)
        m.add(w(3)); m.setFocused(w(3))
        // w2 vanishes (AX hiccup) and comes back: it must return to workspace 1 next to w1,
        // without touching the visible workspace or focus.
        m.remove(w(2))
        m.add(w(2), toWorkspace: 1, near: w(1))
        #expect(m.workspace(containing: w(2))?.id == 1)
        #expect(m.workspace(1)!.tree.stack(containing: w(1))?.windows.contains(w(2)) == true)
        #expect(m.visibleWorkspace(on: d1.id)?.id == 0)
        #expect(m.focused == w(3))
    }

    @Test func AddToWorkspaceCreatesMissingWorkspace() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        #expect(m.workspace(5) == nil)
        m.add(w(2), toWorkspace: 5, near: w(9), floating: true)
        #expect(m.workspace(5)?.displayID == d1.id)
        #expect(m.workspace(5)!.floating.contains(w(2)))
        #expect(m.visibleWorkspace(on: d1.id)?.id == 0)
    }

    @Test func AddStacksOnFocused() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        m.add(w(3))
        let ws = m.visibleWorkspace(on: d1.id)!
        #expect(ws.tree.root!.windows == [w(1), w(2), w(3)])
        #expect(ws.tree.root!.topWindow == w(3))
    }

    @Test func FocusWorkspaceCreatesOnFocusedDisplayAndSwitches() {
        var m = WorkspaceModel(displays: [d1, d2])
        m.add(w(1)); m.setFocused(w(1))
        let r26 = m.focusWorkspace(3)
        #expect(r26 == nil)
        #expect(m.visibleWorkspace(on: d1.id)?.id == 3)
        #expect(!(m.isVisible(0)))
        #expect(m.isVisible(1))
        // Switching back restores focus to w1.
        let r27 = m.focusWorkspace(0)
        #expect(r27 == w(1))
        // Focusing workspace 1 (owned by d2) moves focus to d2 without moving the workspace.
        m.focusWorkspace(1)
        #expect(m.focusedDisplay == d2.id)
        #expect(m.workspace(1)?.displayID == d2.id)
        #expect(m.isVisible(0))
    }

    @Test func MoveWindowToWorkspace() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        let replacement = m.moveWindow(w(2), toWorkspace: 5)
        #expect(replacement == w(1))
        #expect(m.workspace(containing: w(2))?.id == 5)
        #expect(m.workspace(5)?.displayID == d1.id)
        #expect(!(m.isVisible(5)))
        #expect(m.workspace(5)?.focused == w(2))
    }

    @Test func MoveWindowToDisplayInsertsAtNearEdge() {
        var m = WorkspaceModel(displays: [d1, d2])
        m.setFocusedDisplay(d2.id)
        m.add(w(9)); m.setFocused(w(9))
        m.setFocusedDisplay(d1.id)
        m.add(w(1)); m.setFocused(w(1))
        let r28 = m.moveWindow(w(1), toDisplay: .right)
        #expect(r28)
        let ws2 = m.visibleWorkspace(on: d2.id)!
        #expect(ws2.tree.root!.orientation == .horizontal)
        #expect(ws2.tree.root!.children[0].windows == [w(1)])   // near (left) edge
        #expect(ws2.tree.root!.children[1].windows == [w(9)])
        #expect(m.visibleWorkspace(on: d1.id)!.isEmpty)
        let r29 = m.moveWindow(w(1), toDisplay: .right)
        #expect(!r29)
    }

    @Test func DisplayRemovalMigratesWorkspaces() {
        var m = WorkspaceModel(displays: [d1, d2])
        m.add(w(1)); m.setFocused(w(1))
        m.setFocusedDisplay(d2.id)
        m.add(w(5)); m.setFocused(w(5))
        m.setDisplays([d1])
        #expect(m.workspace(1)?.displayID == d1.id)
        #expect(m.visibleWorkspace(on: d1.id)?.id == 0)
        #expect(m.focusedDisplay == d1.id)
        #expect(m.workspace(containing: w(5))?.id == 1)
    }

    @Test func EmptyWorkspaceIsUnpinnedWhenMovedToBackground() {
        var m = WorkspaceModel(displays: [d1, d2])
        // d1 starts on empty workspace 0; d2 starts on empty workspace 1.
        // While visible, both empty workspaces remain on their displays.
        #expect(m.workspace(0)?.displayID == d1.id)
        #expect(m.workspace(1)?.displayID == d2.id)

        // Switching d1 from empty workspace 0 to workspace 3 unpins workspace 0,
        // so d2 can now reuse workspace 0 on d2 (simultaneously unpinning empty workspace 1).
        m.focusWorkspace(3)
        #expect(m.workspace(0) == nil)
        m.setFocusedDisplay(d2.id)
        m.focusWorkspace(0)
        #expect(m.workspace(0)?.displayID == d2.id)
        #expect(m.visibleWorkspace(on: d2.id)?.id == 0)
        #expect(m.workspace(1) == nil)

        // Adding a window to workspace 0 and removing it keeps workspace 0 on d2 while visible,
        // then unpins it once d2 switches away.
        m.add(w(1)); m.setFocused(w(1))
        m.remove(w(1))
        #expect(m.workspace(0)?.displayID == d2.id)
        #expect(m.visibleWorkspace(on: d2.id)?.id == 0)
        m.focusWorkspace(2)
        #expect(m.workspace(0) == nil)
    }

    @Test func RemoveFocusedSuggestsReplacement() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        let r30 = m.remove(w(2))
        #expect(r30 == w(1))
        #expect(m.focused == w(1))
        let r31 = m.remove(w(1))
        #expect(r31 == nil)
        #expect(m.focused == nil)
    }

    @Test func FloatingAndFullscreenToggles() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        m.toggleFloating(w(2))
        #expect(m.workspace(0)!.floating.contains(w(2)))
        #expect(m.workspace(0)!.tree.allWindows == [w(1)])
        m.toggleFloating(w(2))
        #expect(m.workspace(0)!.tree.allWindows == [w(1), w(2)])
        m.toggleFullscreen(w(1))
        #expect(m.workspace(0)!.fullscreen == w(1))
        m.remove(w(1))
        #expect(m.workspace(0)!.fullscreen == nil)
    }

    @Test func MoveWorkspaceSwapsDisplays() {
        var m = WorkspaceModel(displays: [d1, d2])
        m.add(w(1)); m.setFocused(w(1))              // ws0 on d1
        let moved = m.moveFocusedWorkspace(toDisplay: .right)
        #expect(moved)
        #expect(m.workspace(0)?.displayID == d2.id)
        #expect(m.workspace(1)?.displayID == d1.id)
        #expect(m.visibleWorkspace(on: d2.id)?.id == 0)
        #expect(m.visibleWorkspace(on: d1.id)?.id == 1)
        #expect(m.focusedDisplay == d2.id)
        let again = m.moveFocusedWorkspace(toDisplay: .right)
        #expect(!again)
    }

    @Test func VisibleForegroundExcludesOtherWorkspacesAndHiddenStackMembers() {
        var m = WorkspaceModel(displays: [d1, d2])
        // Workspace 0 on d1: w1 and w2 stacked (w2 on top), plus w3 floating.
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2)); m.setFocused(w(2))
        m.add(w(3), floating: true)
        #expect(m.isVisibleForeground(w(2)))
        #expect(!m.isVisibleForeground(w(1)))
        #expect(m.isVisibleForeground(w(3)))

        // Fullscreen on w2 hides other tiled stack tops on that workspace, keeping floating windows.
        m.update(0) { _ = $0.tree.move(w(1), .right, in: d1.frame) }
        #expect(m.isVisibleForeground(w(1)))
        #expect(m.isVisibleForeground(w(2)))
        m.toggleFullscreen(w(2))
        #expect(m.isVisibleForeground(w(2)))
        #expect(!m.isVisibleForeground(w(1)))
        #expect(m.isVisibleForeground(w(3)))
        m.toggleFullscreen(w(2))

        // Switching d1 to workspace 4 puts workspace 0 in the background: none of its windows
        // are visible-foreground anymore, so mouse hover must ignore them.
        m.focusWorkspace(4)
        #expect(!m.isVisibleForeground(w(1)))
        #expect(!m.isVisibleForeground(w(2)))
        #expect(!m.isVisibleForeground(w(3)))
    }

    @Test func UndockAndStaggeredRedockRestoresWorkspacesToPreferredDisplays() {
        let wide = Display(id: DisplayID(5), frame: CGRect(x: 0, y: 30, width: 3840, height: 2130))
        let portrait = Display(id: DisplayID(3), frame: CGRect(x: -1440, y: -292, width: 1440, height: 2530))
        let builtin = Display(id: DisplayID(1), frame: CGRect(x: 0, y: 38, width: 1512, height: 944))

        var m = WorkspaceModel(displays: [wide, portrait])
        // Put w1 on ws0 (wide), w2 on ws2 (wide), and w3 on ws1 (portrait).
        m.add(w(1)); m.setFocused(w(1))
        m.focusWorkspace(2)
        m.add(w(2)); m.setFocused(w(2))
        m.setFocusedDisplay(portrait.id)
        m.add(w(3)); m.setFocused(w(3))

        #expect(m.workspace(0)?.displayID == DisplayID(5))
        #expect(m.workspace(2)?.displayID == DisplayID(5))
        #expect(m.workspace(1)?.displayID == DisplayID(3))

        // Undock to the built-in display alone.
        m.setDisplays([builtin])
        #expect(m.workspace(0)?.displayID == DisplayID(1))
        #expect(m.workspace(1)?.displayID == DisplayID(1))
        #expect(m.workspace(2)?.displayID == DisplayID(1))

        // Re-dock: macOS brings up the portrait monitor first (and swaps its CGDirectDisplayID to 5!),
        // then 1 second later brings up the 4K monitor with CGDirectDisplayID 3.
        let portraitSwapped = Display(id: DisplayID(5), frame: CGRect(x: 0, y: 30, width: 1440, height: 2530))
        let wideSwapped = Display(id: DisplayID(3), frame: CGRect(x: 0, y: 30, width: 3840, height: 2130))
        let portraitShifted = Display(id: DisplayID(5), frame: CGRect(x: -1440, y: -292, width: 1440, height: 2530))

        m.setDisplays([portraitSwapped])
        m.setDisplays([wideSwapped, portraitShifted])

        #expect(m.workspace(0)?.displayID == DisplayID(3))
        #expect(m.workspace(2)?.displayID == DisplayID(3))
        #expect(m.workspace(1)?.displayID == DisplayID(5))
        #expect(m.visibleWorkspace(on: DisplayID(5))?.id == 1)
        #expect(m.visibleWorkspace(on: DisplayID(3))?.id == 2 || m.visibleWorkspace(on: DisplayID(3))?.id == 0)
    }

    @Test func TransientResolutionsAndLidOpenStaggeredRedockPreserveDisplayAffinity() {
        let wide = Display(id: DisplayID(3), frame: CGRect(x: 0, y: 30, width: 3840, height: 2130), uuid: "UUID-WIDE")
        let portrait = Display(id: DisplayID(5), frame: CGRect(x: -1440, y: -292, width: 1440, height: 2530), uuid: "UUID-PORTRAIT")

        var m = WorkspaceModel(displays: [wide, portrait])
        // Put w1 on ws0 (wide), w2 on ws2 (wide), w4 on ws4 (wide), and w3 on ws1 (portrait).
        m.add(w(1)); m.setFocused(w(1))
        m.focusWorkspace(2)
        m.add(w(2)); m.setFocused(w(2))
        m.focusWorkspace(4)
        m.add(w(4)); m.setFocused(w(4))
        m.setFocusedDisplay(portrait.id)
        m.add(w(3)); m.setFocused(w(3))

        // 1. Transient wake with lid open and wrong scaling/rotation on both external monitors.
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084), uuid: "UUID-BUILTIN"),
            Display(id: DisplayID(3), frame: CGRect(x: -1920, y: 30, width: 1920, height: 1050), uuid: "UUID-WIDE"),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: 30, width: 2560, height: 1410), uuid: "UUID-PORTRAIT"),
        ])
        #expect(m.workspace(0)?.displayID == DisplayID(3))
        #expect(m.workspace(2)?.displayID == DisplayID(3))
        #expect(m.workspace(4)?.displayID == DisplayID(3))
        #expect(m.workspace(1)?.displayID == DisplayID(5))

        // 2. Fully undocked to built-in display alone.
        m.setDisplays([Display(id: DisplayID(1), frame: CGRect(x: 0, y: 39, width: 2056, height: 1290), uuid: "UUID-BUILTIN")])
        #expect(m.workspace(0)?.displayID == DisplayID(1))
        #expect(m.workspace(1)?.displayID == DisplayID(1))
        #expect(m.workspace(2)?.displayID == DisplayID(1))
        #expect(m.workspace(4)?.displayID == DisplayID(1))

        // 3. Re-dock with lid still open: portrait wakes up before the 4K display (2 displays!).
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084), uuid: "UUID-BUILTIN"),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: -1120, width: 1440, height: 2530), uuid: "UUID-PORTRAIT"),
        ])
        #expect(m.workspace(1)?.displayID == DisplayID(5))
        // Wide workspaces stay on built-in temporarily, keeping UUID-WIDE affinity intact.
        #expect(m.workspace(0)?.preferredDisplayUUID == "UUID-WIDE")
        #expect(m.workspace(2)?.preferredDisplayUUID == "UUID-WIDE")
        #expect(m.workspace(4)?.preferredDisplayUUID == "UUID-WIDE")

        // 4. All 3 displays briefly appear with transient scaling/rotation.
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084), uuid: "UUID-BUILTIN"),
            Display(id: DisplayID(3), frame: CGRect(x: -1920, y: 30, width: 1920, height: 1050), uuid: "UUID-WIDE"),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: 30, width: 2560, height: 1410), uuid: "UUID-PORTRAIT"),
        ])
        #expect(m.workspace(0)?.displayID == DisplayID(3))
        #expect(m.workspace(2)?.displayID == DisplayID(3))
        #expect(m.workspace(4)?.displayID == DisplayID(3))
        #expect(m.workspace(1)?.displayID == DisplayID(5))

        // 5. Lid closes into clamshell mode.
        m.setDisplays([wide, portrait])
        #expect(m.workspace(0)?.displayID == DisplayID(3))
        #expect(m.workspace(2)?.displayID == DisplayID(3))
        #expect(m.workspace(4)?.displayID == DisplayID(3))
        #expect(m.workspace(1)?.displayID == DisplayID(5))
        #expect(Set(m.workspaces.keys) == [0, 1, 2, 4])
        #expect(m.visibleWorkspace(on: DisplayID(5))?.id == 1)
        #expect([0, 2, 4].contains(m.visibleWorkspace(on: DisplayID(3))?.id ?? -1))
    }

    @Test func SizeFallbackDoesNotOverwriteAffinityAcrossTransientMultiDisplayStates() {
        // Same staggered dock/undock sequence without hardware UUIDs.
        let wide = Display(id: DisplayID(3), frame: CGRect(x: 0, y: 30, width: 3840, height: 2130))
        let portrait = Display(id: DisplayID(5), frame: CGRect(x: -1440, y: -292, width: 1440, height: 2530))

        var m = WorkspaceModel(displays: [wide, portrait])
        m.add(w(1)); m.setFocused(w(1))
        m.focusWorkspace(2)
        m.add(w(2)); m.setFocused(w(2))
        m.setFocusedDisplay(portrait.id)
        m.add(w(3)); m.setFocused(w(3))

        // Transient wrong resolutions/rotation -> undock -> lid-open staggered re-dock -> clamshell.
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084)),
            Display(id: DisplayID(3), frame: CGRect(x: -1920, y: 30, width: 1920, height: 1050)),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: 30, width: 2560, height: 1410)),
        ])
        m.setDisplays([Display(id: DisplayID(1), frame: CGRect(x: 0, y: 39, width: 2056, height: 1290))])
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084)),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: -1120, width: 1440, height: 2530)),
        ])
        m.setDisplays([
            Display(id: DisplayID(1), frame: CGRect(x: 0, y: 33, width: 1728, height: 1084)),
            Display(id: DisplayID(3), frame: CGRect(x: -1920, y: 30, width: 1920, height: 1050)),
            Display(id: DisplayID(5), frame: CGRect(x: 1728, y: 30, width: 2560, height: 1410)),
        ])
        m.setDisplays([wide, portrait])

        #expect(m.workspace(0)?.displayID == DisplayID(3))
        #expect(m.workspace(2)?.displayID == DisplayID(3))
        #expect(m.workspace(1)?.displayID == DisplayID(5))
    }

    @Test func IdenticalResolutionMonitorsMatchByUUIDWhenDisplayIDsSwap() {
        let leftA = Display(id: DisplayID(2), frame: CGRect(x: 0, y: 30, width: 2560, height: 1410), uuid: "UUID-LEFT")
        let rightA = Display(id: DisplayID(4), frame: CGRect(x: 2560, y: 30, width: 2560, height: 1410), uuid: "UUID-RIGHT")

        var m = WorkspaceModel(displays: [leftA, rightA])
        m.add(w(1)); m.setFocused(w(1))
        m.setFocusedDisplay(rightA.id)
        m.add(w(2)); m.setFocused(w(2))

        // Undock to built-in, then re-dock with swapped CGDirectDisplayIDs and scaled resolution.
        m.setDisplays([Display(id: DisplayID(1), frame: CGRect(x: 0, y: 38, width: 1512, height: 944), uuid: "UUID-BUILTIN")])
        let leftB = Display(id: DisplayID(4), frame: CGRect(x: 0, y: 30, width: 3008, height: 1662), uuid: "UUID-LEFT")
        let rightB = Display(id: DisplayID(2), frame: CGRect(x: 3008, y: 30, width: 2560, height: 1410), uuid: "UUID-RIGHT")
        m.setDisplays([leftB, rightB])

        #expect(m.workspace(0)?.displayID == DisplayID(4))
        #expect(m.workspace(1)?.displayID == DisplayID(2))
    }

    @Test func FocusingWorkspaceWithOnlyFloatingWindowFocusesIt() {
        var m = WorkspaceModel(displays: [d1])
        m.add(w(1)); m.setFocused(w(1))
        m.add(w(2), floating: true)
        // Removing the last tiled window falls back to the remaining floating window.
        let replacement = m.remove(w(1))
        #expect(replacement == w(2))
        #expect(m.focused == w(2))
        // Switching away and back still focuses the floating window.
        m.focusWorkspace(1)
        #expect(m.focused == nil)
        let back = m.focusWorkspace(0)
        #expect(back == w(2))
        #expect(m.focused == w(2))
    }
}
