import Featurevisor
import Foundation

/// What each `format` accepts: the text Featurevisor's own operators compare. Any other shape of
/// text, such as an email address, is a project's own `pattern`.
enum Formats {
    /// The `format` values this release checks.
    static let names: Set<String> = ["date-time", "date", "semver"]

    /// Whether text meets a format, which any text does for one this release does not read.
    static func matches(_ format: String, _ text: String) -> Bool {
        switch format {
        case "date-time": return getPortableTimestamp(text) != nil
        // A day that exists, in the years timestamps cover.
        case "date": return text.utf16.count == 10 && getPortableTimestamp(text + "T00:00:00Z") != nil
        case "semver": return isValidVersion(text)
        default: return true
        }
    }
}
