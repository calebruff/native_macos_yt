import Foundation
import Testing
@testable import VelaCore

@Suite("ContentFilter and InnerTubeParsers")
struct ContentFilterAndParserTests {

    @Test("Home feed keeps standard videos and strictly removes Shorts, playlists, podcasts, community posts, mixes, and ads")
    func homeFeedStrictFiltering() throws {
        let json = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "richGridRenderer": {
                        "contents": [
                          {
                            "richItemRenderer": {
                              "content": {
                                "lockupViewModel": {
                                  "contentId": "vid_modern_01",
                                  "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                                  "rendererContext": {
                                    "commandContext": {
                                      "onTap": {
                                        "innertubeCommand": {
                                          "commandMetadata": {
                                            "webCommandMetadata": { "url": "/watch?v=vid_modern_01" }
                                          },
                                          "watchEndpoint": { "videoId": "vid_modern_01" }
                                        }
                                      }
                                    }
                                  },
                                  "contentImage": {
                                    "thumbnailViewModel": {
                                      "image": {
                                        "sources": [
                                          { "url": "https://i.ytimg.com/vi/vid_modern_01/hq720.jpg", "width": 720, "height": 404 }
                                        ]
                                      },
                                      "overlays": [
                                        {
                                          "thumbnailBottomOverlayViewModel": {
                                            "progressBar": {
                                              "thumbnailOverlayProgressBarViewModel": { "startPercent": 45 }
                                            },
                                            "badges": [
                                              { "thumbnailBadgeViewModel": { "text": "14:22" } }
                                            ]
                                          }
                                        }
                                      ]
                                    }
                                  },
                                  "metadata": {
                                    "lockupMetadataViewModel": {
                                      "title": { "content": "Modern Swift 6.4 Concurrency Deep Dive" },
                                      "image": {
                                        "decoratedAvatarViewModel": {
                                          "avatar": {
                                            "avatarViewModel": {
                                              "image": {
                                                "sources": [{ "url": "//yt3.ggpht.com/avatar1=s88", "width": 88, "height": 88 }]
                                              }
                                            }
                                          },
                                          "rendererContext": {
                                            "commandContext": {
                                              "onTap": {
                                                "innertubeCommand": {
                                                  "browseEndpoint": { "browseId": "UC_SWIFT_DEV" }
                                                }
                                              }
                                            }
                                          }
                                        }
                                      },
                                      "metadata": {
                                        "contentMetadataViewModel": {
                                          "metadataRows": [
                                            { "metadataParts": [{ "text": { "content": "Swift Channel" } }] },
                                            { "metadataParts": [{ "text": { "content": "120K views" } }, { "text": { "content": "2 days ago" } }] }
                                          ]
                                        }
                                      }
                                    }
                                  }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "videoRenderer": {
                                  "videoId": "vid_legacy_02",
                                  "title": { "runs": [{ "text": "Building Liquid Glass Apps on macOS 27" }] },
                                  "ownerText": {
                                    "runs": [{
                                      "text": "Mac Builders",
                                      "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_MAC_BUILD" } }
                                    }]
                                  },
                                  "lengthText": { "simpleText": "21:05" },
                                  "shortViewCountText": { "simpleText": "45K views" },
                                  "publishedTimeText": { "simpleText": "1 week ago" },
                                  "thumbnail": {
                                    "thumbnails": [{ "url": "https://i.ytimg.com/vi/vid_legacy_02/hqdefault.jpg", "width": 480, "height": 360 }]
                                  }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "lockupViewModel": {
                                  "contentId": "PL_MIX_123",
                                  "contentType": "LOCKUP_CONTENT_TYPE_PLAYLIST",
                                  "metadata": { "lockupMetadataViewModel": { "title": { "content": "Recommended Playlist Mix" } } }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "lockupViewModel": {
                                  "contentId": "POD_123",
                                  "contentType": "LOCKUP_CONTENT_TYPE_PODCAST",
                                  "metadata": { "lockupMetadataViewModel": { "title": { "content": "Podcast Shelf Entry" } } }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "lockupViewModel": {
                                  "contentId": "short_badge_item",
                                  "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                                  "contentImage": {
                                    "thumbnailViewModel": {
                                      "overlays": [
                                        {
                                          "thumbnailOverlayBadgeViewModel": {
                                            "thumbnailBadges": [
                                              { "badgeViewModel": { "text": "SHORTS", "style": "BADGE_STYLE_TYPE_SHORTS" } }
                                            ]
                                          }
                                        }
                                      ]
                                    }
                                  },
                                  "metadata": { "lockupMetadataViewModel": { "title": { "content": "Sneaky Short" } } }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "shortsLockupViewModel": { "entityId": "short_vm_1" }
                              }
                            }
                          },
                          {
                            "richSectionRenderer": {
                              "content": {
                                "richShelfRenderer": {
                                  "title": { "runs": [{ "text": "Shorts" }] },
                                  "contents": [
                                    { "richItemRenderer": { "content": { "videoRenderer": { "videoId": "blocked_inside_shelf", "title": { "simpleText": "Blocked" } } } } }
                                  ]
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "backstagePostThreadRenderer": {
                                  "post": { "backstagePostRenderer": { "postId": "post_1" } }
                                }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "radioRenderer": { "playlistId": "RD_123" }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "adSlotRenderer": { "adSlotMetadata": {} }
                              }
                            }
                          },
                          {
                            "richItemRenderer": {
                              "content": {
                                "videoRenderer": {
                                  "videoId": "vid_short_url",
                                  "title": { "simpleText": "Vertical Clip" },
                                  "navigationEndpoint": {
                                    "commandMetadata": { "webCommandMetadata": { "url": "/shorts/vid_short_url" } }
                                  }
                                }
                              }
                            }
                          },
                          {
                            "continuationItemRenderer": {
                              "continuationEndpoint": {
                                "continuationCommand": { "token": "CONT_HOME_NEXT" }
                              }
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let page = try InnerTubeParsers.parseFeed(data: Data(json.utf8), allowShelfSections: false)
        #expect(page.items.count == 2)
        #expect(page.continuation == "CONT_HOME_NEXT")

        let first = page.items[0]
        #expect(first.id == "vid_modern_01")
        #expect(first.title == "Modern Swift 6.4 Concurrency Deep Dive")
        #expect(first.channelName == "Swift Channel")
        #expect(first.channelId == "UC_SWIFT_DEV")
        #expect(first.channelAvatarURL?.absoluteString == "https://yt3.ggpht.com/avatar1=s88")
        #expect(first.durationText == "14:22")
        #expect(first.watchedProgress == 0.45)
        #expect(first.viewsText == "120K views")
        #expect(first.publishedText == "2 days ago")

        let second = page.items[1]
        #expect(second.id == "vid_legacy_02")
        #expect(second.channelName == "Mac Builders")
        #expect(second.channelId == "UC_MAC_BUILD")
        #expect(second.durationText == "21:05")
    }

    @Test("Subscriptions parses guide channels including collapsible items and filters Shorts inside feed shelves")
    func subscriptionsAndChannels() throws {
        let guideJSON = """
        {
          "items": [
            {
              "guideSubscriptionsSectionRenderer": {
                "items": [
                  {
                    "guideEntryRenderer": {
                      "title": "All Subscriptions",
                      "navigationEndpoint": { "browseEndpoint": { "browseId": "FEchannels" } }
                    }
                  },
                  {
                    "guideEntryRenderer": {
                      "formattedTitle": { "simpleText": "Channel Alpha" },
                      "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_ALPHA" } },
                      "thumbnail": { "thumbnails": [{ "url": "https://yt3.ggpht.com/alpha.jpg", "width": 88, "height": 88 }] },
                      "badges": { "liveBroadcasting": true }
                    }
                  },
                  {
                    "guideCollapsibleEntryRenderer": {
                      "expandableItems": [
                        {
                          "guideEntryRenderer": {
                            "title": "Channel Beta",
                            "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_BETA" } },
                            "presentationStyle": "GUIDE_ENTRY_PRESENTATION_STYLE_NEW_CONTENT"
                          }
                        }
                      ]
                    }
                  }
                ]
              }
            }
          ]
        }
        """

        let channels = InnerTubeParsers.parseSubscribedChannels(guideData: Data(guideJSON.utf8), channelsBrowseData: nil)
        #expect(channels.count == 2)
        #expect(channels[0].id == "UC_ALPHA")
        #expect(channels[0].isLive == true)
        #expect(channels[1].id == "UC_BETA")
        #expect(channels[1].hasNewContent == true)

        let subsFeedJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "sectionListRenderer": {
                        "contents": [
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "shelfRenderer": {
                                    "title": { "runs": [{ "text": "Today" }] },
                                    "content": {
                                      "gridRenderer": {
                                        "items": [
                                          {
                                            "gridVideoRenderer": {
                                              "videoId": "sub_vid_1",
                                              "title": { "simpleText": "Weekly Engineering Update" },
                                              "shortBylineText": { "runs": [{ "text": "Channel Alpha" }] },
                                              "lengthText": { "simpleText": "09:15" }
                                            }
                                          }
                                        ]
                                      }
                                    }
                                  }
                                }
                              ]
                            }
                          },
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "reelShelfRenderer": {
                                    "items": [
                                      { "reelItemRenderer": { "videoId": "sub_short_1" } }
                                    ]
                                  }
                                }
                              ]
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let subsPage = try InnerTubeParsers.parseFeed(data: Data(subsFeedJSON.utf8), allowShelfSections: true)
        #expect(subsPage.items.count == 1)
        #expect(subsPage.items[0].id == "sub_vid_1")
    }

    @Test("Watch details parses primary info, description, chapters, and comments continuation while ignoring recommendations")
    func watchDetailsParsing() throws {
        let nextJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "title": { "runs": [{ "text": "Architecture Walkthrough" }] },
                        "viewCount": {
                          "videoViewCountRenderer": { "shortViewCount": { "simpleText": "18K views" } }
                        },
                        "dateText": { "simpleText": "Nov 28, 2026" },
                        "videoActions": {
                          "menuRenderer": {
                            "topLevelButtons": [
                              {
                                "segmentedLikeDislikeButtonViewModel": {
                                  "likeButtonViewModel": {
                                    "likeButtonViewModel": {
                                      "likeStatusEntity": { "likeStatus": "LIKE" },
                                      "toggleButtonViewModel": {
                                        "toggleButtonViewModel": {
                                          "isTogglingDisabled": false,
                                          "defaultButtonViewModel": {
                                            "buttonViewModel": { "title": "1.2K" }
                                          }
                                        }
                                      }
                                    }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    },
                    {
                      "videoSecondaryInfoRenderer": {
                        "owner": {
                          "videoOwnerRenderer": {
                            "title": { "runs": [{ "text": "Native Builders" }] },
                            "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_NATIVE" } },
                            "subscriberCountText": { "simpleText": "85K subscribers" }
                          }
                        },
                        "subscribeButton": {
                          "subscribeButtonRenderer": { "subscribed": true }
                        },
                        "attributedDescription": {
                          "content": "00:00 Intro\\n02:30 Core Layer\\n07:45 Playback"
                        }
                      }
                    },
                    {
                      "itemSectionRenderer": {
                        "sectionIdentifier": "comment-item-section",
                        "contents": [
                          {
                            "commentsEntryPointHeaderRenderer": {
                              "commentCount": { "simpleText": "94" }
                            }
                          },
                          {
                            "continuationItemRenderer": {
                              "continuationEndpoint": {
                                "continuationCommand": { "token": "CONT_COMMENTS_1" }
                              }
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              },
              "secondaryResults": {
                "secondaryResults": {
                  "results": [
                    { "compactVideoRenderer": { "videoId": "noise_up_next", "title": { "simpleText": "Noise" } } }
                  ]
                }
              }
            }
          }
        }
        """

        let details = try InnerTubeParsers.parseWatchDetails(videoId: "watch_01", data: Data(nextJSON.utf8))
        #expect(details.videoId == "watch_01")
        #expect(details.title == "Architecture Walkthrough")
        #expect(details.viewsText == "18K views")
        #expect(details.publishedText == "Nov 28, 2026")
        #expect(details.likeCountText == "1.2K")
        #expect(details.isLiked == true)
        #expect(details.channelName == "Native Builders")
        #expect(details.channelId == "UC_NATIVE")
        #expect(details.isSubscribed == true)
        #expect(details.commentsCountText == "94")
        #expect(details.commentsContinuation == "CONT_COMMENTS_1")
        #expect(details.chapters.count == 3)
        #expect(details.chapters[1].title == "Core Layer")
        #expect(details.chapters[1].startSeconds == 150)
    }

    @Test("Comments parser joins commentViewModel entityKey with frameworkUpdates mutations and preserves replies & pagination")
    func commentsMutationJoin() throws {
        let commentsJSON = """
        {
          "onResponseReceivedEndpoints": [
            {
              "reloadContinuationItemsCommand": {
                "continuationItems": [
                  {
                    "commentThreadRenderer": {
                      "commentViewModel": {
                        "commentViewModel": { "commentKey": "COMMENT_KEY_1" }
                      },
                      "replies": {
                        "commentRepliesRenderer": {
                          "contents": [
                            {
                              "continuationItemRenderer": {
                                "continuationEndpoint": {
                                  "continuationCommand": { "token": "CONT_REPLIES_1" }
                                }
                              }
                            }
                          ]
                        }
                      }
                    }
                  },
                  {
                    "commentThreadRenderer": {
                      "comment": {
                        "commentRenderer": {
                          "commentId": "legacy_c2",
                          "authorText": { "simpleText": "Legacy User" },
                          "contentText": { "runs": [{ "text": "Great breakdown!" }] },
                          "publishedTimeText": { "runs": [{ "text": "3 hours ago" }] },
                          "voteCount": { "simpleText": "7" }
                        }
                      }
                    }
                  },
                  {
                    "continuationItemRenderer": {
                      "continuationEndpoint": {
                        "continuationCommand": { "token": "CONT_COMMENTS_2" }
                      }
                    }
                  }
                ]
              }
            }
          ],
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                {
                  "entityKey": "COMMENT_KEY_1",
                  "payload": {
                    "commentEntityPayload": {
                      "properties": {
                        "commentId": "modern_c1",
                        "content": { "content": "Pinned note with details" },
                        "publishedTime": "1 day ago"
                      },
                      "author": {
                        "displayName": "Channel Owner",
                        "avatarThumbnailUrl": "https://yt3.ggpht.com/owner.jpg",
                        "isCreator": true
                      },
                      "toolbar": {
                        "likeCountNotliked": "42",
                        "replyCount": "3"
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let page = try InnerTubeParsers.parseComments(data: Data(commentsJSON.utf8))
        #expect(page.items.count == 2)
        #expect(page.continuation == "CONT_COMMENTS_2")

        let first = page.items[0]
        #expect(first.id == "modern_c1")
        #expect(first.authorName == "Channel Owner")
        #expect(first.authorIsCreator == true)
        #expect(first.contentText == "Pinned note with details")
        #expect(first.likeCountText == "42")
        #expect(first.replyCountText == "3")
        #expect(first.repliesContinuation == "CONT_REPLIES_1")

        let second = page.items[1]
        #expect(second.id == "legacy_c2")
        #expect(second.authorName == "Legacy User")
        #expect(second.contentText == "Great breakdown!")
        #expect(second.likeCountText == "7")
    }

    @Test("Account parser detects YouTube Premium from topbar logo and account menu while ignoring upsell prompts")
    func accountPremiumDetection() {
        let topbarPremiumJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_PREMIUM_LOGO" },
                  "tooltipText": { "runs": [{ "text": "YouTube Home" }] }
                }
              }
            }
          }
        }
        """

        let menuJSON = """
        {
          "actions": [
            {
              "openPopupAction": {
                "popup": {
                  "multiPageMenuRenderer": {
                    "header": {
                      "activeAccountHeaderRenderer": {
                        "accountName": { "simpleText": "Caleb Ruff" },
                        "channelHandle": { "simpleText": "@calebruff" },
                        "accountPhoto": {
                          "thumbnails": [{ "url": "https://yt3.ggpht.com/me=s88", "width": 88, "height": 88 }]
                        }
                      }
                    },
                    "sections": [
                      {
                        "multiPageMenuSectionRenderer": {
                          "items": [
                            {
                              "compactLinkRenderer": {
                                "title": { "simpleText": "Your Premium benefits" },
                                "navigationEndpoint": { "browseEndpoint": { "browseId": "SPunlimited" } }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            }
          ]
        }
        """

        let premiumInfo = InnerTubeParsers.parseAccountInfo(
            accountMenuData: Data(menuJSON.utf8),
            topbarData: Data(topbarPremiumJSON.utf8)
        )
        #expect(premiumInfo.isPremium == true)
        #expect(premiumInfo.displayName == "Caleb Ruff")
        #expect(premiumInfo.handle == "@calebruff")
        #expect(premiumInfo.avatarURL?.absoluteString == "https://yt3.ggpht.com/me=s88")

        let standardTopbarJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_LOGO" }
                }
              }
            }
          }
        }
        """

        let upsellMenuJSON = """
        {
          "compactLinkRenderer": {
            "title": { "simpleText": "Get YouTube Premium" },
            "navigationEndpoint": { "browseEndpoint": { "browseId": "SPunlimited" } }
          }
        }
        """

        let standardInfo = InnerTubeParsers.parseAccountInfo(
            accountMenuData: Data(upsellMenuJSON.utf8),
            topbarData: Data(standardTopbarJSON.utf8)
        )
        #expect(standardInfo.isPremium == false)
    }

    @Test("Playlist latest thumbnail picks last item in manual order and first item when sorted newest-first")
    func playlistLatestVideoThumbnail() throws {
        let manualOrderJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "sectionListRenderer": {
                        "contents": [
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "playlistVideoListRenderer": {
                                    "contents": [
                                      {
                                        "playlistVideoRenderer": {
                                          "videoId": "first_vid",
                                          "title": { "simpleText": "Oldest Added" },
                                          "thumbnail": { "thumbnails": [{ "url": "https://i.ytimg.com/vi/first_vid/hqdefault.jpg", "width": 480, "height": 360 }] }
                                        }
                                      },
                                      {
                                        "playlistVideoRenderer": {
                                          "videoId": "last_vid",
                                          "title": { "simpleText": "Newest Added" },
                                          "thumbnail": { "thumbnails": [{ "url": "https://i.ytimg.com/vi/last_vid/hqdefault.jpg", "width": 480, "height": 360 }] }
                                        }
                                      }
                                    ]
                                  }
                                }
                              ]
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let manualThumb = try InnerTubeParsers.parsePlaylistLatestThumbnail(data: Data(manualOrderJSON.utf8))
        #expect(manualThumb?.absoluteString == "https://i.ytimg.com/vi/last_vid/hqdefault.jpg")

        let newestFirstJSON = """
        {
          "sortFilterSubMenuRenderer": {
            "subMenuItems": [
              { "title": "Date added (newest)", "selected": true },
              { "title": "Date added (oldest)", "selected": false }
            ]
          },
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "sectionListRenderer": {
                        "contents": [
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "playlistVideoListRenderer": {
                                    "contents": [
                                      {
                                        "playlistVideoRenderer": {
                                          "videoId": "top_newest_vid",
                                          "title": { "simpleText": "Newest Added" },
                                          "thumbnail": { "thumbnails": [{ "url": "https://i.ytimg.com/vi/top_newest_vid/hqdefault.jpg", "width": 480, "height": 360 }] }
                                        }
                                      },
                                      {
                                        "playlistVideoRenderer": {
                                          "videoId": "bottom_oldest_vid",
                                          "title": { "simpleText": "Oldest Added" },
                                          "thumbnail": { "thumbnails": [{ "url": "https://i.ytimg.com/vi/bottom_oldest_vid/hqdefault.jpg", "width": 480, "height": 360 }] }
                                        }
                                      }
                                    ]
                                  }
                                }
                              ]
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let newestThumb = try InnerTubeParsers.parsePlaylistLatestThumbnail(data: Data(newestFirstJSON.utf8))
        #expect(newestThumb?.absoluteString == "https://i.ytimg.com/vi/top_newest_vid/hqdefault.jpg")
    }

    @Test("Account parser falls back to topbarMenuButtonRenderer avatar when account_menu has no photo")
    func topbarAvatarFallback() {
        let topbarWithAvatarJSON = """
        {
          "topbar": {
            "desktopTopbarRenderer": {
              "topbarButtons": [
                {
                  "topbarMenuButtonRenderer": {
                    "avatar": {
                      "thumbnails": [
                        { "url": "//yt3.ggpht.com/topbar_user=s88", "width": 88, "height": 88 }
                      ]
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let minimalMenuJSON = """
        {
          "actions": [
            {
              "openPopupAction": {
                "popup": {
                  "multiPageMenuRenderer": {
                    "header": {
                      "activeAccountHeaderRenderer": {
                        "accountName": { "simpleText": "Caleb Ruff" }
                      }
                    }
                  }
                }
              }
            }
          ]
        }
        """

        let info = InnerTubeParsers.parseAccountInfo(
            accountMenuData: Data(minimalMenuJSON.utf8),
            topbarData: Data(topbarWithAvatarJSON.utf8)
        )
        #expect(info.displayName == "Caleb Ruff")
        #expect(info.avatarURL?.absoluteString == "https://yt3.ggpht.com/topbar_user=s88")
        #expect(InnerTubeParsers.parseTopbarAvatarURL(data: Data(topbarWithAvatarJSON.utf8))?.absoluteString == "https://yt3.ggpht.com/topbar_user=s88")
    }

    @Test("Chapter timestamps clamp invalid or overflowing values without trapping")
    func chapterTimestampBoundsSafety() throws {
        #expect(InnerTubeParsers.parseTimestampSeconds("120:00") == 7_200)
        #expect(InnerTubeParsers.parseTimestampSeconds("01:02:03") == 3_723)
        #expect(InnerTubeParsers.parseTimestampSeconds("-5:10") == nil)
        #expect(InnerTubeParsers.parseTimestampSeconds("05:65") == nil)
        #expect(InnerTubeParsers.parseTimestampSeconds("\(Int.max):00") == nil)

        let huge = 1e30
        let jsonObject: [String: Any] = [
            "contents": [
                "twoColumnWatchNextResults": [
                    "results": [
                        "results": [
                            "contents": [
                                [
                                    "videoPrimaryInfoRenderer": [
                                        "title": ["simpleText": "Chapter Bounds"]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ],
            "engagementPanels": [
                [
                    "engagementPanelSectionListRenderer": [
                        "content": [
                            "macroMarkersListRenderer": [
                                "contents": [
                                    [
                                        "macroMarkersListItemRenderer": [
                                            "title": ["simpleText": "Huge Start Fallback"],
                                            "timeDescription": ["simpleText": "1:20"],
                                            "onTap": ["watchEndpoint": ["startTimeSeconds": huge]]
                                        ]
                                    ],
                                    [
                                        "macroMarkersListItemRenderer": [
                                            "title": ["simpleText": "Negative Start Fallback"],
                                            "timeDescription": ["simpleText": "02:15"],
                                            "onTap": ["watchEndpoint": ["startTimeSeconds": -42]]
                                        ]
                                    ],
                                    [
                                        "macroMarkersListItemRenderer": [
                                            "title": ["simpleText": "Unbounded Skipped"],
                                            "timeDescription": ["simpleText": "999999999999999999:00"],
                                            "onTap": ["watchEndpoint": ["startTimeSeconds": huge]]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "chap_test", data: data)

        #expect(details.chapters.count == 2)
        #expect(details.chapters[0].id == "0_80")
        #expect(details.chapters[0].startSeconds == 80)
        #expect(details.chapters[1].id == "1_135")
        #expect(details.chapters[1].startSeconds == 135)
    }

    @Test("Watch details extracts Watch Later saved state from entity mutations and WL toggles")
    func watchDetailsParsesWatchLaterStatus() throws {
        let mutationJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": { "results": { "contents": [] } }
            }
          },
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                {
                  "entityKey": "wl_state",
                  "payload": {
                    "watchLaterStatusEntity": { "isSaved": true }
                  }
                }
              ]
            }
          }
        }
        """
        let mutationDetails = try InnerTubeParsers.parseWatchDetails(
            videoId: "wl_1",
            data: Data(mutationJSON.utf8)
        )
        #expect(mutationDetails.isSavedToWatchLater == true)

        let toggleJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "title": { "simpleText": "Saved Clip" },
                        "videoActions": {
                          "menuRenderer": {
                            "flexibleItems": [
                              {
                                "menuFlexibleItemRenderer": {
                                  "topLevelButton": {
                                    "toggleButtonRenderer": {
                                      "defaultIcon": { "iconType": "WATCH_LATER" },
                                      "isToggled": true
                                    }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }
        """
        let toggleDetails = try InnerTubeParsers.parseWatchDetails(
            videoId: "wl_2",
            data: Data(toggleJSON.utf8)
        )
        #expect(toggleDetails.isSavedToWatchLater == true)

        let addMenuJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "title": { "simpleText": "Unsaved Clip" },
                        "videoActions": {
                          "menuRenderer": {
                            "items": [
                              {
                                "menuServiceItemRenderer": {
                                  "serviceEndpoint": {
                                    "playlistEditEndpoint": {
                                      "playlistId": "WL",
                                      "actions": [
                                        { "action": "ACTION_ADD_VIDEO", "addedVideoId": "wl_3" }
                                      ]
                                    }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }
        """
        let addDetails = try InnerTubeParsers.parseWatchDetails(
            videoId: "wl_3",
            data: Data(addMenuJSON.utf8)
        )
        #expect(addDetails.isSavedToWatchLater == false)
    }

    @Test("Feed parser rejects error payloads and unrecognized envelopes while allowing valid empty feeds")
    func parseFeedRejectsErrorsAndAllowsValidEmptyFeeds() throws {
        let apiErrorData = Data(#"{"error":{"code":500,"message":"backend error"}}"#.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: apiErrorData, allowShelfSections: true)
        }

        let alertErrorData = Data(#"{"alerts":[{"alertRenderer":{"type":"ERROR"}}]}"#.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: alertErrorData, allowShelfSections: true)
        }

        let alertWithContentsErrorData = Data("""
        {
          "alerts": [{"alertRenderer":{"type":"ERROR","text":{"simpleText":"Unable to load playlist"}}}],
          "contents": {"twoColumnBrowseResultsRenderer":{"tabs":[]}}
        }
        """.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: alertWithContentsErrorData, allowShelfSections: true)
        }

        let contextOnlyData = Data(#"{"responseContext":{}}"#.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: contextOnlyData, allowShelfSections: true)
        }

        let emptyTabsData = Data(#"{"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[]}}}"#.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: emptyTabsData, allowShelfSections: true)
        }

        let unknownData = Data(#"{"unexpected":true}"#.utf8)
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: unknownData, allowShelfSections: true)
        }

        let validEmptyBrowseJSON = """
        {
          "responseContext": {},
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": { "richGridRenderer": { "contents": [] } }
                  }
                }
              ]
            }
          }
        }
        """
        let emptyPage = try InnerTubeParsers.parseFeed(data: Data(validEmptyBrowseJSON.utf8), allowShelfSections: true)
        #expect(emptyPage.items.isEmpty)
        #expect(emptyPage.continuation == nil)

        let shortsOnlyBrowseJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "richGridRenderer": {
                        "contents": [
                          { "richItemRenderer": { "content": { "reelItemRenderer": { "videoId": "short_only" } } } }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """
        let shortsOnlyPage = try InnerTubeParsers.parseFeed(data: Data(shortsOnlyBrowseJSON.utf8), allowShelfSections: true)
        #expect(shortsOnlyPage.items.isEmpty)
        #expect(shortsOnlyPage.continuation == nil)
    }

    @Test("Watch details scopes frameworkUpdates entity mutations by target ID and referenced entity key")
    func parseWatchDetailsScopesEntityMutations() throws {
        let multiEntityJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    { "videoPrimaryInfoRenderer": { "title": { "simpleText": "Alpha" } } },
                    {
                      "videoSecondaryInfoRenderer": {
                        "owner": {
                          "videoOwnerRenderer": {
                            "navigationEndpoint": { "browseEndpoint": { "browseId": "CH_TARGET" } }
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          },
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                { "payload": { "likeStatusEntity": { "videoId": "VID_TARGET", "likeStatus": "LIKE" } } },
                { "payload": { "likeStatusEntity": { "videoId": "VID_OTHER", "likeStatus": "DISLIKE" } } },
                { "payload": { "subscriptionStateEntity": { "channelId": "CH_TARGET", "subscribed": true } } },
                { "payload": { "subscriptionStateEntity": { "channelId": "CH_OTHER", "subscribed": false } } },
                { "payload": { "watchLaterStatusEntity": { "videoId": "VID_TARGET", "isSaved": true } } },
                { "payload": { "watchLaterStatusEntity": { "videoId": "VID_OTHER", "isSaved": false } } }
              ]
            }
          }
        }
        """
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "VID_TARGET", data: Data(multiEntityJSON.utf8))
        #expect(details.channelId == "CH_TARGET")
        #expect(details.isLiked)
        #expect(details.isSubscribed)
        #expect(details.isSavedToWatchLater == true)

        let mismatchedSingleEntityJSON = """
        {
          "contents": { "twoColumnWatchNextResults": { "results": { "results": { "contents": [] } } } },
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                { "payload": { "likeStatusEntity": { "videoId": "VID_OTHER", "likeStatus": "LIKE" } } },
                { "payload": { "subscriptionStateEntity": { "channelId": "CH_OTHER", "subscribed": true } } },
                { "payload": { "watchLaterStatusEntity": { "videoId": "VID_OTHER", "isSaved": true } } }
              ]
            }
          }
        }
        """
        let mismatched = try InnerTubeParsers.parseWatchDetails(
            videoId: "VID_TARGET",
            data: Data(mismatchedSingleEntityJSON.utf8)
        )
        #expect(!mismatched.isLiked)
        #expect(!mismatched.isSubscribed)
        #expect(mismatched.isSavedToWatchLater == nil)

        let keyedMutationJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "videoActions": {
                          "menuRenderer": {
                            "topLevelButtons": [
                              {
                                "segmentedLikeDislikeButtonViewModel": {
                                  "likeButtonViewModel": {
                                    "likeButtonViewModel": {
                                      "likeStatusEntityKey": "KEY_LIKE_MAIN"
                                    }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    },
                    {
                      "videoSecondaryInfoRenderer": {
                        "subscribeButton": {
                          "subscribeButtonViewModel": {
                            "stateEntityStoreKey": "KEY_SUB_MAIN"
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          },
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                { "entityKey": "KEY_LIKE_MAIN", "payload": { "likeStatusEntity": { "likeStatus": "LIKE" } } },
                { "entityKey": "KEY_LIKE_NOISE", "payload": { "likeStatusEntity": { "likeStatus": "DISLIKE" } } },
                { "entityKey": "KEY_SUB_MAIN", "payload": { "subscriptionStateEntity": { "subscribed": true } } },
                { "entityKey": "KEY_SUB_NOISE", "payload": { "subscriptionStateEntity": { "subscribed": false } } },
                { "entityKey": "KEY_WL_A", "payload": { "watchLaterStatusEntity": { "isSaved": false } } },
                { "entityKey": "KEY_WL_B", "payload": { "watchLaterStatusEntity": { "isSaved": true } } }
              ]
            }
          }
        }
        """
        let keyed = try InnerTubeParsers.parseWatchDetails(videoId: "VID_KEYED", data: Data(keyedMutationJSON.utf8))
        #expect(keyed.isLiked)
        #expect(keyed.isSubscribed)
        // Multiple untagged watch-later entities with no referenced key remain unknown rather than blindly using the last one.
        #expect(keyed.isSavedToWatchLater == nil)

        // Single entity with explicitly mismatched entityKey cannot supply button status.
        let singleWrongKeyJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    {
                      "videoPrimaryInfoRenderer": {
                        "videoActions": {
                          "menuRenderer": {
                            "topLevelButtons": [
                              {
                                "segmentedLikeDislikeButtonViewModel": {
                                  "likeButtonViewModel": {
                                    "likeButtonViewModel": { "likeStatusEntityKey": "MAIN_LIKE" }
                                  }
                                }
                              }
                            ]
                          }
                        }
                      }
                    },
                    {
                      "videoSecondaryInfoRenderer": {
                        "subscribeButton": {
                          "subscribeButtonViewModel": { "stateEntityStoreKey": "MAIN_SUB" }
                        }
                      }
                    }
                  ]
                }
              }
            }
          },
          "frameworkUpdates": {
            "entityBatchUpdate": {
              "mutations": [
                { "entityKey": "OTHER_LIKE", "payload": { "likeStatusEntity": { "likeStatus": "LIKE" } } },
                { "entityKey": "OTHER_SUB", "payload": { "subscriptionStateEntity": { "subscribed": true } } }
              ]
            }
          }
        }
        """
        let wrongKeyDetails = try InnerTubeParsers.parseWatchDetails(
            videoId: "VID_WRONG_KEY",
            data: Data(singleWrongKeyJSON.utf8)
        )
        #expect(!wrongKeyDetails.isLiked)
        #expect(!wrongKeyDetails.isSubscribed)
    }

    @Test("A direct feed must have an items array and preserve its videos")
    func parseDirectFeedItems() throws {
        let data = Data(#"{"items":[{"videoRenderer":{"videoId":"A","title":{"simpleText":"Alpha"}}}]}"#.utf8)
        let page = try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        #expect(page.items.map(\.id) == ["A"])
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: Data(#"{"items":{}}"#.utf8), allowShelfSections: true)
        }
    }

    @Test("Nested list commands are parsed while unrelated commands are ignored")
    func nestedListCommands() throws {
        let data = Data(#"""
        {"onResponseReceivedActions":[{"commandExecutorCommand":{"commands":[
            {"showNotificationAction":{}},
            {"appendContinuationItemsAction":{"continuationItems":[
                {"playlistVideoRenderer":{"videoId":"B","title":{"simpleText":"Beta"}}},
                {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"p3"}}}}
            ]}}
        ]}}]}
        """#.utf8)
        let page = try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        #expect(page.items.map(\.id) == ["B"])
        #expect(page.continuation == "p3")
        #expect(try InnerTubeParsers.parseComments(data: data).continuation == "p3")

        let notification = Data(#"{"onResponseReceivedActions":[{"commandExecutorCommand":{"commands":[{"showNotificationAction":{}}]}}]}"#.utf8)
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseFeed(data: notification, allowShelfSections: true) }
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseComments(data: notification) }
    }

    @Test("Missing tokens do not end a feed or a comments page")
    func invalidPaginationRenderer() throws {
        func response(_ items: String) -> Data {
            Data(#"{"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[\#(items)]}}]}"#.utf8)
        }
        let broken = #"{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":" "}}}}"#
        let button = #"{"continuationItemRenderer":{"button":{"buttonRenderer":{"command":{"continuationCommand":{"token":"next"}}}}}}"#
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseFeed(data: response(broken), allowShelfSections: true) }
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseComments(data: response(broken)) }
        let page = try InnerTubeParsers.parseFeed(data: response(button + "," + broken), allowShelfSections: true)
        #expect(page.continuation == "next")
        #expect(try InnerTubeParsers.parseComments(data: response("")).items.isEmpty)
    }

    @Test("Watch details distinguish missing status from explicit false and retain Codable keys")
    func optionalWatchStatus() throws {
        let data = Data(#"{"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[{"videoPrimaryInfoRenderer":{"title":"A"}}]}}}}}"#.utf8)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
        #expect(details.likeStatus == nil && details.subscriptionStatus == nil)
        let explicit = WatchDetails(videoId: "A", title: "A", channelName: "One", isSubscribed: false, isLiked: true)
        let encoded = try JSONEncoder().encode(explicit)
        let json = try JSONNode.parse(data: encoded)
        #expect(json["isSubscribed"]?.bool == false && json["isLiked"]?.bool == true)
        #expect(try JSONDecoder().decode(WatchDetails.self, from: encoded) == explicit)
    }

    @Test("Only a continuation list can end pagination", arguments: [
        "onResponseReceivedActions", "onResponseReceivedCommands", "onResponseReceivedEndpoints"
    ])
    func validateContinuationEnvelope(_ key: String) throws {
        func parse(_ commands: String) throws -> FeedPage {
            let data = Data("{\"\(key)\":\(commands)}".utf8)
            return try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        }
        for invalid in [
            "[]",
            #"[{"showNotificationAction":{}}]"#,
            #"[{"appendContinuationItemsAction":{"continuationItems":{}}}]"#,
            #"[{"reloadContinuationItemsCommand":{}}]"#
        ] {
            #expect(throws: InnerTubeError.self) { try parse(invalid) }
        }
        for command in ["appendContinuationItemsAction", "reloadContinuationItemsCommand"] {
            let empty = try parse("""
            [{"showNotificationAction":{}},{"\(command)":{"continuationItems":[]}}]
            """)
            #expect(empty.items.isEmpty && empty.continuation == nil)
            let next = try parse("""
            [{"\(command)":{"continuationItems":[
                {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"more"}}}}
            ]}}]
            """)
            #expect(next.continuation == "more")
        }
    }

    @Test("parseFeed rejects metadata-only topbar response without feed content containers")
    func parseFeedRejectsMetadataOnlyTopbarResponse() throws {
        let metadataOnlyJSON = """
        {
          "responseContext": {},
          "topbar": {
            "desktopTopbarRenderer": {
              "logo": {
                "topbarLogoRenderer": {
                  "iconImage": { "iconType": "YOUTUBE_LOGO" }
                }
              }
            }
          }
        }
        """

        do {
            _ = try InnerTubeParsers.parseFeed(data: Data(metadataOnlyJSON.utf8), allowShelfSections: false)
            Issue.record("Expected metadata-only response to throw InnerTubeError.invalidResponse")
        } catch InnerTubeError.invalidResponse {
            // Expected
        }
    }

    @Test("parseFeed still accepts explicit empty playlist container")
    func parseFeedAcceptsExplicitEmptyPlaylistContainer() throws {
        let explicitEmptyJSON = """
        {
          "responseContext": {},
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [
                {
                  "tabRenderer": {
                    "selected": true,
                    "content": {
                      "sectionListRenderer": {
                        "contents": [
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "playlistVideoListRenderer": {
                                    "contents": []
                                  }
                                }
                              ]
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              ]
            }
          }
        }
        """

        let page = try InnerTubeParsers.parseFeed(data: Data(explicitEmptyJSON.utf8), allowShelfSections: false)
        #expect(page.items.isEmpty)
        #expect(page.continuation == nil)
    }
}

extension ContentFilterAndParserTests {
    @Test(arguments: ["null", #"{"contents":null}"#, #"{"contents":{}}"#, "{}"])
    func malformedPlaylistContainerInsideSelectedTabIsRejected(list: String) {
        let data = Data(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,
          "content":{"sectionListRenderer":{"contents":[{"playlistVideoListRenderer":\#(list)}]}}
        }}]}}}
        """#.utf8)
        #expect(throws: InnerTubeError.self) { try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true) }
    }

    @Test func blankCommentPointerAllowsValidFallbackWithoutChangingToken() throws {
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"itemSectionRenderer":{"sectionIdentifier":"comment-item-section","contents":[
            {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":" "}}}}
          ]}}
        ]}}}},"engagementPanels":[{"engagementPanelSectionListRenderer":{
          "panelIdentifier":"engagement-panel-comments-section","contents":[
            {"continuationCommand":{"token":"\n"}},{"continuationCommand":{"token":" next "}}
          ]}}]}
        """#.utf8)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
        #expect(details.commentsContinuation == " next " && details.hasKnownCommentsAvailability)
    }

    @Test func foreignWatchLaterKeyDoesNotHideMatchingVideoID() throws {
        let data = Data(#"""
        {"contents":{"twoColumnWatchNextResults":{"results":{"results":{"contents":[
          {"videoPrimaryInfoRenderer":{"title":{"simpleText":"A"},"videoActions":{"menuRenderer":{"topLevelButtons":[
            {"toggleButtonRenderer":{"watchLaterStatusEntityKey":"other",
             "defaultServiceEndpoint":{"playlistEditEndpoint":{"playlistId":"WL","actions":[{"addedVideoId":"B"}]}}}}
          ]}}}}
        ]}}}},"frameworkUpdates":{"entityBatchUpdate":{"mutations":[
          {"entityKey":"current","payload":{"watchLaterStatusEntity":{"videoId":"A","isSaved":true}}},
          {"entityKey":"other","payload":{"watchLaterStatusEntity":{"isSaved":false}}}
        ]}}}
        """#.utf8)
        let details = try InnerTubeParsers.parseWatchDetails(videoId: "A", data: data)
        #expect(details.isSavedToWatchLater == true)
    }
}
