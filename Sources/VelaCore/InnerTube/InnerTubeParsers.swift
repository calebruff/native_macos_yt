import Foundation

public enum InnerTubeParsers {

    private static func responseRoot(_ data: Data) throws -> JSONNode {
        let root = try JSONNode.parse(data: data)
        return try validateResponseRoot(root)
    }

    private static func validateResponseRoot(_ root: JSONNode) throws -> JSONNode {
        let rootDict = root.dictionary
        guard !rootDict.isEmpty, rootDict["error"] == nil else {
            throw InnerTubeError.invalidResponse
        }

        guard !containsErrorAlert(root) else {
            throw InnerTubeError.invalidResponse
        }

        return root
    }

    static func containsErrorAlert(_ root: JSONNode) -> Bool {
        root["alerts"]?.array.contains { alert in
            let type = alert["alertRenderer"]?["type"]?.string
                ?? alert["alertWithButtonRenderer"]?["type"]?.string
            return type?.uppercased() == "ERROR"
        } == true
    }

    // MARK: - Feeds

    public static func parseFeed(
        data: Data, allowShelfSections: Bool, libraryPlaylistID: String? = nil
    ) throws -> FeedPage {
        let root = try responseRoot(data)
        return try parseFeed(root: root, allowShelfSections: allowShelfSections, libraryPlaylistID: libraryPlaylistID)
    }

    static func parseFeed(
        root rawRoot: JSONNode, allowShelfSections: Bool, libraryPlaylistID: String? = nil
    ) throws -> FeedPage {
        let root = try validateResponseRoot(rawRoot)
        var items: [VideoItem] = []
        var pagination = Pagination()
        let lists = continuationLists(from: root)
        let roots = initialFeedRoots(from: root)
        let effectiveLists: [JSONNode]
        if !roots.isEmpty {
            // When `contents` is present, ignore non-list/UI-only continuation commands
            // (e.g. header/chrome reloads without feed rows or pagination pointers).
            effectiveLists = lists.filter(containsFeedRowsOrContinuation)
        } else {
            effectiveLists = lists
        }
        let sources = roots + effectiveLists
        if sources.count == 1, let source = sources.first,
           let match = try playlistRows(in: source, expectedID: libraryPlaylistID) {
            try walkPlaylistRows(match.rows, strict: match.strict, items: &items, pagination: &pagination)
        } else {
            // Only generic feeds may combine unrelated sources. A library
            // page must have a single owner for its rows and continuation.
            guard libraryPlaylistID == nil else { throw InnerTubeError.invalidResponse }
            for node in sources {
                walkFeedNode(node, allowShelfSections: allowShelfSections, items: &items, pagination: &pagination)
            }
        }

        let continuation = try pagination.resolvedToken()
        let filtered = ContentFilter.filterVideos(items)
        if filtered.isEmpty && continuation == nil && lists.isEmpty && !hasConfirmedFeedEnvelope(in: root) {
            throw InnerTubeError.invalidResponse
        }

        return FeedPage(
            items: filtered,
            continuation: continuation
        )
    }

    private struct PlaylistRowsMatch {
        let rows: JSONNode
        let strict: Bool
    }

    private static func containsFeedRowsOrContinuation(_ list: JSONNode) -> Bool {
        for entry in list.array {
            let content = entry["richItemRenderer"]?["content"] ?? entry
            if content["continuationItemRenderer"] != nil
                || content["lockupViewModel"] != nil
                || content["playlistVideoRenderer"] != nil
                || content["videoRenderer"] != nil
                || content["gridVideoRenderer"] != nil
                || content["compactVideoRenderer"] != nil
                || content["playlistVideoListRenderer"] != nil {
                return true
            }
        }
        return false
    }

    // Follow only a single chain of primary sections. A playlist embedded in
    // a mixed feed cannot take over the other sections or their pagination.
    private static func playlistRows(in node: JSONNode, expectedID: String?) throws -> PlaylistRowsMatch? {
        if node.keys?.contains("playlistVideoListRenderer") == true {
            guard let list = node["playlistVideoListRenderer"],
                  let contents = list["contents"], contents.isArray else {
                throw InnerTubeError.invalidResponse
            }
            let hasPlaylistIDKey = list.keys?.contains("playlistId") == true
            let listID = list["playlistId"]?.string
            if let expectedID, hasPlaylistIDKey {
                guard let listID, listID == expectedID else {
                    throw InnerTubeError.invalidResponse
                }
            }
            let isStrict = expectedID != nil || listID == nil || listID == "WL" || listID == "LL"
            return PlaylistRowsMatch(rows: contents, strict: isStrict)
        }

        let section = node["sectionListRenderer"] ?? node["itemSectionRenderer"]
        if let rows = section?["contents"], rows.isArray {
            guard !rows.hasNullElements else { throw InnerTubeError.invalidResponse }
            let primary = rows.array.filter { $0["shelfRenderer"] == nil && $0["richShelfRenderer"] == nil }
            if primary.isEmpty {
                // Allow explicitly empty sectionListRenderer/itemSectionRenderer contents for WL/LL,
                // while rejecting shelf-only responses that carry no primary rows.
                return (expectedID != nil && rows.array.isEmpty)
                    ? PlaylistRowsMatch(rows: rows, strict: true)
                    : nil
            }
            if primary.count == 1, let child = primary.first,
               let nested = try playlistRows(in: child, expectedID: expectedID) {
                return nested
            }
            // Only direct rows are valid here. walkPlaylistRows rejects a
            // second container, including a list next to a separate cursor.
            return expectedID != nil ? PlaylistRowsMatch(rows: rows, strict: true) : nil
        }
        guard expectedID != nil else { return nil }
        if node["messageRenderer"] != nil {
            return PlaylistRowsMatch(rows: JSONNode([]), strict: true)
        }
        if node.isArray {
            return PlaylistRowsMatch(rows: node, strict: true)
        }
        if let gridRows = node["richGridRenderer"]?["contents"] ?? node["gridRenderer"]?["items"] {
            return PlaylistRowsMatch(rows: gridRows, strict: true)
        }
        return nil
    }

    private static func isIncompletePlaylistVideo(_ video: JSONNode) -> Bool {
        guard video["navigationEndpoint"]?["reelWatchEndpoint"] == nil,
              ContentFilter.isAllowedVideoURL(video["navigationEndpoint"]?["commandMetadata"]?["webCommandMetadata"]?["url"]?.string)
        else { return false }
        return video["videoId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || video["title"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
    }

    private static func walkPlaylistRows(
        _ rows: JSONNode, strict: Bool, items: inout [VideoItem], pagination: inout Pagination
    ) throws {
        guard rows.isArray else { throw InnerTubeError.invalidResponse }
        if strict {
            guard !rows.hasNullElements else { throw InnerTubeError.invalidResponse }
        }
        let entries = rows.array
        var sawListEntry = entries.isEmpty || !strict
        for row in entries {
            let content = row["richItemRenderer"]?["content"] ?? row
            // Only direct row renderers can supply videos or a cursor.
            // An unrelated menu or shelf can contain both.
            if let pointer = content["continuationItemRenderer"] {
                pagination.record(pointer)
            } else if let lockup = content["lockupViewModel"] {
                if strict {
                    if let item = try parseLockupVideo(lockup) { items.append(item) }
                } else if let item = parseLockupViewModel(lockup) {
                    items.append(item)
                }
            } else if let video = content["playlistVideoRenderer"] ?? content["videoRenderer"]
                        ?? content["gridVideoRenderer"] ?? content["compactVideoRenderer"] {
                if let item = parseLegacyVideoRenderer(video) {
                    items.append(item)
                } else if strict && isIncompletePlaylistVideo(video) {
                    throw InnerTubeError.invalidResponse
                }
            } else if content["shelfRenderer"] != nil || content["richShelfRenderer"] != nil {
                continue
            } else if content["messageRenderer"] != nil {
                sawListEntry = true
                continue
            } else if !strict {
                continue
            } else if content.keys?.contains(where: ContentFilter.blockedContainerKeys.contains) != true {
                throw InnerTubeError.invalidResponse
            }
            sawListEntry = true
        }
        guard sawListEntry else { throw InnerTubeError.invalidResponse }
    }

    private static func hasConfirmedFeedEnvelope(in root: JSONNode) -> Bool {
        if let browseTabs = root["contents"]?["twoColumnBrowseResultsRenderer"]?["tabs"]?.array,
           browseTabs.contains(where: { $0["tabRenderer"]?["content"] != nil }) {
            return true
        }
        if let singleTabs = root["contents"]?["singleColumnBrowseResultsRenderer"]?["tabs"]?.array,
           singleTabs.contains(where: { $0["tabRenderer"]?["content"] != nil }) {
            return true
        }
        if root["contents"]?["twoColumnSearchResultsRenderer"]?["primaryContents"] != nil {
            return true
        }
        if root["items"]?.isArray == true {
            return true
        }
        if let contentsDict = root["contents"]?.dictionary {
            let directContainers: Set<String> = [
                "sectionListRenderer",
                "richGridRenderer",
                "playlistVideoListRenderer",
                "itemSectionRenderer",
                "gridRenderer",
                "shelfRenderer",
                "tabbedSearchResultsRenderer",
                "messageRenderer"
            ]
            if !Set(contentsDict.keys).isDisjoint(with: directContainers) {
                return true
            }
        }
        return false
    }

    private static func continuationLists(from root: JSONNode, rejectMalformed: Bool = false) throws -> [JSONNode] {
        // Notifications and header reloads share these envelopes with pagination. Follow only list commands.
        var lists: [JSONNode] = []
        func collect(_ command: JSONNode) throws {
            for key in ["appendContinuationItemsAction", "reloadContinuationItemsCommand"] {
                guard let payload = command[key] else { continue }
                if let slot = payload["slot"]?.string,
                   slot.uppercased().contains("HEADER") {
                    continue
                }
                if let items = payload["continuationItems"], items.isArray {
                    if rejectMalformed, items.hasNullElements {
                        throw InnerTubeError.invalidResponse
                    }
                    lists.append(items)
                } else if rejectMalformed {
                    throw InnerTubeError.invalidResponse
                }
            }
            for nested in command["commandExecutorCommand"]?["commands"]?.array ?? [] {
                try collect(nested)
            }
            for nested in command["serialCommand"]?["commands"]?.array ?? [] {
                try collect(nested)
            }
        }
        for key in ["onResponseReceivedActions", "onResponseReceivedCommands", "onResponseReceivedEndpoints"] {
            for command in root[key]?.array ?? [] {
                try collect(command)
            }
        }
        return lists
    }

    private static func continuationLists(from root: JSONNode) -> [JSONNode] {
        (try? continuationLists(from: root, rejectMalformed: false)) ?? []
    }

    private static func initialFeedRoots(from root: JSONNode) -> [JSONNode] {
        var nodes: [JSONNode] = []

        if let browseTabs = root["contents"]?["twoColumnBrowseResultsRenderer"]?["tabs"]?.array, !browseTabs.isEmpty {
            let selected = browseTabs.filter { $0["tabRenderer"]?["selected"]?.bool == true }
            let targets = selected.isEmpty ? browseTabs : selected
            for tab in targets {
                if let content = tab["tabRenderer"]?["content"] {
                    nodes.append(content)
                }
            }
        }

        if let singleTabs = root["contents"]?["singleColumnBrowseResultsRenderer"]?["tabs"]?.array, !singleTabs.isEmpty {
            let selected = singleTabs.filter { $0["tabRenderer"]?["selected"]?.bool == true }
            let targets = selected.isEmpty ? singleTabs : selected
            for tab in targets {
                if let content = tab["tabRenderer"]?["content"] {
                    nodes.append(content)
                }
            }
        }

        if let searchPrimary = root["contents"]?["twoColumnSearchResultsRenderer"]?["primaryContents"] {
            nodes.append(searchPrimary)
        }

        if nodes.isEmpty, let contents = root["contents"] {
            nodes.append(contents)
        }
        if nodes.isEmpty, let items = root["items"], items.isArray {
            nodes.append(items)
        }

        return nodes
    }

    private static func feedKeySortRank(_ key: String) -> Int {
        switch key {
        case "primaryContents", "content", "contents", "items", "results":
            return 0
        case "sectionListRenderer", "richGridRenderer", "gridRenderer", "itemSectionRenderer", "playlistVideoListRenderer":
            return 1
        case "richItemRenderer", "lockupViewModel", "videoRenderer", "gridVideoRenderer", "playlistVideoRenderer", "compactVideoRenderer":
            return 2
        case "continuationItemRenderer":
            return 3
        default:
            return 4
        }
    }

    private static func walkFeedNode(
        _ node: JSONNode,
        allowShelfSections: Bool,
        items: inout [VideoItem],
        pagination: inout Pagination
    ) {
        let dict = node.dictionary
        // JSONNode.dictionary omits null values. A null playlist container
        // cannot prove an empty playlist.
        if let keys = node.keys,
           dict["playlistVideoListRenderer"] == nil && keys.contains("playlistVideoListRenderer") {
            pagination.sawMalformedPlaylist = true
        }
        if !dict.isEmpty {
            let orderedKeys = dict.keys.sorted { lhs, rhs in
                let lr = feedKeySortRank(lhs)
                let rr = feedKeySortRank(rhs)
                return lr != rr ? lr < rr : lhs < rhs
            }
            for key in orderedKeys {
                guard let child = dict[key] else { continue }
                if ContentFilter.blockedContainerKeys.contains(key) {
                    continue
                }
                if key == "shelfRenderer" && !allowShelfSections {
                    continue
                }
                if key == "secondaryResults" || key == "feedNudgeRenderer" || key == "endorsementRenderer" {
                    continue
                }

                switch key {
                case "playlistVideoListRenderer":
                    guard let contents = child["contents"], contents.isArray, !contents.hasNullElements else {
                        pagination.sawMalformedPlaylist = true
                        continue
                    }
                    walkFeedNode(child, allowShelfSections: allowShelfSections, items: &items, pagination: &pagination)
                case "lockupViewModel":
                    if let video = parseLockupViewModel(child) {
                        items.append(video)
                    }
                case "videoRenderer", "gridVideoRenderer", "playlistVideoRenderer", "compactVideoRenderer":
                    if let video = parseLegacyVideoRenderer(child) {
                        items.append(video)
                    }
                case "continuationItemRenderer":
                    pagination.record(child)
                default:
                    walkFeedNode(child, allowShelfSections: allowShelfSections, items: &items, pagination: &pagination)
                }
            }
            return
        }

        let list = node.array
        if !list.isEmpty {
            for element in list {
                walkFeedNode(element, allowShelfSections: allowShelfSections, items: &items, pagination: &pagination)
            }
        }
    }

    private static func usableToken(_ token: String?) -> String? {
        guard let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return token
    }

    private static func extractContinuationToken(fromCommand command: JSONNode?, depth: Int = 0) -> String? {
        guard let command, depth < 8 else { return nil }
        if let token = usableToken(command["continuationCommand"]?["token"]?.string) {
            return token
        }
        if let nested = command["innertubeCommand"],
           let token = extractContinuationToken(fromCommand: nested, depth: depth + 1) {
            return token
        }
        if let commands = command["commandExecutorCommand"]?["commands"]?.array {
            for sub in commands {
                if let token = extractContinuationToken(fromCommand: sub, depth: depth + 1) {
                    return token
                }
            }
        }
        if let commands = command["serialCommand"]?["commands"]?.array {
            for sub in commands {
                if let token = extractContinuationToken(fromCommand: sub, depth: depth + 1) {
                    return token
                }
            }
        }
        return nil
    }

    private static func continuationToken(_ renderer: JSONNode) -> String? {
        extractContinuationToken(fromCommand: renderer["continuationEndpoint"])
            ?? extractContinuationToken(fromCommand: renderer["serviceEndpoint"])
            ?? extractContinuationToken(fromCommand: renderer["button"]?["buttonRenderer"]?["command"])
            ?? extractContinuationToken(fromCommand: renderer["button"]?["buttonRenderer"]?["serviceEndpoint"])
            ?? extractContinuationToken(fromCommand: renderer["button"]?["buttonViewModel"]?["onTap"])
            ?? extractContinuationToken(fromCommand: renderer["buttonViewModel"]?["onTap"])
    }

    private static func firstContinuationItemToken(in node: JSONNode, depth: Int = 0) -> String? {
        guard depth < 32 else { return nil }
        let dict = node.dictionary
        if !dict.isEmpty {
            if let renderer = dict["continuationItemRenderer"],
               let token = continuationToken(renderer) {
                return token
            }
            for key in dict.keys.sorted() where key != "continuationItemRenderer" {
                if let child = dict[key],
                   let token = firstContinuationItemToken(in: child, depth: depth + 1) {
                    return token
                }
            }
            return nil
        }
        for element in node.array {
            if let token = firstContinuationItemToken(in: element, depth: depth + 1) {
                return token
            }
        }
        return nil
    }

    private static func firstContinuationCommandToken(in node: JSONNode, depth: Int = 0) -> String? {
        guard depth < 32 else { return nil }
        let dict = node.dictionary
        if !dict.isEmpty {
            if let command = dict["continuationCommand"],
               let token = usableToken(command["token"]?.string) {
                return token
            }
            for key in dict.keys.sorted() where key != "continuationCommand" {
                if let child = dict[key],
                   let token = firstContinuationCommandToken(in: child, depth: depth + 1) {
                    return token
                }
            }
            return nil
        }
        for element in node.array {
            if let token = firstContinuationCommandToken(in: element, depth: depth + 1) {
                return token
            }
        }
        return nil
    }

    private struct Pagination {
        private var sawRenderer = false
        private var token: String?
        var sawMalformedPlaylist = false

        mutating func record(_ renderer: JSONNode) {
            sawRenderer = true
            if let candidate = continuationToken(renderer) {
                token = candidate
            }
        }

        func resolvedToken() throws -> String? {
            // A broken pointer cannot confirm that the collection is complete.
            if sawMalformedPlaylist || (sawRenderer && token == nil) {
                throw InnerTubeError.invalidResponse
            }
            return token
        }
    }

    private enum ThumbnailBadgeOutcome {
        case ignore
        case shorts
        case live(String)
        case duration(String)
    }

    private static func parseThumbnailBadge(_ badge: JSONNode) -> ThumbnailBadgeOutcome {
        let badgeVM = badge["thumbnailBadgeViewModel"] ?? badge["badgeViewModel"] ?? badge
        let rawText = badgeVM["text"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (rawText?.isEmpty == false) ? rawText : nil
        let style = badgeVM["badgeStyle"]?.string ?? badgeVM["style"]?.string
        if ContentFilter.isShortsBadge(text, style: style) {
            return .shorts
        }
        let upperText = text?.uppercased()
        if style == "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE"
            || style == "BADGE_STYLE_TYPE_LIVE_NOW"
            || upperText == "LIVE"
            || upperText == "В ЭФИРЕ" {
            return .live(text ?? "LIVE")
        }
        if let text {
            return .duration(text)
        }
        return .ignore
    }

    private static func extractPlaylistBadgeText(from thumbnailVM: JSONNode?) -> String? {
        guard let overlays = thumbnailVM?["overlays"]?.array else { return nil }
        for overlay in overlays {
            let badges = overlay["thumbnailOverlayBadgeViewModel"]?["thumbnailBadges"]?.array
                ?? overlay["thumbnailBottomOverlayViewModel"]?["badges"]?.array
                ?? []
            for badge in badges {
                if case .duration(let label) = parseThumbnailBadge(badge) {
                    return label
                }
            }
        }
        return nil
    }

    public static func parseLockupViewModel(_ node: JSONNode) -> VideoItem? {
        try? parseLockupVideo(node)
    }

    // Filter non-video rows and Shorts deliberately. A missing ID or title
    // on an otherwise eligible video makes a membership page incomplete.
    private static func parseLockupVideo(_ node: JSONNode) throws -> VideoItem? {
        if node.keys?.contains("contentType") == true {
            guard let contentType = node["contentType"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  contentType == "LOCKUP_CONTENT_TYPE_VIDEO" else {
                return nil
            }
        }

        let onTap = node["rendererContext"]?["commandContext"]?["onTap"]?["innertubeCommand"]
        if onTap?["reelWatchEndpoint"] != nil {
            return nil
        }
        let tapURL = onTap?["commandMetadata"]?["webCommandMetadata"]?["url"]?.string
        guard ContentFilter.isAllowedVideoURL(tapURL) else {
            return nil
        }
        let watchVideoID = onTap?["watchEndpoint"]?["videoId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWatchVideoID = (watchVideoID?.isEmpty == false)
        if onTap?["browseEndpoint"] != nil, !hasWatchVideoID {
            return nil
        }
        if !hasWatchVideoID {
            if node["contentImage"]?["collectionThumbnailViewModel"] != nil {
                return nil
            }
            if let contentID = node["contentId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               contentID.hasPrefix("RD") {
                return nil
            }
        }

        let thumbnailVM = node["contentImage"]?["thumbnailViewModel"]
            ?? node["contentImage"]?["collectionThumbnailViewModel"]?["primaryThumbnail"]?["thumbnailViewModel"]

        var durationText: String?
        var isLive = false
        var watchedProgress: Double?

        func applyThumbnailBadges(_ badges: [JSONNode]) -> Bool {
            for badge in badges {
                switch parseThumbnailBadge(badge) {
                case .shorts:
                    return false
                case .live(let label):
                    isLive = true
                    durationText = label
                case .duration(let label):
                    if durationText == nil {
                        durationText = label
                    }
                case .ignore:
                    break
                }
            }
            return true
        }

        if let overlays = thumbnailVM?["overlays"]?.array {
            for overlay in overlays {
                if let badges = overlay["thumbnailOverlayBadgeViewModel"]?["thumbnailBadges"]?.array {
                    guard applyThumbnailBadges(badges) else { return nil }
                }

                if let bottomOverlay = overlay["thumbnailBottomOverlayViewModel"] {
                    if let percent = bottomOverlay["progressBar"]?["thumbnailOverlayProgressBarViewModel"]?["startPercent"]?.double {
                        watchedProgress = max(0.0, min(1.0, percent / 100.0))
                    }
                    if let badges = bottomOverlay["badges"]?.array {
                        guard applyThumbnailBadges(badges) else { return nil }
                    }
                }

                if let percent = overlay["thumbnailOverlayProgressBarViewModel"]?["startPercent"]?.double {
                    watchedProgress = max(0.0, min(1.0, percent / 100.0))
                }
            }
        }

        let rawID = onTap?["watchEndpoint"]?["videoId"]?.string ?? node["contentId"]?.string
        let lockupMeta = node["metadata"]?["lockupMetadataViewModel"]
        guard let videoId = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !videoId.isEmpty,
              let title = lockupMeta?["title"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            throw InnerTubeError.invalidResponse
        }

        let decoratedAvatar = lockupMeta?["image"]?["decoratedAvatarViewModel"]
        let avatarURL = decoratedAvatar?["avatar"]?["avatarViewModel"]?["image"]?.firstURL(preferringMaxWidth: 160)
            ?? lockupMeta?["image"]?["avatarStackViewModel"]?["avatars"]?[0]?["avatarViewModel"]?["image"]?.firstURL(preferringMaxWidth: 160)

        var channelId = decoratedAvatar?["rendererContext"]?["commandContext"]?["onTap"]?["innertubeCommand"]?["browseEndpoint"]?["browseId"]?.string

        let rows = (lockupMeta?["metadata"]?["contentMetadataViewModel"]?["metadataRows"]
            ?? lockupMeta?["metadataRows"])?.array ?? []

        var channelName = ""
        var viewsText: String?
        var publishedText: String?

        if rows.count >= 2 {
            channelName = extractRowText(rows[0]).joined(separator: " ")
            if channelId == nil {
                channelId = extractChannelId(fromRow: rows[0])
            }
            let detailParts = extractRowText(rows[1])
            if let first = detailParts.first {
                viewsText = first
            }
            if detailParts.count >= 2 {
                publishedText = detailParts[1]
            }
        } else if let onlyRow = rows.first {
            let parts = extractRowText(onlyRow)
            if parts.count >= 2 {
                viewsText = parts[0]
                publishedText = parts[1]
            } else if let first = parts.first {
                channelName = first
            }
        }

        let thumbnailURL = thumbnailVM?["image"]?.firstURL(preferringMaxWidth: 720)
            ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")

        return VideoItem(
            id: videoId,
            title: title,
            channelName: channelName,
            channelId: channelId,
            channelAvatarURL: avatarURL,
            thumbnailURL: thumbnailURL,
            durationText: durationText,
            viewsText: viewsText,
            publishedText: publishedText,
            watchedProgress: watchedProgress,
            isLive: isLive
        )
    }

    public static func parseLegacyVideoRenderer(_ node: JSONNode) -> VideoItem? {
        if node["navigationEndpoint"]?["reelWatchEndpoint"] != nil {
            return nil
        }
        let navURL = node["navigationEndpoint"]?["commandMetadata"]?["webCommandMetadata"]?["url"]?.string
        guard ContentFilter.isAllowedVideoURL(navURL) else {
            return nil
        }

        guard let videoId = node["videoId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !videoId.isEmpty,
              let title = node["title"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }

        var durationText = node["lengthText"]?.textValue()
        var isLive = false
        var watchedProgress: Double?

        if let overlays = node["thumbnailOverlays"]?.array {
            for overlay in overlays {
                if let timeStatus = overlay["thumbnailOverlayTimeStatusRenderer"] {
                    let style = timeStatus["style"]?.string
                    let text = timeStatus["text"]?.textValue()
                    if ContentFilter.isShortsBadge(text, style: style) {
                        return nil
                    }
                    if style?.uppercased() == "LIVE" {
                        isLive = true
                        durationText = text ?? "LIVE"
                    } else if durationText == nil {
                        durationText = text
                    }
                }
                if let percent = overlay["thumbnailOverlayResumePlaybackRenderer"]?["percentDurationWatched"]?.double {
                    watchedProgress = max(0.0, min(1.0, percent / 100.0))
                }
            }
        }

        if let badges = node["badges"]?.array {
            for badge in badges {
                let badgeRenderer = badge["metadataBadgeRenderer"] ?? badge
                let style = badgeRenderer["style"]?.string
                let label = badgeRenderer["label"]?.textValue()
                if ContentFilter.isShortsBadge(label, style: style) {
                    return nil
                }
                if style == "BADGE_STYLE_TYPE_LIVE_NOW" {
                    isLive = true
                    if durationText == nil {
                        durationText = label ?? "LIVE"
                    }
                }
            }
        }

        let ownerNode = node["ownerText"] ?? node["longBylineText"] ?? node["shortBylineText"]
        let channelName = ownerNode?.textValue() ?? ""
        let channelId = ownerNode?["runs"]?[0]?["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string
            ?? node["navigationEndpoint"]?["watchEndpoint"]?["channelId"]?.string

        let avatarURL = node["channelThumbnailSupportedRenderers"]?["channelThumbnailWithLinkRenderer"]?["thumbnail"]?.firstURL(preferringMaxWidth: 160)
            ?? node["avatar"]?["decoratedAvatarViewModel"]?["avatar"]?["avatarViewModel"]?["image"]?.firstURL(preferringMaxWidth: 160)

        let viewsText = (node["shortViewCountText"] ?? node["viewCountText"])?.textValue()
        let publishedText = node["publishedTimeText"]?.textValue()
        let thumbnailURL = node["thumbnail"]?.firstURL(preferringMaxWidth: 720)
            ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")

        return VideoItem(
            id: videoId,
            title: title,
            channelName: channelName,
            channelId: channelId,
            channelAvatarURL: avatarURL,
            thumbnailURL: thumbnailURL,
            durationText: durationText,
            viewsText: viewsText,
            publishedText: publishedText,
            watchedProgress: watchedProgress,
            isLive: isLive
        )
    }

    private static func extractRowText(_ row: JSONNode) -> [String] {
        guard let parts = row["metadataParts"]?.array else {
            return []
        }
        return parts.compactMap { part in
            let text = part["text"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty == false) ? text : nil
        }
    }

    private static func extractChannelId(fromRow row: JSONNode) -> String? {
        guard let parts = row["metadataParts"]?.array else { return nil }
        for part in parts {
            if let runs = part["text"]?["commandRuns"]?.array {
                for run in runs {
                    if let browseId = run["onTap"]?["innertubeCommand"]?["browseEndpoint"]?["browseId"]?.string,
                       browseId.hasPrefix("UC") {
                        return browseId
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Subscribed Channels

    public static func parseSubscribedChannels(guideData: Data?, channelsBrowseData: Data?) -> [ChannelSummary] {
        parseSubscriptionPage(guideData: guideData, channelsBrowseData: channelsBrowseData).channels
    }

    public static func parseSubscriptionPage(guideData: Data?, channelsBrowseData: Data?) -> SubscriptionPage {
        let guideRoot = guideData.flatMap { try? responseRoot($0) }
        let browseRoot = channelsBrowseData.flatMap { try? responseRoot($0) }
        return parseSubscriptionPage(guideRoot: guideRoot, channelsBrowseRoot: browseRoot)
    }

    static func parseSubscriptionPage(guideRoot rawGuideRoot: JSONNode?, channelsBrowseRoot rawBrowseRoot: JSONNode?) -> SubscriptionPage {
        var channels: [ChannelSummary] = []
        var unsubscribedIDs: Set<String> = []
        var seenIDs: Set<String> = []

        if let rawGuideRoot, let guideRoot = try? validateResponseRoot(rawGuideRoot) {
            let sections = guideRoot.collectAll(key: "guideSubscriptionsSectionRenderer")
            for section in sections {
                for item in section["items"]?.array ?? [] {
                    if let entry = item["guideEntryRenderer"],
                       let channel = parseGuideChannelEntry(entry),
                       seenIDs.insert(channel.id).inserted {
                        channels.append(channel)
                    } else if let collapsible = item["guideCollapsibleEntryRenderer"] {
                        for subItem in collapsible["expandableItems"]?.array ?? [] {
                            if let entry = subItem["guideEntryRenderer"],
                               let channel = parseGuideChannelEntry(entry),
                               seenIDs.insert(channel.id).inserted {
                                channels.append(channel)
                            }
                        }
                    }
                }
            }
        }

        var isComplete = false
        if let rawBrowseRoot,
           let browseRoot = try? validateResponseRoot(rawBrowseRoot) {
            // Only FEchannels' primary list represents subscriptions. Cards
            // in secondary contents, other tabs and recommendation shelves do not.
            var renderers: [JSONNode] = []
            var parsedPrimaryBrowse = false
            var sawContinuation = false
            var sawMalformed = false
            func collectRows(_ node: JSONNode) {
                if node.keys?.contains("continuationItemRenderer") == true {
                    sawContinuation = true
                    return
                }
                if let row = node["channelRenderer"] ?? node["gridChannelRenderer"] {
                    renderers.append(row)
                    return
                }
                for key in ["sectionListRenderer", "itemSectionRenderer", "gridRenderer", "richGridRenderer", "expandedShelfContentsRenderer"] {
                    guard let section = node[key] else { continue }
                    if let continuations = section["continuations"]?.array, !continuations.isEmpty {
                        sawContinuation = true
                    }
                    if let list = section["contents"] ?? section["items"] {
                        if list.hasNullElements {
                            sawMalformed = true
                        }
                        for item in list.array {
                            collectRows(item)
                        }
                    }
                }
                if let expanded = node["shelfRenderer"]?["content"]?["expandedShelfContentsRenderer"] {
                    if let items = expanded["items"] {
                        if items.hasNullElements {
                            sawMalformed = true
                        }
                        for item in items.array {
                            collectRows(item)
                        }
                    }
                }
                if let content = node["richItemRenderer"]?["content"] { collectRows(content) }
            }
            if let contents = browseRoot["contents"] {
                if let browse = contents["twoColumnBrowseResultsRenderer"] ?? contents["singleColumnBrowseResultsRenderer"] {
                    let tabs = browse["tabs"]?.array.compactMap { $0["tabRenderer"] } ?? []
                    for tab in tabs where tab["selected"]?.bool == true || (tabs.count == 1 && tab["selected"] == nil) {
                        if let content = tab["content"] {
                            parsedPrimaryBrowse = true
                            collectRows(content)
                        }
                    }
                } else {
                    let primaryKeys: Set<String> = [
                        "sectionListRenderer",
                        "itemSectionRenderer",
                        "gridRenderer",
                        "richGridRenderer",
                        "expandedShelfContentsRenderer"
                    ]
                    if let keys = contents.keys, !Set(keys).isDisjoint(with: primaryKeys) {
                        parsedPrimaryBrowse = true
                    }
                    collectRows(contents)
                }
            }
            for renderer in renderers {
                let button = renderer["subscribeButton"]?["subscribeButtonRenderer"]
                    ?? renderer["subscribeButton"]?["subscribeButtonViewModel"]
                guard let channelId = renderer["channelId"]?.string
                        ?? renderer["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string,
                      channelId.hasPrefix("UC"),
                      (button?["channelId"]?.string ?? channelId) == channelId else { continue }
                if button?["subscribed"]?.bool == false || renderer["subscribed"]?.bool == false {
                    unsubscribedIDs.insert(channelId)
                    continue
                }
                guard let title = renderer["title"]?.textValue(), !title.isEmpty else { continue }
                if seenIDs.insert(channelId).inserted {
                    channels.append(
                        ChannelSummary(
                            id: channelId,
                            title: title,
                            avatarURL: renderer["thumbnail"]?.firstURL(preferringMaxWidth: 160),
                            isLive: false,
                            hasNewContent: false
                        )
                    )
                }
            }
            isComplete = parsedPrimaryBrowse && !sawContinuation && !sawMalformed
        }

        let activeChannels = channels.filter { !unsubscribedIDs.contains($0.id) }
        return SubscriptionPage(
            channels: activeChannels,
            unsubscribedIDs: unsubscribedIDs,
            isComplete: isComplete
        )
    }

    private static func parseGuideChannelEntry(_ entry: JSONNode) -> ChannelSummary? {
        let browseId = entry["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string
            ?? entry["entryData"]?["guideEntryData"]?["guideEntryId"]?.string
        guard let channelId = browseId, channelId.hasPrefix("UC") else {
            return nil
        }

        let title = (entry["formattedTitle"] ?? entry["title"])?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title, !title.isEmpty else {
            return nil
        }

        let avatarURL = entry["thumbnail"]?.firstURL(preferringMaxWidth: 160)
        let isLive = (entry["badges"]?["liveBroadcasting"]?.bool == true) || (entry["badge"]?["liveBadgeRenderer"] != nil)
        let hasNew = entry["presentationStyle"]?.string == "GUIDE_ENTRY_PRESENTATION_STYLE_NEW_CONTENT"

        return ChannelSummary(
            id: channelId,
            title: title,
            avatarURL: avatarURL,
            isLive: isLive,
            hasNewContent: hasNew
        )
    }

    // MARK: - User Playlists

    public static func parseUserPlaylists(browseData: Data?, guideData: Data?) -> [PlaylistSummary] {
        let browseRoot = browseData.flatMap { try? responseRoot($0) }
        let guideRoot = guideData.flatMap { try? responseRoot($0) }
        return parseUserPlaylists(browseRoot: browseRoot, guideRoot: guideRoot)
    }

    static func parseUserPlaylists(browseRoot rawBrowseRoot: JSONNode?, guideRoot rawGuideRoot: JSONNode?) -> [PlaylistSummary] {
        var playlists: [PlaylistSummary] = []
        var seenIDs: Set<String> = []

        func appendIfValid(rawID: String?, title: String?, countText: String?, thumb: URL?) {
            guard var cleanID = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanID.isEmpty else {
                return
            }
            if cleanID.hasPrefix("VL") {
                cleanID = String(cleanID.dropFirst(2))
            }
            guard !cleanID.isEmpty, cleanID != "WL", cleanID != "LL",
                  let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanTitle.isEmpty else {
                return
            }
            if seenIDs.insert(cleanID).inserted {
                playlists.append(PlaylistSummary(id: cleanID, title: cleanTitle, videoCountText: countText, thumbnailURL: thumb))
            }
        }

        func collectPlaylists(from node: JSONNode) {
            let dict = node.dictionary
            if !dict.isEmpty {
                if let lockup = dict["lockupViewModel"] {
                    if lockup["contentType"]?.string == "LOCKUP_CONTENT_TYPE_PLAYLIST" {
                        let id = lockup["contentId"]?.string
                            ?? lockup["rendererContext"]?["commandContext"]?["onTap"]?["innertubeCommand"]?["browseEndpoint"]?["browseId"]?.string
                        let meta = lockup["metadata"]?["lockupMetadataViewModel"]
                        let title = meta?["title"]?.textValue()
                        let thumbnailVM = lockup["contentImage"]?["collectionThumbnailViewModel"]?["primaryThumbnail"]?["thumbnailViewModel"]
                            ?? lockup["contentImage"]?["thumbnailViewModel"]
                        let thumb = thumbnailVM?["image"]?.firstURL(preferringMaxWidth: 480)
                        let countBadge = extractPlaylistBadgeText(from: thumbnailVM)
                        appendIfValid(rawID: id, title: title, countText: countBadge, thumb: thumb)
                    }
                    return
                }
                if let renderer = dict["gridPlaylistRenderer"] ?? dict["playlistRenderer"] {
                    let id = renderer["playlistId"]?.string
                        ?? renderer["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string
                    let title = renderer["title"]?.textValue()
                    let count = renderer["videoCountText"]?.textValue() ?? renderer["videoCountShortText"]?.textValue()
                    let thumb = renderer["thumbnail"]?.firstURL(preferringMaxWidth: 480)
                        ?? renderer["thumbnails"]?[0]?.firstURL(preferringMaxWidth: 480)
                    appendIfValid(rawID: id, title: title, countText: count, thumb: thumb)
                    return
                }
                for key in dict.keys.sorted() {
                    if key == "shelfRenderer" || key == "richShelfRenderer"
                        || key == "secondaryResults" || key == "feedNudgeRenderer" || key == "endorsementRenderer" {
                        continue
                    }
                    if let child = dict[key] {
                        collectPlaylists(from: child)
                    }
                }
                return
            }
            for element in node.array {
                collectPlaylists(from: element)
            }
        }

        if let rawBrowseRoot, let root = try? validateResponseRoot(rawBrowseRoot) {
            var targetRoots: [JSONNode] = []
            if let browse = root["contents"]?["twoColumnBrowseResultsRenderer"]
                ?? root["contents"]?["singleColumnBrowseResultsRenderer"],
               let rawTabs = browse["tabs"]?.array {
                let tabs = rawTabs.compactMap { $0["tabRenderer"] }
                for tab in tabs where tab["selected"]?.bool == true || (tabs.count == 1 && tab["selected"] == nil) {
                    if let content = tab["content"] {
                        targetRoots.append(content)
                    }
                }
            } else if let contents = root["contents"] {
                targetRoots.append(contents)
            }
            for target in targetRoots {
                collectPlaylists(from: target)
            }
        }

        if let rawGuideRoot, let guideRoot = try? validateResponseRoot(rawGuideRoot) {
            for section in guideRoot.collectAll(key: "guideSectionRenderer") {
                for entry in section.collectAll(key: "guideEntryRenderer") {
                    guard let browseId = entry["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string,
                          browseId.hasPrefix("VL") else {
                        continue
                    }
                    let title = (entry["formattedTitle"] ?? entry["title"])?.textValue()
                    appendIfValid(rawID: browseId, title: title, countText: nil, thumb: nil)
                }
            }
        }

        return playlists
    }

    // MARK: - Playlist Latest Video Thumbnail & Account Info

    public static func parsePlaylistLatestThumbnail(data: Data) throws -> URL? {
        let root = try JSONNode.parse(data: data)
        return try parsePlaylistLatestThumbnail(root: root)
    }

    static func parsePlaylistLatestThumbnail(root: JSONNode) throws -> URL? {
        var isNewestFirst = false
        for sortMenu in root.collectAll(key: "sortFilterSubMenuRenderer") {
            for item in sortMenu["subMenuItems"]?.array ?? [] where item["selected"]?.bool == true {
                let title = (item["title"]?.textValue() ?? "").lowercased()
                if title.contains("newest") || title.contains("recent")
                    || title.contains("новые") || title.contains("недавн") {
                    isNewestFirst = true
                    break
                }
            }
        }

        let page = try parseFeed(root: root, allowShelfSections: true)
        if isNewestFirst {
            return page.items.first?.thumbnailURL
        }
        return page.items.last?.thumbnailURL ?? page.items.first?.thumbnailURL
    }

    public static func parseIsPremiumFromTopbar(data: Data) -> Bool? {
        guard let root = try? JSONNode.parse(data: data) else { return nil }
        return parseIsPremiumFromTopbar(node: root)
    }

    public static func parseTopbarAvatarURL(data: Data) -> URL? {
        guard let root = try? JSONNode.parse(data: data) else { return nil }
        return parseTopbarAvatarURL(node: root)
    }

    static func parseTopbarAvatarURL(node: JSONNode) -> URL? {
        for button in node.collectAll(key: "topbarMenuButtonRenderer") {
            if let avatarURL = button["avatar"]?.firstURL(preferringMaxWidth: 128) {
                return avatarURL
            }
        }
        return nil
    }

    static func parseIsPremiumFromTopbar(node: JSONNode) -> Bool? {
        guard let logo = node.findFirst(key: "topbarLogoRenderer") else {
            return nil
        }
        let iconType = logo["iconImage"]?["iconType"]?.string
            ?? logo["icon"]?["iconType"]?.string
        if iconType == "YOUTUBE_PREMIUM_LOGO" {
            return true
        }
        if let tooltip = (logo["tooltipText"] ?? logo["accessibilityText"])?.textValue(),
           tooltip.localizedCaseInsensitiveContains("premium") {
            return true
        }
        if iconType != nil {
            return false
        }
        return nil
    }

    public static func parseAccountInfo(accountMenuData: Data?, topbarData: Data?) -> AccountInfo {
        let menuRoot = accountMenuData.flatMap { try? responseRoot($0) }
        let topbarRoot = topbarData.flatMap { try? responseRoot($0) }
        return parseAccountInfo(accountMenuRoot: menuRoot, topbarRoot: topbarRoot)
    }

    static func parseAccountInfo(accountMenuRoot rawMenuRoot: JSONNode?, topbarRoot rawTopbarRoot: JSONNode?) -> AccountInfo {
        var displayName: String?
        var handle: String?
        var avatarURL: URL?
        var isPremium = false

        if let rawTopbarRoot, let topbarRoot = try? validateResponseRoot(rawTopbarRoot) {
            if parseIsPremiumFromTopbar(node: topbarRoot) == true {
                isPremium = true
            }
            avatarURL = parseTopbarAvatarURL(node: topbarRoot)
        }

        if let rawMenuRoot, let menuRoot = try? validateResponseRoot(rawMenuRoot) {
            if parseIsPremiumFromTopbar(node: menuRoot) == true {
                isPremium = true
            }

            if let header = menuRoot.findFirst(key: "activeAccountHeaderRenderer")
                ?? menuRoot.findFirst(key: "googleAccountHeaderRenderer") {
                displayName = (header["accountName"] ?? header["name"])?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
                handle = header["channelHandle"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let headerAvatar = (header["accountPhoto"] ?? header["avatar"])?.firstURL(preferringMaxWidth: 128) {
                    avatarURL = headerAvatar
                }
            }

            if avatarURL == nil {
                avatarURL = parseTopbarAvatarURL(node: menuRoot)
            }

            for link in menuRoot.collectAll(key: "compactLinkRenderer") {
                let iconType = link["icon"]?["iconType"]?.string
                if iconType == "YOUTUBE_PREMIUM_LOGO" {
                    isPremium = true
                    break
                }

                let browseId = link["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string
                let url = link["navigationEndpoint"]?["commandMetadata"]?["webCommandMetadata"]?["url"]?.string ?? ""
                if browseId == "SPunlimited" || url.contains("/paid_memberships") {
                    let title = (link["title"]?.textValue() ?? "").lowercased()
                    let isUpsell = title.contains("get ") || title.contains("try ")
                        || title.contains("оформить") || title.contains("попробовать") || title.contains("купить")
                    let isBenefits = title.contains("benefits") || title.contains("преимуществ")
                        || title.contains("your premium") || title.contains("подписка")
                    if isBenefits && !isUpsell {
                        isPremium = true
                        break
                    }
                }
            }
        }

        return AccountInfo(
            displayName: displayName,
            handle: handle,
            avatarURL: avatarURL,
            isPremium: isPremium
        )
    }

    // MARK: - Watch Details (Minimal: Title, Channel, Actions, Description, Chapters, Comments Continuation)

    private static func likeStatus(_ status: String?) -> Bool? {
        switch status {
        case "LIKE": true
        case "DISLIKE", "INDIFFERENT": false
        default: nil
        }
    }

    public static func parseWatchDetails(videoId: String, data: Data) throws -> WatchDetails {
        let root = try responseRoot(data)
        return try parseWatchDetails(videoId: videoId, root: root)
    }

    static func parseWatchDetails(videoId: String, root rawRoot: JSONNode) throws -> WatchDetails {
        let root = try validateResponseRoot(rawRoot)
        // The returned details carry the requested ID. Validate explicit
        // response identity before attaching any button state to that ID.
        if let endpoint = root["currentVideoEndpoint"]?["watchEndpoint"],
           endpoint.keys?.contains("videoId") == true, endpoint["videoId"]?.string != videoId {
            throw InnerTubeError.invalidResponse
        }
        // Only primary watch results describe this video, never secondaryResults.
        guard let primary = root["contents"]?["twoColumnWatchNextResults"]?["results"]?["results"]?["contents"],
              primary.isArray else {
            throw InnerTubeError.invalidResponse
        }
        let contents = primary.array
        let hasEntityUpdates = !(root["frameworkUpdates"]?["entityBatchUpdate"]?["mutations"]?.array.isEmpty ?? true)
        let hasEngagementPanels = !(root["engagementPanels"]?.array.isEmpty ?? true)
        guard !contents.isEmpty || hasEntityUpdates || hasEngagementPanels else {
            throw InnerTubeError.invalidResponse
        }

        var title = ""
        var viewsText: String?
        var publishedText: String?
        var likeCountText: String?
        var buttonIsLiked: Bool?
        var buttonIsSavedToWatchLater: Bool?

        var channelName = ""
        var channelId: String?
        var channelAvatarURL: URL?
        var subscriberCountText: String?
        var buttonIsSubscribed: Bool?
        var descriptionText = ""
        var descriptionWasPresent = false

        var likeEntityKeys: Set<String> = []
        var subscribeEntityKeys: Set<String> = []
        var hasConflictingSubscribeButton = false
        var watchLaterEntityKeys: Set<String> = []
        var foreignWatchLaterKeys: Set<String> = []

        var commentsCountText: String?
        var commentsContinuation: String?

        for item in contents {
            if let primary = item["videoPrimaryInfoRenderer"] {
                title = primary["title"]?.textValue() ?? title
                let viewRenderer = primary["viewCount"]?["videoViewCountRenderer"]
                viewsText = viewRenderer?["shortViewCount"]?.textValue()
                    ?? viewRenderer?["viewCount"]?.textValue()
                    ?? primary["viewCount"]?.textValue()
                publishedText = primary["dateText"]?.textValue() ?? primary["relativeDateText"]?.textValue()

                if let menuRenderer = primary["videoActions"]?["menuRenderer"] {
                    let topButtons = menuRenderer["topLevelButtons"]?.array ?? []
                    let flexItems = menuRenderer["flexibleItems"]?.array ?? []
                    let menuItems = menuRenderer["items"]?.array ?? []

                    for button in topButtons {
                        if let segVM = button["segmentedLikeDislikeButtonViewModel"] {
                            for keyNode in segVM.collectAll(key: "likeStatusEntityKey") {
                                if let key = keyNode.string, !key.isEmpty {
                                    likeEntityKeys.insert(key)
                                }
                            }
                            for entityNode in segVM.collectAll(key: "likeStatusEntity") {
                                if let key = entityNode["key"]?.string, !key.isEmpty {
                                    likeEntityKeys.insert(key)
                                }
                            }
                            let likeButton = segVM["likeButtonViewModel"]?["likeButtonViewModel"]
                            let toggleVM = likeButton?["toggleButtonViewModel"]?["toggleButtonViewModel"]
                            let count = toggleVM?["defaultButtonViewModel"]?["buttonViewModel"]?["title"]?.string
                            if let count, !count.isEmpty {
                                likeCountText = count
                            }
                            if toggleVM?["isTogglingDisabled"]?.bool != true,
                               let status = likeStatus(likeButton?["likeStatusEntity"]?["likeStatus"]?.string) {
                                buttonIsLiked = status
                            }
                        } else if let segLegacy = button["segmentedLikeDislikeButtonRenderer"] {
                            let toggle = segLegacy["likeButton"]?["toggleButtonRenderer"]
                            likeCountText = toggle?["defaultText"]?.textValue() ?? likeCountText
                            if let toggled = toggle?["isToggled"]?.bool {
                                buttonIsLiked = toggled
                            }
                        }
                    }

                    for node in topButtons + flexItems + menuItems {
                        let wlEndpoints = node.collectAll(key: "playlistEditEndpoint").filter {
                            $0["playlistId"]?.string == "WL"
                        }
                        let hasForeignTarget = wlEndpoints.contains { endpoint in
                            (endpoint["actions"]?.array ?? []).contains {
                                targetsAnotherVideo($0, videoId: videoId)
                            }
                        }
                        let parsedWL = parseWatchLaterState(from: node, videoId: videoId)
                        let hasWatchLaterKey = !node.collectAll(key: "watchLaterStatusEntityKey").isEmpty
                        let isWatchLaterNode = hasWatchLaterKey
                            || parsedWL != nil
                            || !wlEndpoints.isEmpty
                            || nodeContainsWatchLaterIcon(node)

                        for keyNode in node.collectAll(key: "watchLaterStatusEntityKey") {
                            if let key = keyNode.string, !key.isEmpty {
                                if hasForeignTarget {
                                    foreignWatchLaterKeys.insert(key)
                                } else {
                                    watchLaterEntityKeys.insert(key)
                                }
                            }
                        }
                        if isWatchLaterNode {
                            for keyNode in node.collectAll(key: "statusEntityKey") {
                                if let key = keyNode.string, !key.isEmpty {
                                    if hasForeignTarget {
                                        foreignWatchLaterKeys.insert(key)
                                    } else {
                                        watchLaterEntityKeys.insert(key)
                                    }
                                }
                            }
                        }
                        if let parsedWL {
                            buttonIsSavedToWatchLater = parsedWL
                        }
                    }
                }
            }

            if let secondary = item["videoSecondaryInfoRenderer"] {
                let owner = secondary["owner"]?["videoOwnerRenderer"]
                channelName = owner?["title"]?.textValue() ?? channelName
                channelId = owner?["navigationEndpoint"]?["browseEndpoint"]?["browseId"]?.string ?? channelId
                let buttonChannelId = secondary["subscribeButton"]?["subscribeButtonRenderer"]?["channelId"]?.string
                    ?? secondary["subscribeButton"]?["subscribeButtonViewModel"]?["channelId"]?.string
                if channelId == nil { channelId = buttonChannelId }
                channelAvatarURL = owner?["thumbnail"]?.firstURL(preferringMaxWidth: 160) ?? channelAvatarURL
                subscriberCountText = owner?["subscriberCountText"]?.textValue() ?? subscriberCountText

                if let buttonChannelId, let channelId, buttonChannelId != channelId {
                    // Neither the flag nor its entity keys describe this owner.
                    hasConflictingSubscribeButton = true
                } else if let subscribeButton = secondary["subscribeButton"] {
                    for keyName in ["subscriptionStateEntityKey", "stateEntityStoreKey"] {
                        for keyNode in subscribeButton.collectAll(key: keyName) {
                            if let key = keyNode.string, !key.isEmpty {
                                subscribeEntityKeys.insert(key)
                            }
                        }
                    }
                    if let subBool = subscribeButton["subscribeButtonRenderer"]?["subscribed"]?.bool
                        ?? subscribeButton["subscribeButtonViewModel"]?["subscribed"]?.bool {
                        buttonIsSubscribed = subBool
                    }
                }

                if let attrDesc = secondary["attributedDescription"]?["content"]?.string {
                    descriptionText = attrDesc
                    descriptionWasPresent = true
                } else if let descRuns = secondary["description"]?.textValue() {
                    descriptionText = descRuns
                    descriptionWasPresent = true
                }
            }

            if let section = item["itemSectionRenderer"] {
                let identifier = section["sectionIdentifier"]?.string
                let headerRenderer = section["contents"]?.array.first?["commentsEntryPointHeaderRenderer"]
                if identifier == "comment-item-section" || headerRenderer != nil {
                    if let countText = headerRenderer?["commentCount"]?.textValue() {
                        commentsCountText = countText
                    }
                    for sub in section["contents"]?.array ?? [] {
                        if let renderer = sub["continuationItemRenderer"], let token = continuationToken(renderer) {
                            commentsContinuation = token
                        }
                    }
                }
            }
        }

        struct EntityStatusCandidate {
            let entityKey: String?
            let targetId: String?
            let value: Bool
        }

        func resolveEntityStatus(
            candidates: [EntityStatusCandidate],
            expectedKeys: Set<String>,
            expectedTargetId: String?,
            button: Bool?
        ) -> Bool? {
            if !expectedKeys.isEmpty {
                let keyMatches = candidates.filter { candidate in
                    guard let key = candidate.entityKey, expectedKeys.contains(key) else {
                        return false
                    }
                    if let expectedTargetId, !expectedTargetId.isEmpty, let targetId = candidate.targetId {
                        return targetId == expectedTargetId
                    }
                    return true
                }
                if let match = keyMatches.last {
                    return match.value
                }
            }

            if let expectedTargetId, !expectedTargetId.isEmpty {
                if let idMatch = candidates.last(where: { $0.targetId == expectedTargetId }) {
                    return idMatch.value
                }
            }

            // Legacy responses sometimes have only a single anonymous status.
            // With recommendations present it can describe a different card.
            if button == nil, root["contents"]?["twoColumnWatchNextResults"]?["secondaryResults"] == nil,
               expectedKeys.isEmpty, candidates.count == 1,
               let single = candidates.first,
               single.targetId == nil {
                return single.value
            }

            return nil
        }

        let mutations = root["frameworkUpdates"]?["entityBatchUpdate"]?["mutations"]?.array ?? []
        var likeCandidates: [EntityStatusCandidate] = []
        var subscribeCandidates: [EntityStatusCandidate] = []
        var watchLaterCandidates: [EntityStatusCandidate] = []

        for mutation in mutations {
            let mutationKey = mutation["entityKey"]?.string
            if let likeEntity = mutation["payload"]?["likeStatusEntity"],
               let liked = likeStatus(likeEntity["likeStatus"]?.string) {
                likeCandidates.append(EntityStatusCandidate(
                    entityKey: mutationKey ?? likeEntity["key"]?.string,
                    targetId: likeEntity["videoId"]?.string,
                    value: liked
                ))
            }
            if let subEntity = mutation["payload"]?["subscriptionStateEntity"],
               let subState = subEntity["subscribed"]?.bool,
               !hasConflictingSubscribeButton || subEntity["channelId"]?.string == channelId {
                subscribeCandidates.append(EntityStatusCandidate(
                    entityKey: mutationKey ?? subEntity["key"]?.string,
                    targetId: subEntity["channelId"]?.string,
                    value: subState
                ))
            }
            if let wlEntity = mutation["payload"]?["watchLaterStatusEntity"],
               let savedWL = wlEntity["isSaved"]?.bool {
                let key = mutationKey ?? wlEntity["key"]?.string
                let targetId = wlEntity["videoId"]?.string
                // Exclude unrelated keys before the single-candidate fallback too.
                if let key, foreignWatchLaterKeys.contains(key), targetId != videoId { continue }
                watchLaterCandidates.append(EntityStatusCandidate(
                    entityKey: key,
                    targetId: targetId,
                    value: savedWL
                ))
            }
        }

        let resolvedLike = resolveEntityStatus(
            candidates: likeCandidates,
            expectedKeys: likeEntityKeys,
            expectedTargetId: videoId,
            button: buttonIsLiked
        )
        let resolvedSubscribed = resolveEntityStatus(
            candidates: subscribeCandidates,
            expectedKeys: subscribeEntityKeys,
            expectedTargetId: channelId,
            button: buttonIsSubscribed
        )
        let resolvedWatchLater = resolveEntityStatus(
            candidates: watchLaterCandidates,
            expectedKeys: watchLaterEntityKeys,
            expectedTargetId: videoId,
            button: buttonIsSavedToWatchLater
        )

        let isLiked = resolvedLike ?? buttonIsLiked
        let isSubscribed = resolvedSubscribed ?? buttonIsSubscribed
        let isSavedToWatchLater = resolvedWatchLater ?? buttonIsSavedToWatchLater

        if commentsContinuation == nil, let panels = root["engagementPanels"]?.array {
            for panel in panels {
                guard let panelRenderer = panel["engagementPanelSectionListRenderer"],
                      panelRenderer["panelIdentifier"]?.string == "engagement-panel-comments-section" else {
                    continue
                }
                if let count = panelRenderer["header"]?["engagementPanelTitleHeaderRenderer"]?["contextualInfo"]?.textValue() {
                    commentsCountText = commentsCountText ?? count
                }
                if let content = panelRenderer["content"] {
                    commentsContinuation = firstContinuationItemToken(in: content)
                        ?? firstContinuationCommandToken(in: content)
                }
                if commentsContinuation == nil, let panelContents = panelRenderer["contents"] {
                    commentsContinuation = firstContinuationItemToken(in: panelContents)
                        ?? firstContinuationCommandToken(in: panelContents)
                }
                if commentsContinuation == nil {
                    for key in panelRenderer.dictionary.keys.sorted()
                    where key != "header" && key != "content" && key != "contents" {
                        guard let child = panelRenderer[key] else { continue }
                        if let token = firstContinuationItemToken(in: child)
                            ?? firstContinuationCommandToken(in: child) {
                            commentsContinuation = token
                            break
                        }
                    }
                }
                if commentsContinuation != nil {
                    break
                }
            }
        }

        var chapters = parseEngagementChapters(from: root)
        if chapters.isEmpty {
            chapters = parseChaptersFromDescription(descriptionText)
        }

        return WatchDetails(
            videoId: videoId,
            title: title,
            viewsText: viewsText,
            publishedText: publishedText,
            descriptionText: descriptionText,
            channelName: channelName,
            channelId: channelId,
            channelAvatarURL: channelAvatarURL,
            subscriberCountText: subscriberCountText,
            isSubscribed: isSubscribed,
            likeCountText: likeCountText,
            isLiked: isLiked,
            isSavedToWatchLater: isSavedToWatchLater,
            chapters: chapters,
            commentsCountText: commentsCountText,
            commentsContinuation: commentsContinuation,
            descriptionWasPresent: descriptionWasPresent,
            commentsAvailabilityKnown: commentsContinuation != nil || commentsCountText?.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
        )
    }

    private static let maxTimestampSeconds: TimeInterval = 31_536_000

    private static func validatedSecondsInt(_ value: TimeInterval) -> Int? {
        guard value.isFinite, value >= 0, value <= maxTimestampSeconds else {
            return nil
        }
        return Int(value.rounded(.down))
    }

    private static func targetsAnotherVideo(_ action: JSONNode, videoId: String) -> Bool {
        ["addedVideoId", "removedVideoId", "videoId"].contains { key in
            guard let id = action[key]?.string else { return false }
            return !id.isEmpty && id != videoId
        }
    }

    private static func nodeContainsWatchLaterIcon(_ node: JSONNode) -> Bool {
        for iconKey in ["iconType", "iconName"] {
            for candidate in node.collectAll(key: iconKey) {
                if let name = candidate.string,
                   name == "WATCH_LATER" || name == "WATCH_LATER_FILLED" {
                    return true
                }
            }
        }
        return false
    }

    private static func parseWatchLaterState(from node: JSONNode, videoId: String) -> Bool? {
        func state(for action: JSONNode, requireTarget: Bool = false) -> Bool? {
            guard !targetsAnotherVideo(action, videoId: videoId) else { return nil }
            if requireTarget {
                guard ["addedVideoId", "removedVideoId", "videoId"].contains(where: { action[$0]?.string == videoId }) else { return nil }
            }
            switch action["action"]?.string {
            case "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "ACTION_REMOVE_VIDEO": return true
            case "ACTION_ADD_VIDEO": return false
            default: return nil
            }
        }

        func iconSavedState(_ iconType: String?) -> Bool? {
            switch iconType {
            case "WATCH_LATER_FILLED": return true
            case "WATCH_LATER": return false
            default: return nil
            }
        }

        func wlEndpoints(in container: JSONNode?) -> [JSONNode] {
            guard let container else { return [] }
            return container.collectAll(key: "playlistEditEndpoint")
                .filter { $0["playlistId"]?.string == "WL" }
        }

        func actionState(in endpoints: [JSONNode]) -> Bool? {
            for endpoint in endpoints {
                for action in endpoint["actions"]?.array ?? [] {
                    if let saved = state(for: action) {
                        return saved
                    }
                }
            }
            return nil
        }

        if let rawToggleVM = node["toggleButtonViewModel"]
            ?? node["menuFlexibleItemRenderer"]?["topLevelButton"]?["toggleButtonViewModel"] {
            let toggleVM = rawToggleVM["toggleButtonViewModel"] ?? rawToggleVM
            let defaultButton = toggleVM["defaultButtonViewModel"]?["buttonViewModel"]
                ?? toggleVM["defaultButtonViewModel"]
            let toggledButton = toggleVM["toggledButtonViewModel"]?["buttonViewModel"]
                ?? toggleVM["toggledButtonViewModel"]

            let defaultIcon = defaultButton?["iconName"]?.string ?? defaultButton?["icon"]?["iconType"]?.string
            let toggledIcon = toggledButton?["iconName"]?.string ?? toggledButton?["icon"]?["iconType"]?.string
            let defaultEndpoints = wlEndpoints(in: defaultButton)
            let toggledEndpoints = wlEndpoints(in: toggledButton)

            let isWatchLaterToggle = iconSavedState(defaultIcon) != nil
                || iconSavedState(toggledIcon) != nil
                || !defaultEndpoints.isEmpty
                || !toggledEndpoints.isEmpty
            if isWatchLaterToggle {
                let allRelevantActions = (defaultEndpoints + toggledEndpoints)
                    .flatMap { $0["actions"]?.array ?? [] }
                guard !allRelevantActions.contains(where: { targetsAnotherVideo($0, videoId: videoId) }) else {
                    return nil
                }
                let defaultState = actionState(in: defaultEndpoints) ?? iconSavedState(defaultIcon)
                let toggledState = actionState(in: toggledEndpoints) ?? iconSavedState(toggledIcon)
                if let isToggled = toggleVM["isToggled"]?.bool {
                    if isToggled {
                        return toggledState ?? defaultState.map { !$0 } ?? true
                    } else {
                        return defaultState ?? toggledState.map { !$0 } ?? false
                    }
                }
                return defaultState
            }
        }

        if let toggle = node["toggleButtonRenderer"]
            ?? node["menuFlexibleItemRenderer"]?["topLevelButton"]?["toggleButtonRenderer"] {
            let defaultIcon = toggle["defaultIcon"]?["iconType"]?.string
            let toggledIcon = toggle["toggledIcon"]?["iconType"]?.string
            let defaultEndpoints = wlEndpoints(in: toggle["defaultServiceEndpoint"])
            let toggledEndpoints = wlEndpoints(in: toggle["toggledServiceEndpoint"])
            let isWatchLaterToggle = iconSavedState(defaultIcon) != nil
                || iconSavedState(toggledIcon) != nil
                || !defaultEndpoints.isEmpty
                || !toggledEndpoints.isEmpty
            if isWatchLaterToggle {
                let relevantActions = wlEndpoints(in: toggle)
                    .flatMap { $0["actions"]?.array ?? [] }
                // A toggle anchored to another video is not evidence for this video.
                guard !relevantActions.contains(where: { targetsAnotherVideo($0, videoId: videoId) }) else { return nil }
                let defaultState = actionState(in: defaultEndpoints) ?? iconSavedState(defaultIcon)
                let toggledState = actionState(in: toggledEndpoints) ?? iconSavedState(toggledIcon)
                if let isToggled = toggle["isToggled"]?.bool {
                    if isToggled {
                        return toggledState ?? defaultState.map { !$0 } ?? true
                    } else {
                        return defaultState ?? toggledState.map { !$0 } ?? false
                    }
                }
                return defaultState
            }
        }

        for endpoint in node.collectAll(key: "playlistEditEndpoint") {
            guard endpoint["playlistId"]?.string == "WL" else { continue }
            for action in endpoint["actions"]?.array ?? [] {
                if let saved = state(for: action, requireTarget: true) { return saved }
            }
        }

        return nil
    }

    private static func parseEngagementChapters(from root: JSONNode) -> [VideoChapter] {
        guard let panels = root["engagementPanels"]?.array else { return [] }

        func extractChapters(from panel: JSONNode) -> [VideoChapter] {
            let items = panel.collectAll(key: "macroMarkersListItemRenderer")
            var result: [VideoChapter] = []
            var seenIDs: Set<String> = []

            for (index, item) in items.enumerated() {
                guard let title = item["title"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else {
                    continue
                }
                let timeText = item["timeDescription"]?.textValue() ?? "0:00"
                let startSeconds: TimeInterval
                let safeIDSeconds: Int
                if let explicit = item["onTap"]?["watchEndpoint"]?["startTimeSeconds"]?.double,
                   let explicitInt = validatedSecondsInt(explicit) {
                    startSeconds = explicit
                    safeIDSeconds = explicitInt
                } else if let parsed = parseTimestampSeconds(timeText),
                          let parsedInt = validatedSecondsInt(parsed) {
                    startSeconds = parsed
                    safeIDSeconds = parsedInt
                } else {
                    continue
                }

                var chapterID = "\(index)_\(safeIDSeconds)"
                if !seenIDs.insert(chapterID).inserted {
                    var suffix = 1
                    while !seenIDs.insert("\(chapterID)_\(suffix)").inserted {
                        suffix += 1
                    }
                    chapterID = "\(chapterID)_\(suffix)"
                }

                result.append(
                    VideoChapter(
                        id: chapterID,
                        title: title,
                        startSeconds: startSeconds,
                        timeText: timeText,
                        thumbnailURL: item["thumbnail"]?.firstURL(preferringMaxWidth: 320)
                    )
                )
            }
            return result
        }

        let orderedPanels = panels.sorted { lhs, rhs in
            chapterPanelPriority(lhs) < chapterPanelPriority(rhs)
        }
        for panel in orderedPanels {
            let chapters = extractChapters(from: panel)
            if !chapters.isEmpty {
                return chapters
            }
        }
        return []
    }

    private static func chapterPanelPriority(_ panel: JSONNode) -> Int {
        guard let identifier = panel["engagementPanelSectionListRenderer"]?["panelIdentifier"]?.string?.lowercased() else {
            return 3
        }
        if identifier == "engagement-panel-macro-markers-description-chapters" {
            return 0
        }
        if identifier == "engagement-panel-macro-markers-auto-chapters" {
            return 1
        }
        if identifier.contains("chapters") || identifier.contains("macro-markers") {
            return 2
        }
        return 3
    }

    public static func parseChaptersFromDescription(_ description: String) -> [VideoChapter] {
        let lines = description.components(separatedBy: .newlines)
        let pattern = #"^\s*(?:(\d{1,2}):)?(\d{1,2}):(\d{2})\s*(?:[-–—•|:]\s*)?(.+?)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return []
        }

        var chapters: [VideoChapter] = []
        for (idx, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range) else {
                continue
            }

            let hours: Int
            if let hRange = Range(match.range(at: 1), in: line) {
                hours = Int(line[hRange]) ?? 0
            } else {
                hours = 0
            }
            guard let mRange = Range(match.range(at: 2), in: line),
                  let sRange = Range(match.range(at: 3), in: line),
                  let tRange = Range(match.range(at: 4), in: line) else {
                continue
            }

            let minutes = Int(line[mRange]) ?? 0
            let seconds = Int(line[sRange]) ?? 0
            guard minutes < 60, seconds < 60 else { continue }

            let totalSeconds = TimeInterval(hours * 3600 + minutes * 60 + seconds)
            let timeText = hours > 0
                ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                : String(format: "%d:%02d", minutes, seconds)
            let title = String(line[tRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            chapters.append(
                VideoChapter(
                    id: "desc_\(idx)_\(Int(totalSeconds))",
                    title: title,
                    startSeconds: totalSeconds,
                    timeText: timeText
                )
            )
        }

        return chapters.count >= 2 ? chapters : []
    }

    public static func parseTimestampSeconds(_ text: String) -> TimeInterval? {
        let rawParts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard rawParts.count == 2 || rawParts.count == 3 else {
            return nil
        }

        var parts: [Int] = []
        parts.reserveCapacity(rawParts.count)
        for part in rawParts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part),
                  value >= 0 else {
                return nil
            }
            parts.append(value)
        }

        let totalSeconds: Int
        if parts.count == 2 {
            let minutes = parts[0]
            let seconds = parts[1]
            guard seconds < 60 else { return nil }
            let mul = minutes.multipliedReportingOverflow(by: 60)
            guard !mul.overflow else { return nil }
            let sum = mul.partialValue.addingReportingOverflow(seconds)
            guard !sum.overflow else { return nil }
            totalSeconds = sum.partialValue
        } else {
            let hours = parts[0]
            let minutes = parts[1]
            let seconds = parts[2]
            guard minutes < 60, seconds < 60 else { return nil }
            let hMul = hours.multipliedReportingOverflow(by: 3600)
            let mMul = minutes.multipliedReportingOverflow(by: 60)
            guard !hMul.overflow, !mMul.overflow else { return nil }
            let hm = hMul.partialValue.addingReportingOverflow(mMul.partialValue)
            guard !hm.overflow else { return nil }
            let sum = hm.partialValue.addingReportingOverflow(seconds)
            guard !sum.overflow else { return nil }
            totalSeconds = sum.partialValue
        }

        let interval = TimeInterval(totalSeconds)
        guard interval <= maxTimestampSeconds else { return nil }
        return interval
    }

    // MARK: - Comments (2025/2026 Entity Mutations + Legacy CommentRenderer)

    public static func parseComments(data: Data) throws -> CommentsPage {
        let root = try responseRoot(data)
        return try parseComments(root: root)
    }

    static func parseComments(root rawRoot: JSONNode) throws -> CommentsPage {
        let root = try validateResponseRoot(rawRoot)
        let lists = try continuationLists(from: root, rejectMalformed: true)
        guard !lists.isEmpty else {
            throw InnerTubeError.invalidResponse
        }

        // Step 1: Index comment entity mutations by entityKey
        var entityPayloads: [String: JSONNode] = [:]
        let mutations = root["frameworkUpdates"]?["entityBatchUpdate"]?["mutations"]?.array ?? []
        for mutation in mutations {
            guard let key = mutation["entityKey"]?.string else { continue }
            if let commentPayload = mutation["payload"]?["commentEntityPayload"] {
                entityPayloads[key] = commentPayload
            }
        }

        // Step 2: Resolve comments and pagination continuation
        var comments: [CommentItem] = []
        var pagination = Pagination()

        for item in lists.flatMap(\.array) {
            let countBefore = comments.count
            if let thread = item["commentThreadRenderer"] {
                let replyRenderer = thread["replies"]?["commentRepliesRenderer"]
                let repliesContinuation = replyRenderer?["contents"]?.array
                    .compactMap { $0["continuationItemRenderer"].flatMap(continuationToken) }
                    .first
                let replyButtonText = replyRenderer?["viewReplies"]?["buttonRenderer"]?["text"]?.textValue()
                    ?? replyRenderer?["viewReplies"]?["buttonViewModel"]?["title"]?.textValue()

                if let viewModel = thread["commentViewModel"]?["commentViewModel"],
                   let comment = parseCommentViewModel(
                        viewModel,
                        entityPayloads: entityPayloads,
                        repliesContinuation: repliesContinuation,
                        fallbackReplyText: replyButtonText
                   ) {
                    comments.append(comment)
                } else if let legacy = thread["comment"]?["commentRenderer"],
                          let comment = parseLegacyCommentRenderer(
                            legacy,
                            repliesContinuation: repliesContinuation,
                            fallbackReplyText: replyButtonText
                          ) {
                    comments.append(comment)
                }
            } else if let viewModel = item["commentViewModel"],
                      let comment = parseCommentViewModel(
                        viewModel["commentViewModel"] ?? viewModel,
                        entityPayloads: entityPayloads,
                        repliesContinuation: nil,
                        fallbackReplyText: nil
                      ) {
                comments.append(comment)
            } else if let legacy = item["commentRenderer"],
                      let comment = parseLegacyCommentRenderer(
                        legacy,
                        repliesContinuation: nil,
                        fallbackReplyText: nil
                      ) {
                comments.append(comment)
            } else if let contRenderer = item["continuationItemRenderer"] {
                pagination.record(contRenderer)
            }
            // A valid sibling cannot make an unresolved row safe to drop.
            // Reject the batch so the caller retains both rows and retry token.
            if comments.count == countBefore, let keys = item.keys,
               keys.contains("commentThreadRenderer") || keys.contains("commentViewModel") || keys.contains("commentRenderer") {
                throw InnerTubeError.invalidResponse
            }
        }
        return CommentsPage(items: comments, continuation: try pagination.resolvedToken())
    }

    private static func parseCommentViewModel(
        _ viewModel: JSONNode,
        entityPayloads: [String: JSONNode],
        repliesContinuation: String?,
        fallbackReplyText: String?
    ) -> CommentItem? {
        guard let key = viewModel["commentKey"]?.string,
              let payload = entityPayloads[key] else {
            return nil
        }

        let properties = payload["properties"]
        let author = payload["author"]
        let toolbar = payload["toolbar"]

        let commentId = properties?["commentId"]?.string ?? key
        let contentText = properties?["content"]?.textValue() ?? ""
        let publishedText = properties?["publishedTime"]?.string ?? ""
        let authorName = author?["displayName"]?.string ?? ""
        let avatarURL = author?["avatarThumbnailUrl"]?.string.flatMap { JSONNode.normalizedURL(from: $0) }
        let isCreator = author?["isCreator"]?.bool ?? false

        let rawNotLiked = toolbar?["likeCountNotliked"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLiked = toolbar?["likeCountLiked"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLikes = (rawNotLiked?.isEmpty == false && rawNotLiked != "0") ? rawNotLiked : rawLiked
        let likeCountText = (rawLikes?.isEmpty == false && rawLikes != "0") ? rawLikes : nil

        let rawReplies = toolbar?["replyCount"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let replyCountText = (rawReplies?.isEmpty == false && rawReplies != "0") ? rawReplies : fallbackReplyText

        guard !contentText.isEmpty || !authorName.isEmpty else {
            return nil
        }

        return CommentItem(
            id: commentId,
            authorName: authorName,
            authorAvatarURL: avatarURL,
            authorIsCreator: isCreator,
            publishedText: publishedText,
            contentText: contentText,
            likeCountText: likeCountText,
            replyCountText: replyCountText,
            repliesContinuation: repliesContinuation
        )
    }

    private static func parseLegacyCommentRenderer(
        _ renderer: JSONNode,
        repliesContinuation: String?,
        fallbackReplyText: String?
    ) -> CommentItem? {
        guard let commentId = renderer["commentId"]?.string else {
            return nil
        }
        let authorName = renderer["authorText"]?.textValue() ?? ""
        let contentText = renderer["contentText"]?.textValue() ?? ""
        let publishedText = renderer["publishedTimeText"]?.textValue() ?? ""
        let avatarURL = renderer["authorThumbnail"]?.firstURL(preferringMaxWidth: 160)
        let isCreator = renderer["authorIsChannelOwner"]?.bool ?? false
        let rawLikes = renderer["voteCount"]?.textValue()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let likeCountText = (rawLikes?.isEmpty == false && rawLikes != "0") ? rawLikes : nil

        let replyCountInt = renderer["replyCount"]?.int
        let replyCountText: String? = if let replyCountInt, replyCountInt > 0 {
            "\(replyCountInt)"
        } else {
            fallbackReplyText
        }

        return CommentItem(
            id: commentId,
            authorName: authorName,
            authorAvatarURL: avatarURL,
            authorIsCreator: isCreator,
            publishedText: publishedText,
            contentText: contentText,
            likeCountText: likeCountText,
            replyCountText: replyCountText,
            repliesContinuation: repliesContinuation
        )
    }
}
