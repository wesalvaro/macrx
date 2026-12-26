import AppKit
import ApplicationServices

/// Window-server level focus via private SkyLight calls (the technique used by yabai and
/// alt-tab-macos). Needed because some apps (GLFW-based ones like kitty, among others)
/// ignore the Accessibility attributes that are supposed to switch their key window.
///
/// Symbols are resolved at runtime; if they're missing, `focus` returns `false` and
/// callers fall back to the Accessibility path.
enum SkyLight {
    private typealias SetFrontProcessFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    private typealias PostEventRecordFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias MainConnectionIDFn = @convention(c) () -> Int32
    private typealias WindowQueryWindowsFn = @convention(c) (Int32, CFArray, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias WindowQueryResultCopyWindowsFn = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias WindowIteratorAdvanceFn = @convention(c) (CFTypeRef) -> Bool
    private typealias WindowIteratorGetWindowIDFn = @convention(c) (CFTypeRef) -> CGWindowID
    private typealias WindowIteratorGetParentIDFn = @convention(c) (CFTypeRef) -> CGWindowID

    nonisolated(unsafe) private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let setFrontProcess: SetFrontProcessFn? = sym("_SLPSSetFrontProcessWithOptions")
    private static let postEventRecord: PostEventRecordFn? = sym("SLPSPostEventRecordTo")
    /// Deprecated Carbon API, unavailable to Swift directly but still exported by HIServices.
    private static let getProcessForPID: GetProcessForPIDFn? = sym("GetProcessForPID", global: true)
    private static let mainConnectionID: MainConnectionIDFn? = sym("SLSMainConnectionID")
    private static let windowQueryWindows: WindowQueryWindowsFn? = sym("SLSWindowQueryWindows")
    private static let windowQueryResultCopyWindows: WindowQueryResultCopyWindowsFn? = sym("SLSWindowQueryResultCopyWindows")
    private static let windowIteratorAdvance: WindowIteratorAdvanceFn? = sym("SLSWindowIteratorAdvance")
    private static let windowIteratorGetWindowID: WindowIteratorGetWindowIDFn? = sym("SLSWindowIteratorGetWindowID")
    private static let windowIteratorGetParentID: WindowIteratorGetParentIDFn? = sym("SLSWindowIteratorGetParentID")

    private static func sym<T>(_ name: String, global: Bool = false) -> T? {
        let h = global ? UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */ : handle
        guard let h, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    static var isAvailable: Bool { setFrontProcess != nil && postEventRecord != nil && getProcessForPID != nil }

    /// Makes `windowID` of `pid` the frontmost, key window.
    @discardableResult
    static func focus(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let setFrontProcess, let postEventRecord, let getProcessForPID else { return false }
        var psn = ProcessSerialNumber()
        guard getProcessForPID(pid, &psn) == noErr else { return false }
        let kCPSUserGenerated: UInt32 = 0x200
        guard setFrontProcess(&psn, windowID, kCPSUserGenerated) == .success else { return false }
        // Two synthetic window-server events (activate + make key) addressed to the window.
        for kind: UInt8 in [0x01, 0x02] {
            var bytes = [UInt8](repeating: 0, count: 0xF8)
            bytes[0x04] = 0xF8
            bytes[0x08] = kind
            bytes[0x3A] = 0x10
            var wid = windowID
            withUnsafeBytes(of: &wid) { src in
                for i in 0..<4 { bytes[0x3C + i] = src[i] }
            }
            for i in 0x20..<0x30 { bytes[i] = 0xFF }
            let err = bytes.withUnsafeMutableBufferPointer { postEventRecord(&psn, $0.baseAddress!) }
            if err != .success { log("SLPSPostEventRecordTo(\(kind)) → \(err.rawValue)") }
        }
        return true
    }

    /// Returns the WindowServer parent `CGWindowID` for each window in `windowIDs` that is attached
    /// as a child window (`NSWindow.addChildWindow`). Top-level windows (`parent == 0`) are omitted.
    static func parentWindows(of windowIDs: [CGWindowID]) -> [CGWindowID: CGWindowID] {
        guard !windowIDs.isEmpty,
              let mainConnectionID, let windowQueryWindows, let windowQueryResultCopyWindows,
              let windowIteratorAdvance, let windowIteratorGetWindowID, let windowIteratorGetParentID
        else { return [:] }
        let cid = mainConnectionID()
        let array = windowIDs.map { NSNumber(value: $0) } as CFArray
        guard let query = windowQueryWindows(cid, array, 0)?.takeRetainedValue(),
              let iter = windowQueryResultCopyWindows(query)?.takeRetainedValue()
        else { return [:] }
        var parents: [CGWindowID: CGWindowID] = [:]
        while windowIteratorAdvance(iter) {
            let wid = windowIteratorGetWindowID(iter)
            let parent = windowIteratorGetParentID(iter)
            if parent != 0, parent != wid {
                parents[wid] = parent
            }
        }
        return parents
    }

    /// The WindowServer parent of `windowID` if it is an attached child window, or `nil` for
    /// top-level windows (or when SkyLight query symbols are unavailable).
    static func parentWindow(of windowID: CGWindowID) -> CGWindowID? {
        parentWindows(of: [windowID])[windowID]
    }

    /// Walks the WindowServer parent chain up to the top-level ancestor (returning `windowID`
    /// itself when it has no parent).
    static func rootWindow(of windowID: CGWindowID) -> CGWindowID {
        var cur = windowID
        for _ in 0..<8 {
            guard let parent = parentWindow(of: cur), parent != cur else { break }
            cur = parent
        }
        return cur
    }

    /// Resolves each attached child window in `windowIDs` to its top-level WindowServer ancestor.
    /// Top-level windows (`parent == 0`) are omitted. Uses a single batch query in the common case.
    static func rootWindows(of windowIDs: [CGWindowID]) -> [CGWindowID: CGWindowID] {
        guard !windowIDs.isEmpty else { return [:] }
        var parents = parentWindows(of: windowIDs)
        guard !parents.isEmpty else { return [:] }
        var queried = Set(windowIDs)
        var missing = Set(parents.values).subtracting(queried)
        var hops = 0
        while !missing.isEmpty, hops < 7 {
            queried.formUnion(missing)
            let more = parentWindows(of: Array(missing))
            for (k, v) in more { parents[k] = v }
            missing = Set(more.values).subtracting(queried)
            hops += 1
        }
        var roots: [CGWindowID: CGWindowID] = [:]
        for wid in parents.keys {
            var cur = wid
            var depth = 0
            while let p = parents[cur], p != cur, depth < 8 {
                cur = p
                depth += 1
            }
            if cur != wid { roots[wid] = cur }
        }
        return roots
    }
}
