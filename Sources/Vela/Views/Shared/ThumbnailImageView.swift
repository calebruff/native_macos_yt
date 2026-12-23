import CoreGraphics
import SwiftUI
import VelaCore

struct ThumbnailImageView: View {
    let url: URL?
    var maxPixelSize: Int = ThumbnailPipeline.defaultCardThumbnailPoints

    @Environment(\.displayScale) private var displayScale
    @State private var cgImage: CGImage?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.secondary.opacity(0.14))

            if let cgImage {
                Image(decorative: cgImage, scale: displayScale)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity.animation(.easeOut(duration: 0.16)))
            }
        }
        .task(id: url) {
            cgImage = nil
            guard let url else { return }
            let targetPixels = ThumbnailPipeline.targetPixelSize(points: maxPixelSize, displayScale: displayScale)
            let loaded = await ThumbnailPipeline.shared.image(for: url, maxPixelSize: targetPixels)
            if !Task.isCancelled {
                cgImage = loaded
            }
        }
    }
}

struct AvatarImageView: View {
    let url: URL?
    let fallbackText: String
    var size: CGFloat = 32

    @Environment(\.displayScale) private var displayScale
    @State private var cgImage: CGImage?

    var body: some View {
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
        .task(id: url) {
            cgImage = nil
            guard let url else { return }
            let targetPixels = max(64, Int(size * max(1.0, displayScale) * 2))
            let loaded = await ThumbnailPipeline.shared.image(for: url, maxPixelSize: targetPixels)
            if !Task.isCancelled {
                cgImage = loaded
            }
        }
    }
}
