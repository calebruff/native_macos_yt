import CoreGraphics
import SwiftUI
import VelaCore

// A task identity must include the decode size as well as the URL: moving a
// window between displays otherwise keeps the old resolution. The loaded
// image is tied to that identity and released when a lazy row disappears.
private struct ThumbnailLoadRequest: Equatable {
    let url: URL?
    let pixels: Int
}

private struct LoadedThumbnail {
    let request: ThumbnailLoadRequest
    let image: CGImage
}

private struct CachedThumbnailContent<Content: View>: View {
    let request: ThumbnailLoadRequest
    @ViewBuilder let content: (CGImage?) -> Content

    @State private var loaded: LoadedThumbnail?
    @State private var loadToken: UUID?

    var body: some View {
        let request = request
        let displayImage = (loaded?.request.url == request.url) ? loaded?.image : nil
        content(displayImage)
            .task(id: request) {
                guard !Task.isCancelled else { return }
                let token = UUID()
                loadToken = token
                if loaded?.request.url != request.url {
                    loaded = nil
                }
                guard let url = request.url else {
                    loaded = nil
                    return
                }
                let image = await ThumbnailPipeline.shared.image(for: url, maxPixelSize: request.pixels)
                guard !Task.isCancelled, loadToken == token, let image else { return }
                loaded = LoadedThumbnail(request: request, image: image)
            }
            .onDisappear {
                // Also invalidate an older in-flight task before SwiftUI's
                // cancellation is delivered. The shared memory/disk caches
                // still make scrolling back inexpensive.
                loadToken = nil
                loaded = nil
            }
    }
}

struct ThumbnailImageView: View {
    let url: URL?
    var maxPixelSize: Int = ThumbnailPipeline.defaultCardThumbnailPoints

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pixels = ThumbnailPipeline.targetPixelSize(points: maxPixelSize, displayScale: displayScale)
        CachedThumbnailContent(request: ThumbnailLoadRequest(url: url, pixels: pixels)) { cgImage in
            Rectangle()
                .fill(Color.secondary.opacity(0.14))
                .overlay {
                    if let cgImage {
                        Image(decorative: cgImage, scale: displayScale)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .animation(.easeOut(duration: 0.16), value: cgImage != nil)
                .clipped()
        }
    }
}

struct AvatarImageView: View {
    let url: URL?
    let fallbackText: String
    var size: CGFloat = 32

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pixels = ThumbnailPipeline.avatarPixelSize(points: size, displayScale: displayScale)
        CachedThumbnailContent(request: ThumbnailLoadRequest(url: url, pixels: pixels)) { cgImage in
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.2))

                if let cgImage {
                    Image(decorative: cgImage, scale: displayScale)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Text(String(fallbackText.prefix(1)).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        }
    }
}
