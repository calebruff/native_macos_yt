import Foundation

public enum ContentFilter {
    /// Containers that must NEVER leak into Vela feeds (Shorts, recommended playlists/mixes, community posts, ads, promos).
    public static let blockedContainerKeys: Set<String> = [
        "reelShelfRenderer",
        "reelItemRenderer",
        "shortsLockupViewModel",
        "richShelfRenderer",
        "radioRenderer",
        "playlistRenderer",
        "mixRenderer",
        "backstagePostThreadRenderer",
        "backstagePostRenderer",
        "postRenderer",
        "sharedPostRenderer",
        "adSlotRenderer",
        "inFeedAdLayoutRenderer",
        "promotedSparklesWebRenderer",
        "promotedSparklesTextSearchRenderer",
        "promotedVideoRenderer",
        "statementBannerRenderer",
        "mealbarPromoRenderer",
        "ticketShelfRenderer",
        "merchandiseShelfRenderer",
        "clarificationRenderer",
        "horizontalCardListRenderer",
        "movieRenderer",
        "showRenderer",
        "compactRadioRenderer",
        "compactPlaylistRenderer",
        "searchPyvRenderer",
        "displayAdRenderer",
        "bannerPromoRenderer",
        "brandVideoShelfRenderer",
        "brandVideoSingletonRenderer",
        "compactPromotedVideoRenderer",
        "compactPromotedItemRenderer",
        "gridRadioRenderer",
        "gridPlaylistRenderer",
        "gridMovieRenderer",
        "gridShowRenderer"
    ]

    public static func isAllowedVideoURL(_ url: String?) -> Bool {
        guard let url else { return true }
        let lower = url.lowercased()
        return !lower.contains("/shorts/")
            && !lower.contains("/post/")
            && !lower.contains("/reel/")
    }

    public static func isShortsBadge(_ text: String?, style: String?) -> Bool {
        if let text, text.localizedCaseInsensitiveContains("shorts") {
            return true
        }
        if let style, style.localizedCaseInsensitiveContains("shorts") {
            return true
        }
        return false
    }

    public static func isAllowedLockupContentType(_ contentType: String?) -> Bool {
        guard let contentType, !contentType.isEmpty else {
            return true
        }
        return contentType == "LOCKUP_CONTENT_TYPE_VIDEO"
    }

    public static func filterVideos(_ items: [VideoItem]) -> [VideoItem] {
        var seenIDs: Set<String> = []
        var filtered: [VideoItem] = []
        filtered.reserveCapacity(items.count)

        for item in items {
            let cleanID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty, !cleanTitle.isEmpty else { continue }
            if let duration = item.durationText,
               duration.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "SHORTS" {
                continue
            }
            if seenIDs.insert(cleanID).inserted {
                filtered.append(item)
            }
        }
        return filtered
    }
}
