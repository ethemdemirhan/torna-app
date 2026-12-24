import Foundation

/// The product name lives in Config/Brand.xcconfig and arrives through Info.plist.
enum Brand {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ""
    static let tagline = Bundle.main.object(forInfoDictionaryKey: "AppTagline") as? String ?? ""
    /// Part of the brand, so it is the same in every language.
    static let title = tagline.isEmpty ? name : "\(name): \(tagline)"
    static let identifier = Bundle.main.bundleIdentifier ?? "app"
    static let serviceIdentifier = identifier + ".conversion"
}
