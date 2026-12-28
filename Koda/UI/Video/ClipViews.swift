import AVFoundation
import AVKit
import SwiftUI
import UIKit

// MARK: Presenting (UIKit, so it works from context menus and the watch page alike)

enum ClipPresenter {
    /// Shows the split sheet for a downloaded video.
    static func presentSplitSheet(for download: DownloadedVideo) {
        // A menu that was just tapped is still going away: present once it has.
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard let top = MediaExporter.topViewController() else { return }
            weak var presented: UIViewController?
            let controller = UIHostingController(rootView: SplitClipsSheet(download: download) {
                presented?.dismiss(animated: true)
            })
            presented = controller
            if let sheet = controller.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
            }
            top.present(controller, animated: true)
        }
    }

    /// The system share sheet with the files themselves, so Snapchat, WhatsApp, Instagram and the rest
    /// receive videos rather than links.
    /// `onComplete` hears whether the share went out (false when the sheet was dismissed).
    static func share(_ urls: [URL], onComplete: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard !urls.isEmpty, let top = MediaExporter.topViewController() else { return }
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let onComplete {
            // Nonisolated and hopping to the main actor: UIKit doesn't promise which thread calls it.
            controller.completionWithItemsHandler = { @Sendable _, completed, _, _ in
                Task { @MainActor in onComplete(completed) }
            }
        }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
        }
        top.present(controller, animated: true)
    }

    static func saveToPhotos(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            do {
                try await MediaExporter.addToPhotos(urls)
                AppState.current?.showToast(urls.count == 1 ? "Saved to Photos" : "Saved \(urls.count) clips to Photos")
            } catch {
                AppState.current?.showToast("Couldn't save: \(error.localizedDescription)")
            }
        }
    }
}

nonisolated func clipTime(_ seconds: Double) -> String {
    seconds.rounded().formattedDuration
}

/// "12:34" or "1:02:03" as seconds.
nonisolated func parseClipTime(_ text: String?) -> Double? {
    guard let text else { return nil }
    let fields = text.split(separator: ":").map { Int($0.trimmingCharacters(in: .whitespaces)) }
    // The text is YouTube's: a field that only looks like a length ("999999999999999999:00") made
    // the integer `* 60` overflow and trap. Counted in Double, and a negative field isn't a length.
    guard !fields.isEmpty, fields.count <= 3, fields.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
    let seconds = fields.reduce(0.0) { $0 * 60 + Double($1 ?? 0) }
    // No video runs for days; past this the split plan would be millions of parts (and `clipTime`'s
    // `Int(_:)` would trap on a large enough value).
    return seconds <= 1_000_000 ? seconds : nil
}

// MARK: Split sheet

/// Choose a part length (1 minute by default, a snap's length), see how many parts that makes, split.
struct SplitClipsSheet: View {
    var download: DownloadedVideo
    var onClose: () -> Void

    @State private var length: Double = 60
    @State private var useCustom = false
    @State private var customMinutes = 4
    @State private var startAt: Double = 0
    @State private var duration: Double?
    /// Clips per group, kept for next time; 0 is all in one folder.
    @AppStorage(ClipGrouping.defaultsKey) private var groupSize = ClipGrouping.snapchatSize

    private static let presets: [Double] = [15, 30, 60, 120, 180, 300]
    private var splitter: ClipSplitter { .shared }
    private var partLength: Double { useCustom ? Double(customMinutes) * 60 : length }
    private var job: ClipSplitter.Job? { splitter.job?.videoId == download.id ? splitter.job : nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Artwork(url: download.video.thumbnailURL, cornerRadius: 8, placeholderIcon: "play.rectangle")
                            .frame(width: 96, height: 54)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(download.video.title).font(KodaFont.subheadline).lineLimit(2)
                            if let duration { Text(verbatim: clipTime(duration)).font(KodaFont.caption.monospacedDigit()).foregroundStyle(.secondary) }
                        }
                    }
                }
                if let job {
                    progressSection(job)
                } else {
                    optionsSections
                }
            }
            .navigationTitle("Split into Clips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(job?.isRunning == true ? "Hide" : "Close") { close() }
                }
                if job == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Split") { splitter.start(download, partLength: partLength, startAt: startAt,
                                                       groupSize: ClipGrouping.size(fromStored: groupSize)) }
                            .disabled(splitter.isRunning || partCount == 0)
                    }
                }
            }
        }
        .task { await loadDuration() }
    }

    private var partCount: Int {
        guard let duration else { return 0 }
        return ClipPlan.count(duration: duration, partLength: partLength, startingAt: startAt)
    }

    @ViewBuilder private var optionsSections: some View {
        Section {
            ForEach(Self.presets, id: \.self) { seconds in
                Button {
                    length = seconds; useCustom = false
                } label: {
                    HStack {
                        Text(Self.label(for: seconds)).foregroundStyle(.primary)
                        if seconds == 60 { Text("Snapchat").font(KodaFont.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if !useCustom && length == seconds { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(!useCustom && length == seconds ? .isSelected : [])
            }
            HStack {
                Button {
                    useCustom = true
                } label: {
                    HStack {
                        Text("Custom").foregroundStyle(.primary)
                        if useCustom { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .accessibilityAddTraits(useCustom ? .isSelected : [])
                Spacer()
                Stepper(value: Binding(get: { customMinutes }, set: { customMinutes = $0; useCustom = true }), in: 1...60) {
                    Text("\(customMinutes) min").monospacedDigit()
                }
                .fixedSize()
            }
        } header: {
            Text("Part length")
        } footer: {
            Text("Snapchat takes up to 60 seconds per snap, so 1 minute puts each part in one snap.")
        }

        if let duration, duration > 1 {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Start from")
                        Spacer()
                        Text(verbatim: clipTime(startAt)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $startAt, in: 0...max(duration - 1, 1), step: 1)
                        .accessibilityLabel("Start from")
                        .accessibilityValue(clipTime(startAt))
                }
            }
        }

        Section {
            if duration == nil {
                HStack { Text("Reading the video…"); Spacer(); ProgressView() }
            } else {
                LabeledContent("Parts") { Text("\(partCount)").monospacedDigit() }
                if let last = lastPartLength, partCount > 1 {
                    LabeledContent("Last part") { Text(verbatim: clipTime(last)).monospacedDigit() }
                }
            }
        } footer: {
            Text("The parts are saved in A! under Clips, and in the Files app in A! › Clips.")
        }

        ClipGroupSizeSection(stored: $groupSize, partCount: duration == nil ? nil : partCount)
    }

    private var lastPartLength: Double? {
        guard let duration else { return nil }
        return ClipPlan.parts(duration: duration, partLength: partLength, startingAt: startAt).last?.duration
    }

    @ViewBuilder private func progressSection(_ job: ClipSplitter.Job) -> some View {
        switch job.phase {
        case .preparing, .splitting:
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    ProgressView(value: job.overall) {
                        Text("Splitting…")
                    } currentValueLabel: {
                        Text(job.overall, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    }
                    if case .preparing(let p) = job.phase {
                        Text("Preparing the video…").font(KodaFont.caption).foregroundStyle(.secondary)
                        ProgressView(value: p).accessibilityLabel("Preparing the video")
                    } else {
                        Text("Part \(job.currentPart) of \(job.partCount)").font(KodaFont.caption).foregroundStyle(.secondary).monospacedDigit()
                        ProgressView(value: job.partProgress).accessibilityLabel("Part \(job.currentPart) of \(job.partCount)")
                    }
                }
                .padding(.vertical, 4)
                Button("Cancel Splitting", role: .destructive) { splitter.cancel() }
            } footer: {
                Text("You can hide this; splitting carries on. Keep A! open for long videos.")
            }
        case .done(let id):
            if let folder = ClipStore.shared.folder(id) {
                Section {
                    Label("Split into \(folder.parts.count) clips", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if folder.isGrouped, let next = folder.nextUnsharedGroup {
                        Text(verbatim: ClipGroupSizeSection.summary(partCount: folder.parts.count, size: folder.groupSize))
                            .font(KodaFont.caption).foregroundStyle(.secondary)
                        Button("Share Group \(next.number)", systemImage: "square.and.arrow.up") { ClipPresenter.shareGroup(next, of: folder) }
                    } else {
                        Button("Share All Clips", systemImage: "square.and.arrow.up") { ClipPresenter.share(folder.partURLs) }
                    }
                    Button("Save All to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos(folder.partURLs) }
                    NavigationLink { ClipFolderView(folderID: id) } label: { Label("Show Clips", systemImage: "film.stack") }
                }
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                Button("Try Again") { splitter.dismissResult() }
            }
        }
    }

    private func close() {
        splitter.dismissResult()
        onClose()
    }

    private func loadDuration() async {
        if let url = VideoDownloadManager.shared.localURL(for: download.id),
           let time = try? await AVURLAsset(url: url).load(.duration), time.isNumeric, time.seconds > 0 {
            duration = time.seconds
        } else {
            duration = parseClipTime(download.video.durationText) ?? 0
        }
    }

    static func label(for seconds: Double) -> String {
        seconds < 60 ? String(localized: "\(Int(seconds)) seconds") : (seconds == 60 ? String(localized: "1 minute") : String(localized: "\(Int(seconds / 60)) minutes"))
    }
}

// MARK: Clips screen

/// Every split video as a folder of parts.
struct ClipsView: View {
    private var store: ClipStore { .shared }
    private var splitter: ClipSplitter { .shared }
    @State private var deleting: ClipFolder?

    var body: some View {
        List {
            if let job = splitter.job, job.isRunning {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(job.title).font(KodaFont.subheadline).lineLimit(1)
                        ProgressView(value: job.overall)
                        Text(job.partCount > 0 ? String(localized: "Part \(job.currentPart) of \(job.partCount)") : String(localized: "Preparing the video…"))
                            .font(KodaFont.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                    Button("Cancel Splitting", role: .destructive) { splitter.cancel() }
                } header: { Text("Splitting") }
            }
            Section {
                ForEach(store.folders) { folder in
                    NavigationLink { ClipFolderView(folderID: folder.id) } label: { ClipFolderRow(folder: folder) }
                        .swipeActions(edge: .trailing) {
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = folder }
                        }
                        .swipeActions(edge: .leading) {
                            if folder.isGrouped, let next = folder.nextUnsharedGroup {
                                Button("Share Group \(next.number)", systemImage: "square.and.arrow.up") { ClipPresenter.shareGroup(next, of: folder) }.tint(.blue)
                            } else {
                                Button("Share", systemImage: "square.and.arrow.up") { ClipPresenter.share(folder.partURLs) }.tint(.blue)
                            }
                        }
                        .contextMenu {
                            if folder.isGrouped, let next = folder.nextUnsharedGroup {
                                Button("Share Next Group (\(next.number))", systemImage: "square.and.arrow.up.on.square") { ClipPresenter.shareGroup(next, of: folder) }
                            }
                            Button("Share All Clips", systemImage: "square.and.arrow.up") { ClipPresenter.share(folder.partURLs) }
                            Button("Save All to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos(folder.partURLs) }
                            Divider()
                            Button("Delete Folder", systemImage: "trash", role: .destructive) { deleting = folder }
                        }
                }
            } footer: {
                if !store.folders.isEmpty {
                    Text("Clips are also in the Files app in A! › Clips.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .m3ListBackground()
        .readableContentWidth()
        .overlay {
            if store.folders.isEmpty && !splitter.isRunning {
                ContentUnavailableView("No clips", systemImage: "scissors",
                                       description: Text("Split a downloaded video into clips from its menu, then share them to Snapchat, WhatsApp or Instagram."))
            }
        }
        .navigationTitle("Clips")
        .task { store.reconcile() }
        .confirmationDialog("Delete this folder?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { folder in
            Button("Delete \(folder.parts.count) Clips", role: .destructive) { store.delete(folder) }
        } message: { _ in Text("The clips will be removed from this iPhone. The downloaded video stays.") }
    }
}

private struct ClipFolderRow: View {
    var folder: ClipFolder

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let first = folder.parts.first {
                    ClipThumbnail(url: folder.url(of: first), fallback: folder.thumbnailURL)
                } else {
                    Artwork(url: folder.thumbnailURL, cornerRadius: 8, placeholderIcon: "film.stack")
                }
            }
            .frame(width: 96, height: 54)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "square.stack.fill").font(.caption2).padding(4)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(4)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(folder.title).font(KodaFont.subheadline).lineLimit(2)
                Text("\(folder.parts.count) clips • \(SplitClipsSheet.label(for: folder.partLength)) • \(ByteCountFormatter.string(fromByteCount: folder.totalBytes, countStyle: .file))")
                    .font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                if folder.isGrouped {
                    let groups = folder.groups.count
                    let shared = folder.sharedGroupCount
                    Label {
                        Text(shared == 0 ? String(localized: "\(groups) groups") : String(localized: "Shared \(shared) of \(groups) groups"))
                    } icon: {
                        Image(systemName: shared == groups ? "checkmark.circle.fill" : "rectangle.stack")
                    }
                    .font(KodaFont.caption).foregroundStyle(shared == groups ? AnyShapeStyle(.green) : AnyShapeStyle(.tint)).lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One split video's parts: play, share one, several or all, save to Photos, delete.
struct ClipFolderView: View {
    var folderID: UUID
    private var store: ClipStore { .shared }
    @State private var selection: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var playing: URL?
    @State private var confirmDeleteParts: Set<String>?
    @State private var confirmDeleteFolder = false
    @State private var regrouping: ClipFolder?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let folder = store.folder(folderID) {
                content(folder)
            } else {
                ContentUnavailableView("No clips", systemImage: "scissors")
            }
        }
        .task { store.reconcile() }
    }

    private func content(_ folder: ClipFolder) -> some View {
        let selectedURLs = folder.parts.sorted { $0.number < $1.number }.filter { selection.contains($0.id) }.map(folder.url(of:))
        let groups = folder.groups
        return List(selection: $selection) {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(folder.title).font(KodaFont.headline).lineLimit(3)
                    Text(verbatim: ClipGroupSizeSection.summary(partCount: folder.parts.count, size: groups.count > 1 ? folder.groupSize : nil))
                        .font(KodaFont.caption).foregroundStyle(.secondary)
                    if groups.count > 1 {
                        Text("Shared \(folder.sharedGroupCount) of \(groups.count) groups")
                            .font(KodaFont.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            } footer: {
                Text("Share a group to post its clips in order, one after another. Snapchat takes up to 10 per upload.")
            }
            ForEach(groups) { group in
                Section {
                    if !editMode.isEditing {
                        ClipGroupActions(folder: folder, group: group)
                    }
                    ForEach(group.parts) { part in
                        partRow(part, in: folder)
                    }
                } header: {
                    ClipGroupHeader(group: group, shared: folder.isShared(group.number))
                }
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle("Clips")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(editMode.isEditing ? "Done" : "Select") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    if !editMode.isEditing { selection = [] }
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Change Groups…", systemImage: "rectangle.stack") { regrouping = folder }
            }
            if groups.count > 1 && folder.sharedGroupCount > 0 {
                ToolbarItem(placement: .secondaryAction) {
                    Button("Clear Shared Marks", systemImage: "arrow.counterclockwise") { store.resetShared(in: folder.id) }
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Delete Folder", systemImage: "trash", role: .destructive) { confirmDeleteFolder = true }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                if editMode.isEditing {
                    Button(selection.count == folder.parts.count ? "Deselect All" : "Select All") {
                        selection = selection.count == folder.parts.count ? [] : Set(folder.parts.map(\.id))
                    }
                    Spacer()
                    Button("Save to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos(selectedURLs) }
                        .disabled(selection.isEmpty)
                    Button("Share", systemImage: "square.and.arrow.up") { ClipPresenter.share(selectedURLs) }
                        .disabled(selection.isEmpty)
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmDeleteParts = selection }
                        .disabled(selection.isEmpty)
                } else if groups.count > 1, let next = folder.nextUnsharedGroup {
                    Button("Save All to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos(folder.partURLs) }
                        .labelStyle(.iconOnly)
                    Spacer()
                    Button {
                        ClipPresenter.shareGroup(next, of: folder)
                    } label: {
                        Label("Share Next Group", systemImage: "square.and.arrow.up.on.square")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityValue(Text("Group \(next.number)"))
                } else {
                    Button("Save All to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos(folder.partURLs) }
                    Spacer()
                    Button("Share All Clips", systemImage: "square.and.arrow.up") { ClipPresenter.share(folder.partURLs) }
                }
            }
        }
        .sheet(item: $regrouping) { folder in
            ClipRegroupSheet(folder: folder)
        }
        .fullScreenCover(item: Binding(get: { playing.map(PlayingClip.init) }, set: { playing = $0?.url })) { clip in
            ClipPlayerScreen(url: clip.url)
        }
        .confirmationDialog("Delete these clips?", isPresented: Binding(get: { confirmDeleteParts != nil }, set: { if !$0 { confirmDeleteParts = nil } }),
                            titleVisibility: .visible, presenting: confirmDeleteParts) { parts in
            Button("Delete \(parts.count) Clips", role: .destructive) {
                store.delete(parts, in: folderID)
                selection.subtract(parts)
            }
        } message: { _ in Text("The clips will be removed from this iPhone.") }
        .confirmationDialog("Delete this folder?", isPresented: $confirmDeleteFolder, titleVisibility: .visible) {
            Button("Delete \(folder.parts.count) Clips", role: .destructive) {
                store.delete(folder)
                dismiss()
            }
        } message: { Text("The clips will be removed from this iPhone. The downloaded video stays.") }
    }
}

extension ClipFolderView {
    fileprivate func partRow(_ part: ClipPart, in folder: ClipFolder) -> some View {
        let url = folder.url(of: part)
        return ClipPartRow(part: part, count: folder.parts.count, url: url, fallback: folder.thumbnailURL)
            .contentShape(Rectangle())
            .onTapGesture { if editMode == .inactive { playing = url } }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Play") { playing = url }
            .swipeActions(edge: .trailing) {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDeleteParts = [part.id] }
            }
            .swipeActions(edge: .leading) {
                Button("Share", systemImage: "square.and.arrow.up") { ClipPresenter.share([url]) }.tint(.blue)
            }
            .contextMenu {
                Button("Play", systemImage: "play.fill") { playing = url }
                Button("Share…", systemImage: "square.and.arrow.up") { ClipPresenter.share([url]) }
                Button("Save to Photos", systemImage: "photo.on.rectangle") { ClipPresenter.saveToPhotos([url]) }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDeleteParts = [part.id] }
            }
            .tag(part.id)
    }
}

private struct PlayingClip: Identifiable { var url: URL; var id: URL { url } }

private struct ClipPartRow: View {
    var part: ClipPart
    var count: Int
    var url: URL
    var fallback: URL?

    var body: some View {
        HStack(spacing: 12) {
            ClipThumbnail(url: url, fallback: fallback)
                .frame(width: 96, height: 54)
                .overlay(alignment: .bottomTrailing) {
                    Text(verbatim: clipTime(part.duration)).font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(4)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Part \(part.number) of \(count)").font(KodaFont.subheadline).monospacedDigit()
                Text(verbatim: "\(clipTime(part.start)) – \(clipTime(part.start + part.duration)) • \(ByteCountFormatter.string(fromByteCount: part.bytes, countStyle: .file))")
                    .font(KodaFont.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .environment(\.layoutDirection, .leftToRight)
            }
            Spacer(minLength: 0)
            Image(systemName: "play.circle").font(.title3).foregroundStyle(.tint).accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Part \(part.number) of \(count), \(clipTime(part.duration))"))
    }
}

/// A frame from the start of a clip.
struct ClipThumbnail: View {
    var url: URL
    var fallback: URL?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Color.clear.overlay { Image(uiImage: image).resizable().scaledToFill() }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Artwork(url: fallback, cornerRadius: 8, placeholderIcon: "film")
            }
        }
        .task(id: url) { image = await ClipThumbnailCache.shared.image(for: url) }
    }
}

actor ClipThumbnailCache {
    static let shared = ClipThumbnailCache()
    private let cache = NSCache<NSURL, UIImage>()

    func image(for url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        guard let frame = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image else { return nil }
        let image = UIImage(cgImage: frame)
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

/// Plays one clip full screen, with a close button (the player's own doesn't dismiss a SwiftUI cover).
private struct ClipPlayerScreen: View {
    var url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ClipPlayerView(url: url)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).padding(6) }
                    .tonalButton()
                    .accessibilityLabel("Close")
                    .padding(.leading, 16).padding(.top, 60)
            }
    }
}

private struct ClipPlayerView: UIViewControllerRepresentable {
    var url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        MusicPlayer.shared.pause()
        VideoPlayerModel.shared.pause()
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        player.play()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
    }
}
