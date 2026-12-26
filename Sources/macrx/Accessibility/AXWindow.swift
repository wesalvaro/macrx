import AppKit
import ApplicationServices
import MacrxCore

/// Private but long-stable AX symbol that maps a window element to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ out: UnsafeMutablePointer<CGWindowID>) -> AXError

extension AXError: @retroactive Error {}

extension AXUIElement {
    func attribute<T>(_ name: String, as type: T.Type = T.self) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// Like `attribute(_:)` but reports why a read failed, so callers can tell a dead element
    /// from an app that is merely not answering (asleep, hung, busy).
    func attributeResult<T>(_ name: String, as type: T.Type = T.self) -> Result<T?, AXError> {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(self, name as CFString, &value)
        return err == .success ? .success(value as? T) : .failure(err)
    }

    func setAttribute(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, name as CFString, value) == .success
    }

    var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(self, &p)
        return p
    }

    var cgWindowID: CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(self, &id) == .success, id != 0 else { return nil }
        return id
    }
}

/// A window of another application, addressed through the Accessibility API.
struct AXWindow: Hashable {
    let element: AXUIElement
    let id: WindowID

    init?(element: AXUIElement) {
        guard let cg = element.cgWindowID else { return nil }
        self.element = element
        self.id = WindowID(pid: element.pid, cgID: cg)
    }

    static func == (a: AXWindow, b: AXWindow) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    // MARK: Attributes

    var title: String { element.attribute(kAXTitleAttribute) ?? "" }
    var role: String { element.attribute(kAXRoleAttribute) ?? "" }
    var subrole: String { element.attribute(kAXSubroleAttribute) ?? "" }
    var isMinimized: Bool { element.attribute(kAXMinimizedAttribute) ?? false }
    var isStandard: Bool { role == kAXWindowRole && subrole == kAXStandardWindowSubrole }

    /// `true` if the window sits at the normal document level (`kCGNormalWindowLevel`).
    /// Popups, hover cards, tooltips and HUDs live at higher levels even when their AX
    /// subrole claims they are standard windows (e.g. Chrome's tab preview card), so this
    /// is the reliable tell for "a real window". Unknown to the window server → `false`.
    var isNormalLevel: Bool {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id.cgID) as? [[String: Any]],
              let info = list.first,
              let layer = info[kCGWindowLayer as String] as? Int
        else { return false }
        return layer == kCGNormalWindowLevel
    }

    /// `true` if the window is attached as a child of another window (`NSWindow.addChildWindow`)
    /// in WindowServer. Child windows share their parent's ordering group and move with it, so
    /// they cannot be tiled or z-ordered independently (e.g. Android Emulator's side toolbar).
    var isAttachedChild: Bool {
        SkyLight.parentWindow(of: id.cgID) != nil
    }

    /// `false` for fixed-size windows (Calculator, many utility windows).
    var isResizable: Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success else { return true }
        return settable.boolValue
    }

    var frame: CGRect? {
        guard let posV: AXValue = element.attribute(kAXPositionAttribute),
              let sizeV: AXValue = element.attribute(kAXSizeAttribute)
        else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posV, .cgPoint, &p)
        AXValueGetValue(sizeV, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    /// Runs `body` with `AXEnhancedUserInterface` temporarily disabled on the owning app when
    /// it is currently enabled. Apps such as Spotify / Electron / CEF animate or clamp/drop AX
    /// position and size writes while `AXEnhancedUserInterface` is true.
    private func withoutEnhancedUI<T>(_ body: () -> T) -> T {
        let app = AXUIElementCreateApplication(id.pid)
        let attr = "AXEnhancedUserInterface"
        let wasEnhanced = app.attribute(attr, as: Bool.self) == true
        if wasEnhanced { _ = app.setAttribute(attr, kCFBooleanFalse) }
        defer {
            if wasEnhanced { _ = app.setAttribute(attr, kCFBooleanTrue) }
        }
        return body()
    }

    /// Applies `rect` (AX coordinates). When shrinking on either axis (e.g. moving across
    /// differently-oriented displays like 4K landscape ↔ QHD portrait), shrinks to the
    /// intersection size first so the window fits on both the source and target displays before
    /// repositioning and expanding to `rect.size`, then repeats if either attribute was clamped.
    @discardableResult
    func setFrame(_ rect: CGRect) -> Bool {
        withoutEnhancedUI {
            var p = rect.origin, s = rect.size
            guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) else { return false }
            if let cur = frame {
                if cur.width > rect.width + 2 || cur.height > rect.height + 2 {
                    var pre = CGSize(width: min(cur.width, rect.width), height: min(cur.height, rect.height))
                    if let preV = AXValueCreate(.cgSize, &pre) {
                        _ = element.setAttribute(kAXSizeAttribute, preV)
                    }
                }
            } else {
                _ = element.setAttribute(kAXSizeAttribute, sv)
            }
            let okPos = element.setAttribute(kAXPositionAttribute, pv)
            let okSize = element.setAttribute(kAXSizeAttribute, sv)
            if let f = frame,
               abs(f.minX - rect.minX) > 2 || abs(f.minY - rect.minY) > 2
                || abs(f.width - rect.width) > 2 || abs(f.height - rect.height) > 2 {
                _ = element.setAttribute(kAXPositionAttribute, pv)
                _ = element.setAttribute(kAXSizeAttribute, sv)
            }
            return okPos && okSize
        }
    }

    func setPosition(_ p: CGPoint) {
        withoutEnhancedUI {
            var p = p
            if let pv = AXValueCreate(.cgPoint, &p) { _ = element.setAttribute(kAXPositionAttribute, pv) }
        }
    }

    // MARK: Actions

    /// Raise and make this the app's key window.
    func raise() {
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        // Main + focused: needed for the app to switch its key window to this one
        // (raising alone only reorders).
        makeKey()
    }

    /// Make this the app's key/main window without raising it above higher windows (such as floating windows).
    func makeKey() {
        _ = element.setAttribute(kAXMainAttribute, kCFBooleanTrue)
        _ = element.setAttribute(kAXFocusedAttribute, kCFBooleanTrue)
    }

    /// Z-order only: bring to the front of its layer without touching key/main state.
    func orderFront() {
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    func unminimize() {
        _ = element.setAttribute(kAXMinimizedAttribute, kCFBooleanFalse)
    }

    /// Presses the window's standard close button (`kAXCloseButtonAttribute`).
    @discardableResult
    func close() -> Bool {
        guard let btn: AXUIElement = element.attribute(kAXCloseButtonAttribute) else { return false }
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }
}
