import Foundation
import Observation

public enum PlaybackState: Equatable, Sendable {
    case idle
    case loading
    case playing
    case paused
    case buffering
    case ended
    case error(String)
}

public enum PlaybackMode: Equatable, Sendable {
    case embed
    case minimalFallback
}

@MainActor
public protocol VideoPlaybackEngine: AnyObject, Observable {
    var state: PlaybackState { get }
    var mode: PlaybackMode { get }
    var currentVideoId: String? { get }
    var currentTitle: String { get }
    var currentChannelName: String { get }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    var playbackRate: Double { get }
    var isMuted: Bool { get }
    var isPictureInPictureActive: Bool { get }
    var isAdBlockEnabled: Bool { get }

    func load(videoId: String, title: String, channelName: String, startSeconds: TimeInterval)
    func load(
        videoId: String,
        title: String,
        channelName: String,
        startSeconds: TimeInterval,
        playbackRate: Double,
        isMuted: Bool,
        preferredMode: PlaybackMode
    )
    func updateNowPlayingMetadata(videoId: String, title: String, channelName: String)
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: TimeInterval)
    func seekBy(_ delta: TimeInterval)
    func setPlaybackRate(_ rate: Double)
    func toggleMute()
    func setMuted(_ muted: Bool)
    func enterPictureInPicture()
    func exitPictureInPicture()
    func togglePictureInPicture()
    func switchToEmbedMode()
    func switchToMinimalFallback()
    func setAdBlockEnabled(_ enabled: Bool)
    func stop()
}

public extension VideoPlaybackEngine {
    var isAdBlockEnabled: Bool { false }

    func load(
        videoId: String,
        title: String,
        channelName: String,
        startSeconds: TimeInterval,
        playbackRate: Double,
        isMuted: Bool,
        preferredMode: PlaybackMode
    ) {
        load(videoId: videoId, title: title, channelName: channelName, startSeconds: startSeconds)
    }

    func setMuted(_ muted: Bool) {
        if muted != isMuted {
            toggleMute()
        }
    }

    func setAdBlockEnabled(_ enabled: Bool) {}
}
