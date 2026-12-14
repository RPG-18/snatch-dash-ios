#if DEBUG
    import Foundation

    struct AcceptanceSigning: Codable, Equatable, Sendable {
        struct EntitlementPair: Codable, Equatable, Sendable {
            var signature: Bool?
            var profile: Bool?

            var isPresentInBoth: Bool { signature == true && profile == true }
        }

        /// SHA-256 of the signed executable checked on the Mac; no file path or profile is stored.
        struct ArtifactID: Codable, Equatable, RawRepresentable, Sendable {
            let rawValue: String

            init?(rawValue: String) {
                let bytes = rawValue.utf8
                guard
                    bytes.count == 64,
                    bytes.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
                else { return nil }
                self.rawValue = rawValue.lowercased()
            }

            init(from decoder: any Decoder) throws {
                let value = try decoder.singleValueContainer()
                guard let identifier = Self(rawValue: try value.decode(String.self)) else {
                    throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected a SHA-256 digest")
                }
                self = identifier
            }

            func encode(to encoder: any Encoder) throws {
                var value = encoder.singleValueContainer()
                try value.encode(rawValue)
            }
        }

        var hotspotConfiguration = EntitlementPair()
        var wifiInfo = EntitlementPair()
        var multicast = EntitlementPair()
        var usageDescriptionPresent: Bool?
        var artifactID: ArtifactID? {
            didSet {
                guard artifactID != oldValue else { return }
                installedArtifactConfirmed = false
                if oldValue != nil {
                    hotspotConfiguration = EntitlementPair()
                    wifiInfo = EntitlementPair()
                    multicast = EntitlementPair()
                    usageDescriptionPresent = nil
                }
            }
        }
        var installedArtifactConfirmed = false

        var isConfirmed: Bool {
            hotspotConfiguration.isPresentInBoth && wifiInfo.isPresentInBoth && multicast.isPresentInBoth
                && usageDescriptionPresent == true && artifactID != nil && installedArtifactConfirmed
        }
    }
#endif
