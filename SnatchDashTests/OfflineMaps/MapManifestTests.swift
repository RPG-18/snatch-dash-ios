import Foundation
import Testing

@testable import SnatchDash

struct MapManifestTests {
    private static let digest = String(repeating: "a", count: 64)

    private static func entry(
        code: String = "ru-mos-mow", path: String = "ru/ru-mos-mow.pmtiles", size: String = "2147483648",
        sha256: String = digest
    ) -> String {
        """
        {"code":"\(code)","path":"\(path)","size":\(size),"sha256":"\(sha256)","future":true}
        """
    }

    private static func index(
        version: Int = 1, regions: String = entry(), fileCount: Int = 2, totalSize: Int64 = 2_147_483_649
    ) -> Data {
        Data(
            """
            {"version":\(version),"generated_at":"2026-09-03T08:27:35Z","file_count":\(fileCount),"total_size":\(totalSize),
             "countries":[{"iso":"ru","mode":"subjects","regions":[\(regions)]},
                          {"iso":"by","mode":"whole","regions":[\(entry(code: "by", path: "by/by.pmtiles", size: "1"))]}]}
            """.utf8
        )
    }

    @Test func combinedRegionAndCountryModesArePreserved() throws {
        let manifest = try MapManifest.parse(Self.index())
        let combined = try #require(manifest.region("ru-mos-mow"))
        #expect(manifest.countries.map(\.mode) == [.subjects, .whole])
        #expect(manifest.generatedAt == "2026-09-03T08:27:35Z")
        #expect(manifest.totalSize == 2_147_483_649)
        #expect(manifest.region("ru-mos") == nil)
        #expect(combined.size == 2_147_483_648)
        #expect(
            combined.url(relativeTo: MapManifest.server).absoluteString
                == "https://storage.yandexcloud.net/snatch-dash-maps/ru/ru-mos-mow.pmtiles")
    }

    @Test(arguments: [
        index(fileCount: 1), index(totalSize: 2_147_483_648),
        index(regions: entry(size: String(Int64.max)), totalSize: Int64.max),
    ])
    func rejectsContradictoryTotals(_ data: Data) {
        #expect(throws: MapManifest.Invalid.malformed) { try MapManifest.parse(data) }
    }

    @Test func acceptsEmptyCatalog() throws {
        let data = Data(#"{"version":1,"generated_at":"empty","file_count":0,"total_size":0,"countries":[]}"#.utf8)
        #expect(try MapManifest.parse(data).countries.isEmpty)
    }

    @Test func unsupportedVersionIsNotReportedAsMalformed() {
        #expect(throws: MapManifest.Invalid.unsupportedVersion(2)) {
            try MapManifest.parse(Data(#"{"version":2}"#.utf8))
        }
    }

    @Test(arguments: ["0", "-1", "1.5", "9223372036854775808"])
    func rejectsInvalidSize(_ size: String) {
        #expect(throws: MapManifest.Invalid.malformed) {
            try MapManifest.parse(Self.index(regions: Self.entry(size: size)))
        }
    }

    @Test(arguments: ["a", String(repeating: "g", count: 64)])
    func rejectsInvalidHash(_ digest: String) {
        #expect(throws: MapManifest.Invalid.malformed) {
            try MapManifest.parse(Self.index(regions: Self.entry(sha256: digest)))
        }
    }

    @Test func rejectsFilenameCollisionsAcrossCountries() {
        #expect(throws: MapManifest.Invalid.malformed) {
            try MapManifest.parse(Self.index(regions: Self.entry(code: "BY", path: "ru/BY.pmtiles")))
        }
    }

    @Test(arguments: ["ru/other.pmtiles", "ru/RU-MOS-MOW.pmtiles"])
    func rejectsArchiveNamesThatDoNotExactlyMatchTheCode(_ path: String) {
        #expect(throws: MapManifest.Invalid.malformed) {
            try MapManifest.parse(Self.index(regions: Self.entry(path: path)))
        }
    }

    @Test(arguments: [
        "../test.pmtiles", "ru/%2e%2e/test.pmtiles", "/test.pmtiles", "https://other.invalid/test.pmtiles",
        "ru/test.pmtiles?download=1",
    ])
    func rejectsPathOutsideServerBase(_ path: String) {
        #expect(throws: MapManifest.Invalid.malformed) {
            try MapManifest.parse(Self.index(regions: Self.entry(code: "test", path: path)))
        }
    }
}
