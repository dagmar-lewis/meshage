import SwiftUI
import UIKit

/// What a bubble asks the thread to present full screen (image viewer).
struct AttachmentPreview: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
}

/// Full-screen attachment viewer: black canvas, pinch/double-tap zoom, pan
/// when zoomed, close + share in floating glass orbs. Quiet chrome so the
/// photo carries the screen.
struct ImageViewer: View {
    let url: URL
    let name: String

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var showChrome = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(zoom)
                    .offset(offset)
                    .gesture(dragGesture)
                    .simultaneousGesture(magnificationGesture)
                    .onTapGesture(count: 2) { toggleZoom() }
                    .onTapGesture(count: 1) {
                        withAnimation(Theme.Motion.quickSpring) { showChrome.toggle() }
                    }
                    .accessibilityLabel("Photo, \(name)")
            } else {
                VStack(spacing: Theme.Space.sm) {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.6))
                    Text("Couldn't load photo")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if showChrome {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .glassSurface(in: Circle(), interactive: true)
                }
                .padding(Theme.Space.md)
                .accessibilityLabel("Close")
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .overlay(alignment: .topTrailing) {
            if showChrome {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .glassSurface(in: Circle(), interactive: true)
                }
                .padding(Theme.Space.md)
                .accessibilityLabel("Share photo")
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .overlay(alignment: .bottom) {
            if showChrome {
                Text(name)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                    .glassSurface(in: Capsule())
                    .padding(.bottom, Theme.Space.lg)
                    .transition(.opacity)
            }
        }
        .task(id: url) {
            image = ImageAttachment.thumbnail(at: url, maxPixelSize: 2048)
                ?? UIImage(contentsOfFile: url.path)
        }
    }

    private var magnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                zoom = min(max(baseZoom * value, 1), 6)
            }
            .onEnded { _ in
                baseZoom = zoom
                if zoom <= 1.01 { resetZoom() }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                guard zoom > 1.01 else { return }
                offset = CGSize(
                    width: baseOffset.width + value.translation.width,
                    height: baseOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                if zoom > 1.01 {
                    baseOffset = offset
                } else {
                    offset = .zero
                    baseOffset = .zero
                }
            }
    }

    private func toggleZoom() {
        withAnimation(Theme.Motion.defaultSpring) {
            if zoom > 1.01 {
                resetZoom()
            } else {
                zoom = 2.5
                baseZoom = 2.5
            }
        }
    }

    private func resetZoom() {
        zoom = 1
        baseZoom = 1
        offset = .zero
        baseOffset = .zero
    }
}
