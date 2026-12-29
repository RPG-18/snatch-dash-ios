import Foundation

struct MapManifest: Decodable, Sendable {
    enum Invalid: Error, Equatable {
        case unsupportedVersion(Int)
        case malformed
    }

    struct Country: Decodable, Sendable {
        enum Mode: String, Decodable, Sendable { case subjects, whole }

        let iso: String
        let mode: Mode
        let regions: [Region]
    }

    struct Region: Codable, Equatable, Sendable {
        let code: String
        let path: String
        let size: Int64
        let sha256: String

        var fileName: String { code + ".pmtiles" }

        func url(relativeTo base: URL) -> URL {
            base.appending(path: path, directoryHint: .notDirectory)
        }

        fileprivate var isValid: Bool {
            guard MapManifest.isIdentifier(code), size > 0 else { return false }
            guard sha256.utf8.count == 64,
                sha256.utf8.allSatisfy({ byte in
                    (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
                })
            else { return false }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard let last = components.last, last.hasSuffix(".pmtiles"),
                MapManifest.isIdentifier(last.dropLast(".pmtiles".count))
            else { return false }
            return components.dropLast().allSatisfy(MapManifest.isIdentifier)
        }
    }

    private struct Header: Decodable { let version: Int }

    let generatedAt: String
    let fileCount: Int
    let totalSize: Int64
    let countries: [Country]

    func region(_ code: String) -> Region? {
        for country in countries {
            if let region = country.regions.first(where: { $0.code == code }) { return region }
        }
        return nil
    }

    static let server = URL(string: "https://storage.yandexcloud.net/snatch-dash-maps/")!

    static func parse(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let header = try? decoder.decode(Header.self, from: data) else { throw Invalid.malformed }
        guard header.version == 1 else { throw Invalid.unsupportedVersion(header.version) }
        guard let manifest = try? decoder.decode(Self.self, from: data),
            !manifest.generatedAt.isEmpty,
            manifest.fileCount >= 0,
            manifest.totalSize >= 0
        else { throw Invalid.malformed }
        var codes: Set<String> = []
        var totalSize: Int64 = 0
        for country in manifest.countries {
            guard isIdentifier(country.iso) else { throw Invalid.malformed }
            for region in country.regions {
                guard region.isValid, codes.insert(region.code.lowercased()).inserted else { throw Invalid.malformed }
                let (sum, overflow) = totalSize.addingReportingOverflow(region.size)
                guard !overflow else { throw Invalid.malformed }
                totalSize = sum
            }
        }
        guard codes.count == manifest.fileCount, totalSize == manifest.totalSize else { throw Invalid.malformed }
        return manifest
    }

    static func contains(_ url: URL, in base: URL) -> Bool {
        guard let target = URLComponents(url: url, resolvingAgainstBaseURL: true),
            let origin = URLComponents(url: base, resolvingAgainstBaseURL: true),
            target.scheme == origin.scheme, target.host == origin.host, target.port == origin.port,
            target.user == nil, target.password == nil, target.query == nil, target.fragment == nil
        else { return false }
        let prefix =
            origin.percentEncodedPath.hasSuffix("/")
            ? origin.percentEncodedPath : origin.percentEncodedPath + "/"
        let path = target.percentEncodedPath
        guard path.hasPrefix(prefix) else { return false }
        let relative = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        return relative.allSatisfy { component in
            let pieces = component.split(separator: ".", omittingEmptySubsequences: false)
            return pieces.allSatisfy(isIdentifier)
        }
    }

    private static func isIdentifier(_ name: some StringProtocol) -> Bool {
        guard let first = name.utf8.first, isAlphanumeric(first) else { return false }
        return name.utf8.dropFirst().allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
