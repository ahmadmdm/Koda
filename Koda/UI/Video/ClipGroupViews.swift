import SwiftUI

// MARK: Choosing the group size

/// "Clips per group": 10 (Snapchat's limit per upload), 5, 8, 15, 20, all in one folder, or 1–50, and
/// what that makes for `partCount` parts. `stored` is 0 for one folder.
struct ClipGroupSizeSection: View {
    @Binding var stored: Int
    var partCount: Int?

    private var size: Int? { ClipGrouping.size(fromStored: stored) }
    private var isCustom: Bool { size.map { !ClipGrouping.presets.contains($0) } ?? false }

    var body: some View {
        Section {
            ForEach(ClipGrouping.presets, id: \.self) { n in
                choice(selected: size == n, accessibility: Text("\(n) clips per group")) {
                    Text("\(n) clips").monospacedDigit()
                    if n == ClipGrouping.snapchatSize {
                        Text("Snapchat").font(KodaFont.caption).foregroundStyle(.secondary)
                    }
                } action: { stored = n }
            }
            choice(selected: size == nil, accessibility: Text("All in one folder")) {
                Text("All in one folder")
            } action: { stored = ClipGrouping.noGrouping }
            Stepper(value: Binding(get: { size ?? ClipGrouping.snapchatSize }, set: { stored = $0 }),
                    in: ClipGrouping.customRange) {
                HStack {
                    Text("Custom")
                    Spacer()
                    if isCustom {
                        Text("\(size ?? 0) clips").monospacedDigit().foregroundStyle(.tint)
                    }
                }
            }
            .accessibilityLabel("Clips per group")
            .accessibilityValue(Text(size.map { String(localized: "\($0) clips") } ?? String(localized: "All in one folder")))
            if let partCount, partCount > 0 {
                Text(verbatim: Self.summary(partCount: partCount, size: size))
                    .font(KodaFont.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityLabel(Text(verbatim: Self.summary(partCount: partCount, size: size)))
            }
        } header: {
            Text("Clips per group")
        } footer: {
            Text("Snapchat takes up to 10 clips per upload. Each group gets its own folder, so one share sends a whole group.")
        }
    }

    private func choice<Label: View>(selected: Bool, accessibility: Text, @ViewBuilder label: () -> Label,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                label().foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(accessibility)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// "12 clips → 2 groups (10 + 2)" (in Arabic "١٢ مقطع ← مجموعتان (١٠ + ٢)"), or "… → one folder".
    static func summary(partCount: Int, size: Int?) -> String {
        let sizes = ClipGrouping.sizes(count: partCount, size: size)
        let groups = sizes.count > 1
            ? String(localized: "\(sizes.count) groups (\(ClipGrouping.breakdown(sizes)))")
            : String(localized: "one folder")
        return String(localized: "\(partCount) clips → \(groups)")
    }
}

// MARK: Regrouping

/// Changes how an existing split is grouped: the files move between folders, nothing is re-encoded.
struct ClipRegroupSheet: View {
    var folder: ClipFolder
    @State private var stored: Int
    @State private var working = false
    @Environment(\.dismiss) private var dismiss

    init(folder: ClipFolder) {
        self.folder = folder
        _stored = State(initialValue: folder.groupSize ?? ClipGrouping.noGrouping)
    }

    var body: some View {
        NavigationStack {
            Form {
                ClipGroupSizeSection(stored: $stored, partCount: folder.parts.count)
                Section {
                } footer: {
                    Text("The clips move into the new folders; nothing is re-encoded. The shared marks start over.")
                }
            }
            .navigationTitle("Change Groups")
            .m3ListBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Apply") {
                            working = true
                            Task {
                                await ClipStore.shared.regroup(folder.id, size: ClipGrouping.size(fromStored: stored))
                                dismiss()
                            }
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(working)
    }
}

// MARK: A group in the folder screen

/// "Group 1 · 10 clips · 9:58", with a "Shared" mark once the group has gone out.
struct ClipGroupHeader: View {
    var group: ClipGroup
    var shared: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            // Two lines rather than "Group 1 · 10 clips · 9:58": in Arabic the middle dot reads as a
            // zero (٠) between the digits.
            VStack(alignment: .leading, spacing: 2) {
                Text("Group \(group.number)").font(KodaFont.headline).foregroundStyle(.primary)
                Text(verbatim: Self.detail(group)).font(KodaFont.caption).monospacedDigit()
            }
            .textCase(nil)
            Spacer(minLength: 8)
            if shared {
                Label("Shared", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .textCase(nil)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// "10 clips – 9:58".
    static func detail(_ group: ClipGroup) -> String {
        String(localized: "\(group.parts.count) clips") + " – " + clipTime(group.duration)
    }
}

/// The group's own actions: share exactly its clips in order (one Snapchat upload), save them to
/// Photos, mark it shared or not.
struct ClipGroupActions: View {
    var folder: ClipFolder
    var group: ClipGroup

    private var shared: Bool { folder.isShared(group.number) }

    var body: some View {
        VStack(spacing: 10) {
            Button {
                ClipPresenter.shareGroup(group, of: folder)
            } label: {
                Label("Share Group", systemImage: "square.and.arrow.up")
                    .font(KodaFont.headline)
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel(Text("Share group \(group.number)"))
            .accessibilityHint(Text("\(group.parts.count) clips, in order"))
            HStack(spacing: 10) { secondary }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var secondary: some View {
        Button {
            ClipPresenter.saveToPhotos(folder.urls(of: group))
        } label: {
            Label("Save Group to Photos", systemImage: "photo.on.rectangle")
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text("Save group \(group.number) to Photos"))

        Menu {
            if shared {
                Button("Mark as Not Shared", systemImage: "circle") {
                    ClipStore.shared.setShared(false, group: group.number, in: folder.id)
                }
            } else {
                Button("Mark as Shared", systemImage: "checkmark.circle") {
                    ClipStore.shared.setShared(true, group: group.number, in: folder.id)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text("More for group \(group.number)"))
    }
}

extension ClipPresenter {
    /// Shares exactly the group's clips, in order, and marks the group shared once the share went out.
    static func shareGroup(_ group: ClipGroup, of folder: ClipFolder) {
        let id = folder.id
        let number = group.number
        share(folder.urls(of: group)) { completed in
            if completed { ClipStore.shared.setShared(true, group: number, in: id) }
        }
    }
}
