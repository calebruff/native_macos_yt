import Foundation
import Testing
@testable import VelaCore

@Suite
struct PlaylistParsingRegressionTests {
    private let row = #"{"playlistVideoRenderer":{"videoId":"A","title":"Alpha"}}"#
    private let next = #"{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"next"}}}}"#
    private let recommendations = #"""
        {"shelfRenderer":{"items":[
          {"videoRenderer":{"videoId":"Z","title":"Suggestion"}},
          {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"shelf"}}}}
        ]}}
        """#

    private func parse(_ contents: String, library: String? = nil) throws -> FeedPage {
        let data = Data(#"{"contents":\#(contents)}"#.utf8)
        return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true, libraryPlaylistID: library)
    }

    @Test(arguments: ["WL", "LL"])
    func singleSectionChainKeepsOnlyItsDirectRowsAndCursor(library: String) throws {
        let contents = #"""
        {"sectionListRenderer":{"contents":[
          \#(recommendations),
          {"itemSectionRenderer":{"contents":[\#(row),\#(next),\#(recommendations)]}}
        ]}}
        """#
        let page = try parse(contents, library: library)
        #expect(page.items.map(\.id) == ["A"] && page.continuation == "next")
    }

    @Test(arguments: ["WL", "LL"])
    func rejectCompetingSectionsAndUnownedCursor(library: String) {
        let list = #"{"playlistVideoListRenderer":{"playlistId":"\#(library)","contents":[\#(row)]}}"#
        let section = #"{"itemSectionRenderer":{"contents":[\#(row)]}}"#
        for other in [next, list, section, "null"] {
            let contents = #"{"sectionListRenderer":{"contents":[\#(list),\#(other)]}}"#
            #expect(throws: InnerTubeError.self) { try parse(contents, library: library) }
        }
    }

    @Test func ordinaryFeedKeepsSiblingSectionsAndPageToken() throws {
        let contents = #"""
        {"sectionListRenderer":{"contents":[
          {"itemSectionRenderer":{"contents":[\#(row)]}},
          {"playlistVideoListRenderer":{"playlistId":"PL","contents":[
            {"playlistVideoRenderer":{"videoId":"B","title":"Beta"}}
          ]}},
          \#(next)
        ]}}
        """#
        let page = try parse(contents)
        #expect(page.items.map(\.id) == ["A", "B"] && page.continuation == "next")
    }

    @Test func incompleteLockupDoesNotEndLibraryTraversal() {
        for incomplete in [
            #"{"contentType":"LOCKUP_CONTENT_TYPE_VIDEO","contentId":"B"}"#,
            #"{"contentType":"LOCKUP_CONTENT_TYPE_VIDEO","metadata":{"lockupMetadataViewModel":{"title":"Beta"}}}"#,
            #"{"contentId":"B","metadata":{"lockupMetadataViewModel":{"title":" "}}}"#
        ] {
            let data = Data(#"""
            {"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[
              \#(row), {"richItemRenderer":{"content":{"lockupViewModel":\#(incomplete)}}}
            ]}}]}
            """#.utf8)
            #expect(throws: InnerTubeError.self) {
                try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true, libraryPlaylistID: "WL")
            }
        }
    }

    @Test func intentionalLockupFilteringDoesNotInvalidatePlaylist() throws {
        let contents = #"""
        {"playlistVideoListRenderer":{"contents":[
          {"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_PLAYLIST"}},
          {"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_VIDEO","contentId":"short",
            "contentImage":{"thumbnailViewModel":{"overlays":[
              {"thumbnailOverlayBadgeViewModel":{"thumbnailBadges":[{"badgeViewModel":{"text":"Shorts"}}]}}
            ]}}
          }},
          {"lockupViewModel":{"contentId":"B","metadata":{"lockupMetadataViewModel":{"title":"Beta"}}}},
          \#(row), \#(next)
        ]}}
        """#
        let page = try parse(contents, library: "LL")
        #expect(page.items.map(\.id) == ["B", "A"] && page.continuation == "next")
    }

    private func details(currentID: String, like: String) throws -> WatchDetails {
        let data = Data(#"""
        {"currentVideoEndpoint":{"watchEndpoint":{"videoId":"\#(currentID)"}},
         "contents":{"twoColumnWatchNextResults":{
           "results":{"results":{"contents":[{"videoPrimaryInfoRenderer":{"title":"Alpha"}}]}},
           "secondaryResults":{"currentVideoEndpoint":{"watchEndpoint":{"videoId":"other"}}}
         }},
         "frameworkUpdates":{"entityBatchUpdate":{"mutations":[
           {"payload":{"likeStatusEntity":{"videoId":"A","likeStatus":"\#(like)"}}}
         ]}}}
        """#.utf8)
        return try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
    }

    @Test func validatePrimaryEndpointAndKeepUnknownStatusUnspecified() throws {
        #expect(throws: InnerTubeError.self) { try details(currentID: "B", like: "LIKE") }
        #expect(try details(currentID: "A", like: "UNKNOWN").likeStatus == nil)
        #expect(try details(currentID: "A", like: "LIKE").likeStatus == true)
        #expect(try details(currentID: "A", like: "INDIFFERENT").likeStatus == false)
        #expect(try details(currentID: "A", like: "DISLIKE").likeStatus == false)
    }

    @Test(arguments: ["null", #"{"commentThreadRenderer":null}"#, #"{"commentViewModel":null}"#, #"{"commentRenderer":null}"#])
    func malformedEntryCannotHideInSecondCommentList(broken: String) {
        let data = Data(#"""
        {"onResponseReceivedEndpoints":[
          {"reloadContinuationItemsCommand":{"continuationItems":[{"commentRenderer":{"commentId":"q"}}]}},
          {"appendContinuationItemsAction":{"continuationItems":[\#(broken)]}}
        ]}
        """#.utf8)
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseComments(data: data) }
    }
}
