import Foundation

/// Centralized App Group and File Provider identifiers expanded at build time into each target's
/// `Info.plist` from `Configs/AmadeusBase.xcconfig` (and optional gitignored `Local.xcconfig`).
enum AppIdentifiers {
    static let defaultAppGroupID = "group.org.amadeus.ios.local"
    static let defaultFileProviderDomainID = "org.amadeus.ios.local.files"

    static var appGroupID: String {
        if let value = nonEmptyExpandedInfoValue(forKey: "AmadeusAppGroupIdentifier") {
            return value
        }
        if let ext = Bundle.main.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
           let docGroup = ext["NSExtensionFileProviderDocumentGroup"] as? String,
           let expanded = sanitizeExpandedValue(docGroup) {
            return expanded
        }
        return defaultAppGroupID
    }

    static var fileProviderDomainID: String {
        if let value = nonEmptyExpandedInfoValue(forKey: "AmadeusFileProviderDomainIdentifier") {
            return value
        }
        return defaultFileProviderDomainID
    }

    private static func nonEmptyExpandedInfoValue(forKey key: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return nil
        }
        return sanitizeExpandedValue(raw)
    }

    private static func sanitizeExpandedValue(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else {
            return nil
        }
        return trimmed
    }
}
