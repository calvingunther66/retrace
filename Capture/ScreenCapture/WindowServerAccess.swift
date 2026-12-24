import CoreGraphics
import Foundation

/// The window-server reads `CGWindowListCapture` depends on, injectable so tests can drive real
/// exclusion and masking with known windows and pixels, including failed reads.
struct WindowServerAccess: Sendable {
    /// On-screen windows ordered front to back, or nil when the window server gives no answer.
    var onScreenWindows: @Sendable () -> [[String: Any]]?
    /// Unfiltered screenshot of one display.
    var displayImage: @Sendable (CGDirectDisplayID) -> CGImage?
    /// Display bounds in global points; empty when the display is gone.
    var displayBounds: @Sendable (CGDirectDisplayID) -> CGRect

    static let live = WindowServerAccess(
        onScreenWindows: {
            CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]]
        },
        displayImage: { CGDisplayCreateImage($0) },
        displayBounds: { CGDisplayBounds($0) }
    )
}
