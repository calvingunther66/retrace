import Foundation

/// Links found in recordings are untrusted: any app or web page can put text on screen.
/// Only plain web addresses may be handed to another app.
enum CapturedURLPolicy {
    /// The URL if it is HTTP(S) with a host, otherwise nil.
    static func webURL(_ value: String) -> URL? {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
