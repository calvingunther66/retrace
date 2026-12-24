import CoreGraphics
import Foundation

/// Decides which CGWindowList window may supply a frame's app and window metadata.
/// Only the foreground app qualifies: a helper or background process that happens to be on top
/// (for example an automation overlay) must not be recorded as what the user was using.
enum ForegroundWindowSelection {
    static func isComputerUse(bundleID: String?) -> Bool {
        bundleID == "com.openai.sky.CUAService"
    }

    static func isEligible(
        _ windowInfo: [String: Any],
        foregroundPID: pid_t?,
        bundleID: String?,
        displayBounds: CGRect? = nil
    ) -> Bool {
        guard let foregroundPID,
              let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
              ownerPID == foregroundPID,
              !isComputerUse(bundleID: bundleID),
              (windowInfo[kCGWindowLayer as String] as? Int ?? 0) == 0,
              (windowInfo[kCGWindowAlpha as String] as? Double ?? 0) > 0,
              windowInfo[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = Self.bounds(of: windowInfo),
              !isSharingIndicator(
                  title: windowInfo[kCGWindowName as String] as? String,
                  size: bounds.size
              ) else {
            return false
        }

        return displayBounds.map { bounds.intersects($0) } ?? true
    }

    static func bounds(of windowInfo: [String: Any]) -> CGRect? {
        guard let boundsInfo = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
              bounds.width > 1,
              bounds.height > 1 else {
            return nil
        }
        return bounds
    }

    /// The small layer-0 "Window" pill macOS attaches to a window that is being shared.
    static func isSharingIndicator(title: String?, size: CGSize) -> Bool {
        title?.trimmingCharacters(in: .whitespacesAndNewlines) == "Window" &&
            size.width > 0 && size.width <= 100 &&
            size.height > 0 && size.height <= 40
    }
}
