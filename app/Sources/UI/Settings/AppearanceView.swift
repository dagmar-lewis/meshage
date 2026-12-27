import PhotosUI
import SwiftUI
import UIKit

/// Appearance sheet: theme picker (local, light/dark-aware) and chat
/// background picker (procedural pattern, solid canvas, or local-only photo).
/// Presented by `ThemeHost` outside the re-rendered root so picking a theme
/// keeps this sheet alive and previews update live.
struct AppearanceView: View {
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dismiss) private var dismiss

    @State private var pickerItem: PhotosPickerItem?
    @State private var processingPhoto = false
    @State private var photoError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    themeSection
                    backgroundSection
                    privacyFootnote
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.top, Theme.Space.sm)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background { Palette.background.ignoresSafeArea() }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onChange(of: pickerItem) { _, item in
                loadPhoto(item)
            }
        }
    }

    // MARK: Theme

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel("Theme")
            Text("Colors follow your system Light or Dark appearance. Your choice stays on this device.")
                .font(.footnote)
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, Theme.Space.xs)

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: Theme.Space.sm), GridItem(.flexible(), spacing: Theme.Space.sm)],
                spacing: Theme.Space.sm
            ) {
                ForEach(AppThemeID.allCases) { id in
                    Button {
                        withAnimation(Theme.Motion.quickFade) {
                            theme.selectTheme(id)
                        }
                        Haptics.selection()
                    } label: {
                        ThemePreviewCard(themeID: id, selected: theme.themeID == id)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(id.title) theme. \(id.tagline)")
                    .accessibilityValue(theme.themeID == id ? "Selected" : "")
                    .accessibilityAddTraits(theme.themeID == id ? [.isButton, .isSelected] : .isButton)
                }
            }
        }
    }

    // MARK: Chat background

    private var backgroundSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel("Chat background")
            Picker("Chat background", selection: Binding(
                get: { theme.backgroundKind },
                set: { theme.setBackgroundKind($0) }
            )) {
                ForEach(ChatBackgroundKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Chat background type")

            AppearanceBackgroundPreview()

            switch theme.backgroundKind {
            case .pattern:
                Text("A quiet \(theme.themeID.title) pattern drawn on this device — subtle enough to sit behind every bubble.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            case .solid:
                Text("Plain \(theme.themeID.title) canvas — the calmest option.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            case .photo:
                photoControls
            }
        }
    }

    @ViewBuilder
    private var photoControls: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let image = theme.photoImage {
                HStack(spacing: Theme.Space.sm) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Palette.separator, lineWidth: 0.75)
                        )
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Photo background")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Palette.textPrimary)
                        Text("Stored only on this device")
                            .font(.caption)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: Theme.Space.sm) {
                    PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                        Label(processingPhoto ? "Preparing…" : "Change photo", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(processingPhoto)

                    Button(role: .destructive) {
                        theme.removePhoto()
                        photoError = nil
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                    .buttonStyle(SecondaryButtonStyle(tint: Palette.destructive))
                }
            } else {
                PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                    Label(processingPhoto ? "Preparing…" : "Choose a photo", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(processingPhoto)

                Text("Pick a photo from your library. It stays in this app's protected storage — never uploaded, never sent in a message, and stripped of location and camera metadata before saving.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)
            }

            if let photoError {
                Text(photoError)
                    .font(.footnote)
                    .foregroundStyle(Palette.unreachable)
                    .padding(.horizontal, Theme.Space.xs)
            }

            VStack(spacing: Theme.Space.sm) {
                sliderRow(
                    title: "Blur",
                    value: theme.photoBlur,
                    range: 0...24,
                    step: 1,
                    display: "\(Int(theme.photoBlur.rounded()))"
                ) { theme.setPhotoBlur($0) }
                sliderRow(
                    title: "Dim",
                    value: theme.photoDim,
                    range: 0...0.85,
                    step: 0.05,
                    display: "\(Int((theme.photoDim * 100).rounded()))%"
                ) { theme.setPhotoDim($0) }
            }
            .padding(Theme.Space.sm + 2)
            .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
            .opacity(theme.photoImage == nil ? 0.45 : 1)
            .allowsHitTesting(theme.photoImage != nil)
            .accessibilityHidden(theme.photoImage == nil)
        }
    }

    private func sliderRow(
        title: String,
        value: Double,
        range: ClosedRange<Double>,
        step: Double,
        display: String,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(Palette.textPrimary)
                Spacer()
                Text(display)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
            }
            Slider(
                value: Binding(get: { value }, set: { onChange($0) }),
                in: range,
                step: step
            )
            .tint(Palette.accent)
            .accessibilityLabel(title)
            .accessibilityValue(display)
        }
    }

    private var privacyFootnote: some View {
        Label(
            "Themes and chat backgrounds affect only this device. They are never sent in messages, contact cards, notifications, or relay traffic.",
            systemImage: "lock.fill"
        )
        .font(.footnote)
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Theme.Space.xs)
        .padding(.top, Theme.Space.xs)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .foregroundStyle(Palette.textTertiary)
            .padding(.horizontal, Theme.Space.xs)
    }

    // MARK: Photo loading

    private func loadPhoto(_ item: PhotosPickerItem?) {
        guard let item else { return }
        processingPhoto = true
        photoError = nil
        Task { @MainActor in
            defer {
                processingPhoto = false
                pickerItem = nil
            }
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else {
                    photoError = "That image couldn't be loaded. Try another photo."
                    return
                }
                guard theme.setPhoto(image) else {
                    photoError = "That image couldn't be saved. Try another photo."
                    return
                }
                Haptics.selection()
            } catch {
                photoError = "That image couldn't be loaded. Try another photo."
            }
        }
    }
}

// MARK: - Previews

/// Small live chat mock: the chosen theme's canvas/pattern behind sample
/// incoming and outgoing bubbles, with the selected background on top.
private struct AppearanceBackgroundPreview: View {
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let resolved = ThemeCatalog.resolved(
            theme: theme.themeID,
            dark: colorScheme == .dark,
            highContrast: colorSchemeContrast == .increased
        )
        ZStack {
            ChatBackgroundView(
                theme: theme.themeID,
                kind: theme.backgroundKind,
                photoImage: theme.photoImage,
                blur: theme.photoBlur,
                dim: theme.photoDim
            )
            VStack(spacing: 8) {
                HStack {
                    previewBubble("See you at six?", incoming: true, resolved: resolved)
                    Spacer(minLength: 36)
                }
                HStack {
                    Spacer(minLength: 36)
                    previewBubble("On my way", incoming: false, resolved: resolved)
                }
                HStack {
                    previewBubble("Perfect", incoming: true, resolved: resolved)
                    Spacer(minLength: 60)
                }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .frame(height: 196)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(Palette.separator, lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }

    private func previewBubble(_ text: String, incoming: Bool, resolved: ResolvedTheme) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(incoming ? Color(uiColor: resolved.textPrimary) : Color(uiColor: resolved.outgoingText))
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                incoming ? Color(uiColor: resolved.surface) : Color(uiColor: resolved.outgoingBubble),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(incoming ? Color(uiColor: resolved.incomingStroke) : .clear, lineWidth: 0.75)
            )
    }
}

/// Theme chooser card: a mini chat preview rendered in that theme's own
/// palette, with the label chrome in the *current* app palette.
private struct ThemePreviewCard: View {
    let themeID: AppThemeID
    let selected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let resolved = ThemeCatalog.resolved(
            theme: themeID,
            dark: colorScheme == .dark,
            highContrast: colorSchemeContrast == .increased
        )
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color(uiColor: resolved.canvas)
                if resolved.patternAlpha > 0 {
                    ChatPatternView(
                        style: resolved.patternStyle,
                        ink: resolved.patternInkColor,
                        alpha: resolved.patternAlpha
                    )
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Spacer(minLength: 22)
                        previewBubble("Hey!", outgoing: true, resolved: resolved)
                    }
                    HStack {
                        previewBubble("You around?", outgoing: false, resolved: resolved)
                        Spacer(minLength: 16)
                    }
                }
                .padding(9)
            }
            .frame(height: 94)
            .clipped()

            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(themeID.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(themeID.tagline)
                        .font(.caption2)
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous)
                .strokeBorder(selected ? Palette.accent : Palette.separator, lineWidth: selected ? 2 : 0.75)
        )
        .shadow(color: Palette.shadow, radius: selected ? 8 : 3, y: 2)
    }

    private func previewBubble(_ text: String, outgoing: Bool, resolved: ResolvedTheme) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(outgoing ? Color(uiColor: resolved.outgoingText) : Color(uiColor: resolved.textPrimary))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                outgoing ? Color(uiColor: resolved.outgoingBubble) : Color(uiColor: resolved.surface),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(outgoing ? .clear : Color(uiColor: resolved.incomingStroke), lineWidth: 0.6)
            )
    }
}
