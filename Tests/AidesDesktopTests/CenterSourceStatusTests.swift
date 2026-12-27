import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CenterSourceStatusTests {
    @Test func signedCatalogDistinguishesAValidCheckFromUnavailableReadOnlyAndExpiredReceipts() throws {
        let stamp = "2026-12-22T06:00:00Z"
        let now = try Date(stamp, strategy: .iso8601)
        let catalog = ComponentJSON.object(["checkedAt": .string(stamp), "cached": .bool(false),
                                             "expiresAt": .string("2026-12-23T06:00:00Z")])
        func row(_ value: ComponentJSON?, loading: Bool = false, readOnly: Bool = false) -> CenterSourceStatus {
            .catalog(value, loading: loading, readOnly: readOnly, now: now)
        }
        #expect(row(catalog).label == ccText("Verified", "已核验"))
        #expect(row(catalog).timeLabel != nil)
        #expect(row(catalog).warning == nil)
        #expect(row(nil, loading: true).warning == nil)
        #expect(row(nil).warning != nil)
        #expect(row(catalog, readOnly: true).warning != nil)
        let fallback = row(catalog.updating("cached", .bool(true)), readOnly: true)
        #expect(fallback.label == ccText("Read-only cache", "只读缓存"))
        #expect(fallback.checkedAt == stamp && fallback.warning != nil)
        #expect(row(catalog.updating("expiresAt", .string(stamp))).warning != nil)
        #expect(row(catalog.updating("expiresAt", .string("invalid"))).warning != nil)
        #expect(row(catalog.updating("checkedAt", .null)).timeLabel == ccText("Last success unknown", "最近成功时间未知"))
    }

    @Test func websiteDistinguishesBundledCachedAndMissingCopyAfterRefreshFailure() {
        let stamp = "2026-12-22T06:00:00Z"
        func row(_ count: Int?, cached: Bool = false, failed: Bool = false, bundled: Bool = false) -> CenterSourceStatus {
            .website(supported: true, loading: false, failed: failed, cached: cached || bundled,
                     checkedAt: bundled ? "" : stamp, matches: count, total: 2)
        }
        #expect(row(2).label == ccText("Loaded", "已载入"))
        #expect(row(2, cached: true).label == ccText("Cached", "已缓存"))
        #expect(row(2, bundled: true).timeLabel == nil)
        #expect(row(2, failed: true, bundled: true).label == ccText("Built-in copy", "内置资料"))
        #expect(row(2, failed: true).checkedAt == stamp)
        #expect(row(2, failed: true).warning != nil)
        #expect(row(1).warning != nil)
        #expect(row(nil, failed: true).label == row(0).label)
        #expect(row(nil, failed: true).timeLabel == nil)
        #expect(row(nil).warning != nil)
    }

    @Test func unreportedInstallationRecordsNeverImplyAnEmptyWorkspace() {
        let zero = CenterSourceStatus.installations(.object(["installations": .array([])]), loading: false)
        for response: ComponentJSON? in [nil, .object([:]), .object(["installations": .null])] {
            let missing = CenterSourceStatus.installations(response, loading: false)
            #expect(missing.label != zero.label)
            #expect(missing.warning != nil)
        }
        #expect(zero.warning == nil)
        #expect(CenterSourceStatus.installations(nil, loading: true).warning == nil)
    }
}
