import SwiftUI

/// Safety-number comparison (PLAN §2): both people read the same 60 digits
/// aloud; matching digits prove nobody sits between the two identities.
struct VerifyView: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var identity: IdentityManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let routingID: String

    private var contact: Contact? {
        store.contact(routingID: routingID)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let contact {
                    content(contact)
                } else {
                    EmptyStateView(
                        icon: "person.slash",
                        title: "Contact not found",
                        detail: "This contact was removed."
                    )
                }
            }
            .background(Palette.background)
            .navigationTitle(contact.map { "Verify \($0.displayName)" } ?? "Verify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func content(_ contact: Contact) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                HStack(alignment: .top, spacing: Theme.Space.sm) {
                    IconTile(systemImage: "checkmark.shield.fill", tint: Palette.accent, size: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Compare these digits")
                            .font(.headline)
                            .foregroundStyle(Palette.textPrimary)
                        Text("Read them aloud with \(contact.displayName) in person or in a call you trust. If they match, nobody is between you.")
                            .font(.footnote)
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                IdentityRibbon(
                    fingerprint: contact.identity?.displayFingerprint ?? "",
                    state: contact.verifiedAt > 0 ? .verified : .unverified
                )

                safetyNumberCard(contact)

                HStack(spacing: Theme.Space.sm) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("YOUR IDENTITY")
                            .font(.caption2.weight(.semibold))
                            .tracking(0.9)
                            .foregroundStyle(Palette.textTertiary)
                        FingerprintView(fingerprint: identity.displayFingerprint, compact: true)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(radius: Theme.Radius.lg)

                Text("They change if either identity is replaced — if they ever don't match, stop and verify again.")
                    .font(.footnote)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Theme.Space.xs)

                verificationSection(contact)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.background)
    }

    // MARK: Sections

    private func safetyNumberCard(_ contact: Contact) -> some View {
        let number = safetyNumber(for: contact)
        let groups = number.split(separator: " ").map(String.init)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("SAFETY NUMBER")
                .font(.caption2.weight(.semibold))
                .tracking(0.9)
                .foregroundStyle(Palette.textTertiary)
            if number.isEmpty {
                Text("Identity unavailable")
                    .font(.footnote)
                    .foregroundStyle(Palette.textTertiary)
            } else {
                LazyVGrid(columns: numberColumns, alignment: .leading, spacing: 8) {
                    ForEach(groups.indices, id: \.self) { index in
                        Text(groups[index])
                            .font(Theme.Mono.font(.title3, weight: .semibold))
                            .foregroundStyle(Palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Theme.Space.sm)
                            .padding(.vertical, Theme.Space.xs)
                            .background(
                                Palette.surfaceSunken,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                            )
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Safety number")
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: Theme.Radius.card)
    }

    @ViewBuilder
    private func verificationSection(_ contact: Contact) -> some View {
        if contact.verifiedAt > 0 {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                HStack(spacing: Theme.Space.sm) {
                    IconTile(systemImage: "checkmark.seal.fill", tint: Palette.accent, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verified on \(mediumDate(Date(timeIntervalSince1970: contact.verifiedAt)))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.textPrimary)
                        Text("The safety number matched in person.")
                            .font(.footnote)
                            .foregroundStyle(Palette.textSecondary)
                    }
                }
                Button {
                    store.markVerified(routingID: routingID, at: Date(timeIntervalSince1970: 0))
                } label: {
                    Label("Clear verification", systemImage: "xmark.seal")
                }
                .buttonStyle(SecondaryButtonStyle(tint: Palette.textSecondary))
            }
            .padding(Theme.Space.md)
            .cardSurface(radius: Theme.Radius.lg)
        } else {
            Button {
                store.markVerified(routingID: routingID)
                dismiss()
            } label: {
                Label("Mark as verified", systemImage: "checkmark.seal.fill")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(safetyNumber(for: contact).isEmpty)
        }
    }

    // MARK: Helpers

    /// One column at accessibility text sizes so the digits never clip.
    private var numberColumns: [GridItem] {
        let count = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        return Array(repeating: GridItem(.flexible(), alignment: .leading), count: count)
    }

    private func safetyNumber(for contact: Contact) -> String {
        guard let peer = contact.identity else { return "" }
        return SafetyNumber.compute(my: identity.accountBundle, peer: peer)
    }

    private func mediumDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}
