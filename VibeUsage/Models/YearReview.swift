import Foundation

/// The server's switch for the year-end review entry (maintainer-approved
/// 2026-12-09): `/api/usage`, which the app already reads, carries
/// `yearReview: { year, show }`. The app sends no request of its own for it,
/// and the server sends no address: the app opens `<server>/usage/<year>` on
/// the configured server in the default browser. Turning `show` off on the
/// server withdraws the entry at the next usage read.
struct YearReview: Codable, Equatable, Sendable {
    let year: Int
    let show: Bool

    /// A year the entry may name; anything else hides it.
    static let plausibleYears = 2000...2100
}

/// What the panel and the status item's menu show while the server offers
/// the review to a linked account.
struct YearReviewEntry: Equatable, Sendable {
    let year: Int
    let url: URL

    var title: String { "\(year) 年终总结" }

    static func make(_ review: YearReview?, isConfigured: Bool, server: UsageServer) -> YearReviewEntry? {
        guard isConfigured, let review, review.show, YearReview.plausibleYears.contains(review.year),
              let url = server.url(for: "usage")?.appendingPathComponent(String(review.year)) else { return nil }
        return YearReviewEntry(year: review.year, url: url)
    }
}
