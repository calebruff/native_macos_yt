import Foundation
import Testing
@testable import VelaCore

@Suite
struct SubscriptionEvidenceTests {
    @Test func onlyPrimarySubscriptionRowsAreEvidence() {
        let data = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{
          "tabs":[
            {"tabRenderer":{"selected":false,"content":{"gridRenderer":{"items":[
              {"channelRenderer":{"channelId":"UCother","title":{"simpleText":"Other"}}}
            ]}}}},
            {"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[
              {"itemSectionRenderer":{"contents":[
                {"channelRenderer":{"channelId":"UCfirst","title":{"simpleText":"One"}}},
                {"channelRenderer":{"channelId":"UCfalse","title":{"simpleText":"No"},
                  "subscribeButton":{"subscribeButtonRenderer":{"subscribed":false}}}},
                {"channelRenderer":{"channelId":"UCmismatch","title":{"simpleText":"Mismatch"},
                  "subscribeButton":{"subscribeButtonRenderer":{"channelId":"UCother","subscribed":true}}}},
                {"gridRenderer":{"items":[
                  {"gridChannelRenderer":{"channelId":"UCsecond","title":{"simpleText":"Two"}}}
                ]}},
                {"shelfRenderer":{"content":{"gridRenderer":{"items":[
                  {"channelRenderer":{"channelId":"UCshelf","title":{"simpleText":"Suggested"}}}
                ]}}}}
              ]}}
            ]}}}}
          ],
          "secondaryContents":{"channelRenderer":{"channelId":"UCside","title":{"simpleText":"Side"}}}
        }}}
        """#.utf8)
        let channels = InnerTubeParsers.parseSubscribedChannels(guideData: nil, channelsBrowseData: data)
        #expect(channels.map(\.id) == ["UCfirst", "UCsecond"])
    }

    @Test(arguments: [true, false], ["subscribeButtonRenderer", "subscribeButtonViewModel"])
    func conflictingButtonCannotDonateItsKeyOrStatus(value: Bool, renderer: String) throws {
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"videoPrimaryInfoRenderer":{"title":{"simpleText":"Example"}}},
          {"videoSecondaryInfoRenderer":{
            "owner":{"videoOwnerRenderer":{"navigationEndpoint":{"browseEndpoint":{"browseId":"UCowner"}}}},
            "subscribeButton":{"\#(renderer)":{
              "channelId":"UCother","subscribed":\#(value),"subscriptionStateEntityKey":"OTHER"}}
          }}
        ]}}}},
        "frameworkUpdates":{"entityBatchUpdate":{"mutations":[
          {"entityKey":"OTHER","payload":{"subscriptionStateEntity":{"subscribed":\#(value)}}}
        ]}}}
        """#.utf8)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
        #expect(details.channelId == "UCowner")
        #expect(details.subscriptionStatus == nil)
    }
}
