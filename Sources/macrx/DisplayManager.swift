import AppKit
import ColorSync
import MacrxCore

/// Publishes the connected displays as `Display` values in AX coordinates.
@MainActor
final class DisplayManager {
    private(set) var displays: [Display] = []
    /// Full (not just visible) frame per display, in AX coordinates. Used for display scrims.
    private(set) var fullFrames: [DisplayID: CGRect] = [:]
    private(set) var names: [DisplayID: String] = [:]
    var onChange: (([Display]) -> Void)?
    private var observer: NSObjectProtocol?

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let before = self.displays
                self.refresh()
                if before != self.displays { self.onChange?(self.displays) }
            }
        }
    }

    func refresh() {
        var result: [Display] = []
        var full: [DisplayID: CGRect] = [:]
        var names: [DisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let cgID = num.uint32Value
            let id = DisplayID(cgID)
            result.append(Display(id: id, frame: CoordinateSpace.toAX(screen.visibleFrame), uuid: Self.displayUUID(for: cgID)))
            full[id] = CoordinateSpace.toAX(screen.frame)
            names[id] = screen.localizedName
        }
        displays = result
        fullFrames = full
        self.names = names
    }

    private static func displayUUID(for id: CGDirectDisplayID) -> String? {
        if let cfUUID = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            return CFUUIDCreateString(nil, cfUUID) as String
        }
        let vendor = CGDisplayVendorNumber(id)
        let model = CGDisplayModelNumber(id)
        let serial = CGDisplaySerialNumber(id)
        if vendor != 0 || model != 0 || serial != 0 {
            return "edid:\(vendor):\(model):\(serial)"
        }
        return nil
    }

    func display(containing point: CGPoint) -> Display? {
        displays.first { $0.frame.contains(point) }
            ?? displays.min { a, b in a.frame.center.distance(to: point) < b.frame.center.distance(to: point) }
    }
}

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat {
        let dx = x - other.x, dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
