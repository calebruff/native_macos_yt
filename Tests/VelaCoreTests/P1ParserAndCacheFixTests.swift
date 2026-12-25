import Foundation
import Testing
@testable import VelaCore

@Suite("P1 Parser and Cache Fixes")
struct P1ParserAndCacheFixTests {

    // MARK: - SnapshotCache hardening

    @Test("SnapshotCache rejects empty, dot, and traversal keys/namespaces while preserving valid global & namespaced snapshots")
    func snapshotCacheRejectsTraversalAndPreservesRevokedNamespaces() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-snapshot-test-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("snapshots", isDirectory: true)
        let siblingFile = root.appendingPathComponent("outside.json", isDirectory: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("keep-me".utf8).write(to: siblingFile)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = SnapshotCache(directory: cacheDir)

        // Valid global and namespaced entries
        await cache.save(["acct_revoked_1"], key: "revoked_session_namespaces")
        await cache.save(["item1", "item2"], key: "search_history", namespace: "acct_0123456789abcdef")

        #expect(await cache.load([String].self, key: "revoked_session_namespaces") == ["acct_revoked_1"])
        #expect(await cache.load([String].self, key: "search_history", namespace: "acct_0123456789abcdef") == ["item1", "item2"])

        // Invalid clear(namespace:) calls must NEVER wipe root, global files, or sibling files
        for dangerousNamespace in ["", ".", "..", "../", "../outside", "acct/../other", "a/b", "ns.with.dot"] {
            await cache.clear(namespace: dangerousNamespace)
        }
        #expect(await cache.load([String].self, key: "revoked_session_namespaces") == ["acct_revoked_1"])
        #expect(await cache.load([String].self, key: "search_history", namespace: "acct_0123456789abcdef") == ["item1", "item2"])
        #expect(FileManager.default.fileExists(atPath: siblingFile.path))
        #expect(try String(contentsOf: siblingFile, encoding: .utf8) == "keep-me")

        // Invalid keys/namespaces cannot write or read
        for badKey in ["", ".", "..", "../outside", "a/b", "has.dot", "has space"] {
            await cache.save("pwned", key: badKey)
            #expect(await cache.load(String.self, key: badKey) == nil)
        }
        for badNS in ["", ".", "..", "../outside", "a/b", "ns.dot"] {
            await cache.save("pwned", key: "valid_key", namespace: badNS)
            #expect(await cache.load(String.self, key: "valid_key", namespace: badNS) == nil)
        }
        #expect(try String(contentsOf: siblingFile, encoding: .utf8) == "keep-me")

        // Valid clear(namespace:) removes only that namespace
        await cache.clear(namespace: "acct_0123456789abcdef")
        #expect(await cache.load([String].self, key: "search_history", namespace: "acct_0123456789abcdef") == nil)
        #expect(await cache.load([String].self, key: "revoked_session_namespaces") == ["acct_revoked_1"])
    }

    @Test("SnapshotCache creates directories with 0700 and snapshot files with 0600 POSIX permissions")
    func snapshotCacheEnforcesPrivatePermissions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-p1-perms-test-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("snapshots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = SnapshotCache(directory: cacheDir)
        await cache.save(["revoked_1"], key: "revoked_session_namespaces")
        await cache.save(["hello"], key: "feed_home", namespace: "acct_abc123")

        let rootAttrs = try FileManager.default.attributesOfItem(atPath: cacheDir.path)
        let rootMode = try #require((rootAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((rootMode & 0o777) == 0o700)

        let nsDir = cacheDir.appendingPathComponent("acct_abc123", isDirectory: true)
        let nsAttrs = try FileManager.default.attributesOfItem(atPath: nsDir.path)
        let nsMode = try #require((nsAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((nsMode & 0o777) == 0o700)

        let globalFile = cacheDir.appendingPathComponent("revoked_session_namespaces.json")
        let globalAttrs = try FileManager.default.attributesOfItem(atPath: globalFile.path)
        let globalMode = try #require((globalAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((globalMode & 0o777) == 0o600)

        let nsFile = nsDir.appendingPathComponent("feed_home.json")
        let nsFileAttrs = try FileManager.default.attributesOfItem(atPath: nsFile.path)
        let nsFileMode = try #require((nsFileAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((nsFileMode & 0o777) == 0o600)

        await cache.clearAll()
        let recreatedAttrs = try FileManager.default.attributesOfItem(atPath: cacheDir.path)
        let recreatedMode = try #require((recreatedAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((recreatedMode & 0o777) == 0o700)
    }

    // MARK: - P1-9: parseLockupVideo overlay badges

    @Test("P1-9: parseLockupViewModel handles thumbnailBadgeViewModel in overlay badges, Russian LIVE, and Shorts in both paths")
    func parseLockupVideoOverlayBadges() throws {
        let json = """
        {
          "contents": {
            "richGridRenderer": {
              "contents": [
                {
                  "richItemRenderer": {
                    "content": {
                      "lockupViewModel": {
                        "contentId": "vid_overlay_duration",
                        "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                        "contentImage": {
                          "thumbnailViewModel": {
                            "overlays": [
                              {
                                "thumbnailOverlayBadgeViewModel": {
                                  "thumbnailBadges": [
                                    { "thumbnailBadgeViewModel": { "text": "18:40", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_DEFAULT" } }
                                  ]
                                }
                              }
                            ]
                          }
                        },
                        "metadata": { "lockupMetadataViewModel": { "title": { "content": "Overlay Duration" } } }
                      }
                    }
                  }
                },
                {
                  "richItemRenderer": {
                    "content": {
                      "lockupViewModel": {
                        "contentId": "vid_overlay_live",
                        "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                        "contentImage": {
                          "thumbnailViewModel": {
                            "overlays": [
                              {
                                "thumbnailOverlayBadgeViewModel": {
                                  "thumbnailBadges": [
                                    { "thumbnailBadgeViewModel": { "text": "Прямой эфир", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE" } }
                                  ]
                                }
                              }
                            ]
                          }
                        },
                        "metadata": { "lockupMetadataViewModel": { "title": { "content": "Overlay Live Style" } } }
                      }
                    }
                  }
                },
                {
                  "richItemRenderer": {
                    "content": {
                      "lockupViewModel": {
                        "contentId": "vid_bottom_ru_live",
                        "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                        "contentImage": {
                          "thumbnailViewModel": {
                            "overlays": [
                              {
                                "thumbnailBottomOverlayViewModel": {
                                  "badges": [
                                    { "thumbnailBadgeViewModel": { "text": "В ЭФИРЕ" } }
                                  ]
                                }
                              }
                            ]
                          }
                        },
                        "metadata": { "lockupMetadataViewModel": { "title": { "content": "Russian Live Bottom" } } }
                      }
                    }
                  }
                },
                {
                  "richItemRenderer": {
                    "content": {
                      "lockupViewModel": {
                        "contentId": "vid_overlay_shorts",
                        "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                        "contentImage": {
                          "thumbnailViewModel": {
                            "overlays": [
                              {
                                "thumbnailOverlayBadgeViewModel": {
                                  "thumbnailBadges": [
                                    { "thumbnailBadgeViewModel": { "text": "SHORTS", "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_SHORTS" } }
                                  ]
                                }
                              }
                            ]
                          }
                        },
                        "metadata": { "lockupMetadataViewModel": { "title": { "content": "Hidden Short" } } }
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
        #expect(page.items.map(\.id) == ["vid_overlay_duration", "vid_overlay_live", "vid_bottom_ru_live"])
        #expect(page.items[0].durationText == "18:40")
        #expect(page.items[0].isLive == false)
        #expect(page.items[1].isLive == true)
        #expect(page.items[1].durationText == "Прямой эфир")
        #expect(page.items[2].isLive == true)
        #expect(page.items[2].durationText == "В ЭФИРЕ")
    }

    // MARK: - P1-10: parseWatchLaterState toggleButtonViewModel & inverted polarity

    @Test("P1-10: parseWatchLaterState handles toggleButtonViewModel deterministically across isToggled states")
    func parseWatchLaterToggleButtonViewModel() throws {
        func watchPayload(isToggled: Bool, defaultIsRemove: Bool = false, targetId: String = "VID_WL") -> Data {
            let defaultAction = defaultIsRemove ? "ACTION_REMOVE_VIDEO_BY_VIDEO_ID" : "ACTION_ADD_VIDEO"
            let defaultTargetKey = defaultIsRemove ? "removedVideoId" : "addedVideoId"
            let defaultIcon = defaultIsRemove ? "WATCH_LATER_FILLED" : "WATCH_LATER"
            let toggledAction = defaultIsRemove ? "ACTION_ADD_VIDEO" : "ACTION_REMOVE_VIDEO_BY_VIDEO_ID"
            let toggledTargetKey = defaultIsRemove ? "addedVideoId" : "removedVideoId"
            let toggledIcon = defaultIsRemove ? "WATCH_LATER" : "WATCH_LATER_FILLED"

            return Data("""
            {
              "contents": {
                "twoColumnWatchNextResults": {
                  "results": {
                    "results": {
                      "contents": [
                        {
                          "videoPrimaryInfoRenderer": {
                            "title": { "simpleText": "Test Video" },
                            "videoActions": {
                              "menuRenderer": {
                                "flexibleItems": [
                                  {
                                    "menuFlexibleItemRenderer": {
                                      "topLevelButton": {
                                        "toggleButtonViewModel": {
                                          "isToggled": \(isToggled ? "true" : "false"),
                                          "defaultButtonViewModel": {
                                            "buttonViewModel": {
                                              "iconName": "\(defaultIcon)",
                                              "onTap": {
                                                "innertubeCommand": {
                                                  "playlistEditEndpoint": {
                                                    "playlistId": "WL",
                                                    "actions": [
                                                      { "action": "\(defaultAction)", "\(defaultTargetKey)": "\(targetId)" }
                                                    ]
                                                  }
                                                }
                                              }
                                            }
                                          },
                                          "toggledButtonViewModel": {
                                            "buttonViewModel": {
                                              "iconName": "\(toggledIcon)",
                                              "onTap": {
                                                "innertubeCommand": {
                                                  "playlistEditEndpoint": {
                                                    "playlistId": "WL",
                                                    "actions": [
                                                      { "action": "\(toggledAction)", "\(toggledTargetKey)": "\(targetId)" }
                                                    ]
                                                  }
                                                }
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
                        }
                      ]
                    }
                  }
                }
              }
            }
            """.utf8)
        }

        // Standard polarity: default = ADD, toggled = REMOVE
        for _ in 0..<10 {
            let unsaved = try InnerTubeParsers.parseWatchDetails(videoId: "VID_WL", data: watchPayload(isToggled: false))
            #expect(unsaved.isSavedToWatchLater == false)
            let saved = try InnerTubeParsers.parseWatchDetails(videoId: "VID_WL", data: watchPayload(isToggled: true))
            #expect(saved.isSavedToWatchLater == true)
        }

        // Inverted polarity: default = REMOVE, toggled = ADD
        let invertedSaved = try InnerTubeParsers.parseWatchDetails(
            videoId: "VID_WL",
            data: watchPayload(isToggled: false, defaultIsRemove: true)
        )
        #expect(invertedSaved.isSavedToWatchLater == true)

        let invertedUnsaved = try InnerTubeParsers.parseWatchDetails(
            videoId: "VID_WL",
            data: watchPayload(isToggled: true, defaultIsRemove: true)
        )
        #expect(invertedUnsaved.isSavedToWatchLater == false)

        // Foreign target video must yield nil
        let foreign = try InnerTubeParsers.parseWatchDetails(
            videoId: "VID_WL",
            data: watchPayload(isToggled: true, targetId: "OTHER_VIDEO")
        )
        #expect(foreign.isSavedToWatchLater == nil)
    }

    @Test("P1-10: Legacy toggleButtonRenderer inverts polarity when default is WATCH_LATER_FILLED or ACTION_REMOVE_VIDEO*")
    func parseWatchLaterLegacyInvertedPolarity() throws {
        func legacyPayload(toggleJSON: String) -> Data {
            Data("""
            {
              "contents": {
                "twoColumnWatchNextResults": {
                  "results": {
                    "results": {
                      "contents": [
                        {
                          "videoPrimaryInfoRenderer": {
                            "title": { "simpleText": "Legacy WL" },
                            "videoActions": {
                              "menuRenderer": {
                                "topLevelButtons": [
                                  { "toggleButtonRenderer": \(toggleJSON) }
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
            """.utf8)
        }

        let filledUntoggled = try InnerTubeParsers.parseWatchDetails(
            videoId: "V1",
            data: legacyPayload(toggleJSON: #"{"defaultIcon":{"iconType":"WATCH_LATER_FILLED"},"isToggled":false}"#)
        )
        #expect(filledUntoggled.isSavedToWatchLater == true)

        let filledToggled = try InnerTubeParsers.parseWatchDetails(
            videoId: "V1",
            data: legacyPayload(toggleJSON: #"{"defaultIcon":{"iconType":"WATCH_LATER_FILLED"},"isToggled":true}"#)
        )
        #expect(filledToggled.isSavedToWatchLater == false)

        let removeDefaultUntoggled = try InnerTubeParsers.parseWatchDetails(
            videoId: "V1",
            data: legacyPayload(toggleJSON: #"""
            {
              "isToggled": false,
              "defaultServiceEndpoint": {
                "playlistEditEndpoint": {
                  "playlistId": "WL",
                  "actions": [{ "action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "removedVideoId": "V1" }]
                }
              },
              "toggledServiceEndpoint": {
                "playlistEditEndpoint": {
                  "playlistId": "WL",
                  "actions": [{ "action": "ACTION_ADD_VIDEO", "addedVideoId": "V1" }]
                }
              }
            }
            """#)
        )
        #expect(removeDefaultUntoggled.isSavedToWatchLater == true)

        let removeDefaultToggled = try InnerTubeParsers.parseWatchDetails(
            videoId: "V1",
            data: legacyPayload(toggleJSON: #"""
            {
              "isToggled": true,
              "defaultServiceEndpoint": {
                "playlistEditEndpoint": {
                  "playlistId": "WL",
                  "actions": [{ "action": "ACTION_REMOVE_VIDEO", "removedVideoId": "V1" }]
                }
              },
              "toggledServiceEndpoint": {
                "playlistEditEndpoint": {
                  "playlistId": "WL",
                  "actions": [{ "action": "ACTION_ADD_VIDEO", "addedVideoId": "V1" }]
                }
              }
            }
            """#)
        )
        #expect(removeDefaultToggled.isSavedToWatchLater == false)
    }

    // MARK: - P1-11: Scoped engagement panel continuation, deterministic walk, extended continuationToken

    @Test("P1-11: parseWatchDetails scopes comment continuation to panel content and ignores header sort menu tokens")
    func parseWatchDetailsScopesEngagementPanelContinuation() throws {
        let jsonWithContentAndHeader = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    { "videoPrimaryInfoRenderer": { "title": { "simpleText": "Comments Panel Test" } } }
                  ]
                }
              }
            }
          },
          "engagementPanels": [
            {
              "engagementPanelSectionListRenderer": {
                "panelIdentifier": "engagement-panel-comments-section",
                "header": {
                  "engagementPanelTitleHeaderRenderer": {
                    "contextualInfo": { "runs": [{ "text": "42" }] },
                    "menu": {
                      "sortFilterSubMenuRenderer": {
                        "subMenuItems": [
                          {
                            "title": "Top comments",
                            "serviceEndpoint": {
                              "continuationCommand": { "token": "WRONG_HEADER_SORT_TOKEN" }
                            }
                          }
                        ]
                      }
                    }
                  }
                },
                "content": {
                  "sectionListRenderer": {
                    "contents": [
                      {
                        "itemSectionRenderer": {
                          "contents": [
                            {
                              "continuationItemRenderer": {
                                "continuationEndpoint": {
                                  "commandExecutorCommand": {
                                    "commands": [
                                      { "signalServiceEndpoint": {} },
                                      { "continuationCommand": { "token": "REAL_CONTENT_COMMENTS_TOKEN" } }
                                    ]
                                  }
                                }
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

        let details = try InnerTubeParsers.parseWatchDetails(videoId: "V_CMT", data: Data(jsonWithContentAndHeader.utf8))
        #expect(details.commentsCountText == "42")
        #expect(details.commentsContinuation == "REAL_CONTENT_COMMENTS_TOKEN")

        // When panel content has no continuation token, header sort tokens must NOT be picked.
        let headerOnlySortJSON = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "results": {
                "results": {
                  "contents": [
                    { "videoPrimaryInfoRenderer": { "title": { "simpleText": "No Comments Token" } } }
                  ]
                }
              }
            }
          },
          "engagementPanels": [
            {
              "engagementPanelSectionListRenderer": {
                "panelIdentifier": "engagement-panel-comments-section",
                "header": {
                  "engagementPanelTitleHeaderRenderer": {
                    "menu": {
                      "sortFilterSubMenuRenderer": {
                        "subMenuItems": [
                          { "serviceEndpoint": { "continuationCommand": { "token": "HEADER_SORT_ONLY" } } }
                        ]
                      }
                    }
                  }
                },
                "content": {
                  "sectionListRenderer": { "contents": [] }
                }
              }
            }
          ]
        }
        """

        let headerOnly = try InnerTubeParsers.parseWatchDetails(videoId: "V_NO_CMT", data: Data(headerOnlySortJSON.utf8))
        #expect(headerOnly.commentsContinuation == nil)
    }

    @Test("P1-11: continuationToken supports serviceEndpoint, buttonViewModel.onTap, and commandExecutorCommand")
    func continuationTokenSupportsExtendedShapes() throws {
        let cases: [(String, String)] = [
            (
                #"{"continuationItemRenderer":{"serviceEndpoint":{"continuationCommand":{"token":"TOK_DIRECT_SERVICE"}}}}"#,
                "TOK_DIRECT_SERVICE"
            ),
            (
                #"{"continuationItemRenderer":{"button":{"buttonRenderer":{"serviceEndpoint":{"continuationCommand":{"token":"TOK_BTN_SERVICE"}}}}}}"#,
                "TOK_BTN_SERVICE"
            ),
            (
                #"{"continuationItemRenderer":{"button":{"buttonViewModel":{"onTap":{"innertubeCommand":{"continuationCommand":{"token":"TOK_BTN_VM"}}}}}}}"#,
                "TOK_BTN_VM"
            ),
            (
                #"{"continuationItemRenderer":{"button":{"buttonViewModel":{"onTap":{"innertubeCommand":{"commandExecutorCommand":{"commands":[{"showNotificationAction":{}},{"continuationCommand":{"token":"TOK_EXEC_CMD"}}]}}}}}}}"#,
                "TOK_EXEC_CMD"
            )
        ]

        for (rendererJSON, expectedToken) in cases {
            let feedData = Data("""
            {"onResponseReceivedEndpoints":[{"appendContinuationItemsAction":{"continuationItems":[\(rendererJSON)]}}]}
            """.utf8)
            let feedPage = try InnerTubeParsers.parseFeed(data: feedData, allowShelfSections: true)
            #expect(feedPage.continuation == expectedToken)

            let commentsPage = try InnerTubeParsers.parseComments(data: feedData)
            #expect(commentsPage.continuation == expectedToken)
        }
    }

    @Test("P1-11: walkFeedNode traverses dictionary keys deterministically")
    func walkFeedNodeDeterministicOrder() throws {
        let json = """
        {
          "contents": {
            "sectionListRenderer": {
              "contents": [
                {
                  "zetaSection": { "videoRenderer": { "videoId": "vid_z", "title": { "simpleText": "Zeta" } } },
                  "alphaSection": { "videoRenderer": { "videoId": "vid_a", "title": { "simpleText": "Alpha" } } },
                  "contents": [
                    { "videoRenderer": { "videoId": "vid_primary", "title": { "simpleText": "Primary" } } }
                  ],
                  "continuationItemRenderer": {
                    "continuationEndpoint": { "continuationCommand": { "token": "CONT_DET" } }
                  }
                }
              ]
            }
          }
        }
        """
        let data = Data(json.utf8)
        let baseline = try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
        #expect(baseline.items.map(\.id) == ["vid_primary", "vid_a", "vid_z"])
        #expect(baseline.continuation == "CONT_DET")
        for _ in 0..<15 {
            let page = try InnerTubeParsers.parseFeed(data: data, allowShelfSections: true)
            #expect(page.items.map(\.id) == baseline.items.map(\.id))
            #expect(page.continuation == baseline.continuation)
        }
    }

    // MARK: - P1-12: Empty WL/LL, strict playlistId, resilient PL..., extra non-list actions

    @Test("P1-12: Empty WL/LL playlists allow messageRenderer and empty sectionListRenderer while rejecting ERROR alerts and missing/wrong playlistId", arguments: ["WL", "LL"])
    func emptyLibraryPlaylistsAndStrictPlaylistID(libraryID: String) throws {
        let messageRendererJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "selected": true,
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [{
                            "messageRenderer": { "text": { "simpleText": "No videos in this playlist yet" } }
                          }]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }
        """
        let msgPage = try InnerTubeParsers.parseFeed(data: Data(messageRendererJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
        #expect(msgPage.items.isEmpty && msgPage.continuation == nil)

        let emptySectionJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "selected": true,
                  "content": {
                    "sectionListRenderer": { "contents": [] }
                  }
                }
              }]
            }
          }
        }
        """
        let emptySecPage = try InnerTubeParsers.parseFeed(data: Data(emptySectionJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
        #expect(emptySecPage.items.isEmpty && emptySecPage.continuation == nil)

        // Actual ERROR alert must still be rejected
        let errorAlertJSON = """
        {
          "alerts": [{ "alertRenderer": { "type": "ERROR", "text": { "simpleText": "Failed" } } }],
          "contents": {
            "sectionListRenderer": { "contents": [] }
          }
        }
        """
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: Data(errorAlertJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
        }

        // Empty or null playlistId on playlistVideoListRenderer must be rejected when expectedID != nil
        for badPlaylistIDValue in [#""""#, "null", "123"] {
            let badPlaylistIDJSON = """
            {
              "contents": {
                "playlistVideoListRenderer": {
                  "playlistId": \(badPlaylistIDValue),
                  "contents": [{ "playlistVideoRenderer": { "videoId": "A", "title": { "simpleText": "Alpha" } } }]
                }
              }
            }
            """
            #expect(throws: InnerTubeError.self) {
                try InnerTubeParsers.parseFeed(data: Data(badPlaylistIDJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
            }
        }

        // Wrong playlistId must be rejected
        let wrongID = libraryID == "WL" ? "LL" : "WL"
        let wrongPlaylistIDJSON = """
        {
          "contents": {
            "playlistVideoListRenderer": {
              "playlistId": "\(wrongID)",
              "contents": [{ "playlistVideoRenderer": { "videoId": "A", "title": { "simpleText": "Alpha" } } }]
            }
          }
        }
        """
        #expect(throws: InnerTubeError.self) {
            try InnerTubeParsers.parseFeed(data: Data(wrongPlaylistIDJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
        }

        // Extra non-list / header-slot onResponseReceivedActions commands alongside contents must NOT throw
        let extraCommandsJSON = """
        {
          "contents": {
            "playlistVideoListRenderer": {
              "playlistId": "\(libraryID)",
              "contents": [
                { "playlistVideoRenderer": { "videoId": "A", "title": { "simpleText": "Alpha" } } },
                { "messageRenderer": { "text": { "simpleText": "1 unavailable video is hidden" } } }
              ]
            }
          },
          "onResponseReceivedActions": [
            { "showNotificationAction": { "title": "Synced" } },
            { "reloadContinuationItemsCommand": { "slot": "RELOAD_CONTINUATION_SLOT_HEADER", "continuationItems": [{ "playlistHeaderRenderer": {} }] } },
            { "reloadContinuationItemsCommand": { "continuationItems": [{ "playlistHeaderRenderer": {} }] } }
          ]
        }
        """
        let extraPage = try InnerTubeParsers.parseFeed(data: Data(extraCommandsJSON.utf8), allowShelfSections: true, libraryPlaylistID: libraryID)
        #expect(extraPage.items.map(\.id) == ["A"])
    }

    @Test("P1-12: Non-library PL... playlist remains resilient when individual rows are hidden, deleted, or messageRenderer")
    func nonLibraryPlaylistResilientToHiddenAndDeletedRows() throws {
        let initialPL = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "selected": true,
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [{
                            "playlistVideoListRenderer": {
                              "playlistId": "PL_CUSTOM_123",
                              "contents": [
                                { "playlistVideoRenderer": { "videoId": "good_1", "title": { "simpleText": "Playable One" } } },
                                { "playlistVideoRenderer": { "videoId": "deleted_no_title" } },
                                { "playlistVideoRenderer": null },
                                { "messageRenderer": { "text": { "simpleText": "2 unavailable videos are hidden" } } },
                                { "playlistVideoRenderer": { "videoId": "good_2", "title": { "simpleText": "Playable Two" } } },
                                { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "PL_NEXT" } } } }
                              ]
                            }
                          }]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }
        """
        let page1 = try InnerTubeParsers.parseFeed(data: Data(initialPL.utf8), allowShelfSections: true, libraryPlaylistID: nil)
        #expect(page1.items.map(\.id) == ["good_1", "good_2"])
        #expect(page1.continuation == "PL_NEXT")

        // Continuation page for PL... with deleted row still returns valid videos
        let continuationPL = """
        {
          "onResponseReceivedActions": [
            {
              "appendContinuationItemsAction": {
                "continuationItems": [
                  { "playlistVideoRenderer": { "videoId": "deleted_only_id" } },
                  { "playlistVideoRenderer": { "videoId": "good_3", "title": { "simpleText": "Playable Three" } } }
                ]
              }
            }
          ]
        }
        """
        let page2 = try InnerTubeParsers.parseFeed(data: Data(continuationPL.utf8), allowShelfSections: true, libraryPlaylistID: nil)
        #expect(page2.items.map(\.id) == ["good_3"])
    }

    // MARK: - P1-13: parseSubscriptionPage shelfRenderer -> expandedShelfContentsRenderer & unsubscribed filtering

    @Test("P1-13: parseSubscriptionPage descends into shelfRenderer.content.expandedShelfContentsRenderer and filters unsubscribedIDs from channels")
    func parseSubscriptionPageExpandedShelfAndUnsubscribedFiltering() {
        let guideJSON = """
        {
          "items": [{
            "guideSubscriptionsSectionRenderer": {
              "items": [
                {
                  "guideEntryRenderer": {
                    "formattedTitle": { "simpleText": "Stale Unsubscribed Channel" },
                    "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_REVOKED" } }
                  }
                },
                {
                  "guideEntryRenderer": {
                    "formattedTitle": { "simpleText": "Guide Active Channel" },
                    "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_GUIDE_OK" } }
                  }
                }
              ]
            }
          }]
        }
        """

        let feChannelsJSON = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "selected": true,
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [
                            {
                              "shelfRenderer": {
                                "content": {
                                  "expandedShelfContentsRenderer": {
                                    "items": [
                                      {
                                        "channelRenderer": {
                                          "channelId": "UC_EXPANDED_1",
                                          "title": { "simpleText": "Expanded One" },
                                          "subscribeButton": {
                                            "subscribeButtonRenderer": { "channelId": "UC_EXPANDED_1", "subscribed": true }
                                          }
                                        }
                                      },
                                      {
                                        "channelRenderer": {
                                          "channelId": "UC_REVOKED",
                                          "title": { "simpleText": "Stale Unsubscribed Channel" },
                                          "subscribeButton": {
                                            "subscribeButtonRenderer": { "channelId": "UC_REVOKED", "subscribed": false }
                                          }
                                        }
                                      }
                                    ]
                                  }
                                }
                              }
                            },
                            {
                              "expandedShelfContentsRenderer": {
                                "items": [
                                  {
                                    "channelRenderer": {
                                      "channelId": "UC_DIRECT_EXP",
                                      "title": { "simpleText": "Direct Expanded" },
                                      "subscribeButton": {
                                        "subscribeButtonViewModel": { "channelId": "UC_DIRECT_EXP", "subscribed": true }
                                      }
                                    }
                                  }
                                ]
                              }
                            }
                          ]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }
        """

        let page = InnerTubeParsers.parseSubscriptionPage(
            guideData: Data(guideJSON.utf8),
            channelsBrowseData: Data(feChannelsJSON.utf8)
        )
        #expect(page.unsubscribedIDs == ["UC_REVOKED"])
        #expect(page.channels.map(\.id) == ["UC_GUIDE_OK", "UC_EXPANDED_1", "UC_DIRECT_EXP"])
        #expect(!page.channels.contains(where: { $0.id == "UC_REVOKED" }))
    }
}
