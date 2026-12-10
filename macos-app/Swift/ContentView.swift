import AppKit
import SwiftUI

private enum AudioPreset: String, CaseIterable, Identifiable {
    case appleUniversal = "apple-universal"
    case appleHighQuality = "apple-high-quality"
    case iPodLegacyAAC = "ipod-legacy-aac"
    case iPodLegacyMP3 = "ipod-legacy-mp3"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .appleUniversal: return "Apple Universal"
        case .appleHighQuality: return "iPhone & iPad High Quality"
        case .iPodLegacyAAC: return "iPod Legacy AAC"
        case .iPodLegacyMP3: return "Older iPod MP3"
        }
    }

    var specification: String {
        switch self {
        case .appleUniversal: return "AAC · 128 kbps · 44.1 kHz"
        case .appleHighQuality: return "AAC · 256 kbps · 44.1 kHz"
        case .iPodLegacyAAC: return "AAC · 128 kbps · 44.1 kHz"
        case .iPodLegacyMP3: return "MP3 · 128 kbps · 44.1 kHz"
        }
    }

    var detail: String {
        switch self {
        case .appleUniversal:
            return "Recommended for iPhone, iPad, and AAC-capable iPods."
        case .appleHighQuality:
            return "Larger files for modern devices. Source quality may be lower."
        case .iPodLegacyAAC:
            return "Conservative AAC settings for compatible iPod models."
        case .iPodLegacyMP3:
            return "Broad support for early or MP3-focused iPod libraries."
        }
    }
}

private enum YouTubeArtworkChoice: String {
    case video
    case both
    case none
}

private enum VideoPreset: String, CaseIterable, Identifiable {
    case mp4_720 = "video-mp4-720"
    case mp4_1080 = "video-mp4-1080"
    case mkvBest = "video-mkv-best"

    var id: String { rawValue }
    var name: String {
        switch self {
        case .mp4_720: return "MP4 · Up to 720p"
        case .mp4_1080: return "MP4 · Up to 1080p"
        case .mkvBest: return "MKV · Best available"
        }
    }
}

private enum VideoCodec: String, CaseIterable, Identifiable {
    case h264, hevc
    var id: String { rawValue }
    var name: String { self == .h264 ? "H.264 · Copy source" : "H.265 / HEVC · Convert" }
}

struct ContentView: View {
    @StateObject private var worker = WorkerManager()
    @StateObject private var queue = DownloadQueue()
    @StateObject private var updater = UpdateManager()
    @State private var playlistURL = ""
    @State private var destination: URL?
    @State private var preset = AudioPreset.appleUniversal
    @State private var downloadVideo = false
    @State private var videoPreset = VideoPreset.mp4_1080
    @State private var videoCodec = VideoCodec.h264
    @State private var createAppleMusicPlaylist = true
    @State private var concurrentDownloads = 3
    @State private var youtubeArtwork = YouTubeArtworkChoice.video
    @State private var showYouTubeThumbnailPrompt = false
    @State private var youtubeURLIsPlaylist = false

    var body: some View {
        NavigationSplitView {
            settingsSidebar
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 340)
        } detail: {
            mainContent
                .navigationTitle(worker.playlist?.name ?? "Playlist Ferry")
                .toolbar { toolbarContent }
        }
        .frame(minWidth: 820, minHeight: 560)
        .alert("Choose YouTube artwork", isPresented: $showYouTubeThumbnailPrompt) {
            Button(youtubeURLIsPlaylist ? "Include Track + Playlist Artwork" : "Include Thumbnail") {
                youtubeArtwork = youtubeURLIsPlaylist ? .both : .video
                previewSelectedURL()
            }
            Button("Skip Artwork") {
                youtubeArtwork = .none
                previewSelectedURL()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(youtubeURLIsPlaylist
                 ? "Embed each video's thumbnail and save the playlist thumbnail as a separate JPEG, or leave artwork unset."
                 : "Choose whether to embed the video's thumbnail as audio artwork.")
        }
        .alert(item: $updater.availableUpdate) { update in
            Alert(
                title: Text("Playlist Ferry \(update.version) is available"),
                message: Text("Download, verify, and install the update now? Playlist Ferry will restart when installation finishes."),
                primaryButton: .default(Text("Download and Install")) {
                    Task { await updater.install(update) }
                },
                secondaryButton: .cancel(Text("Later"))
            )
        }
        .task { await updater.checkForUpdates() }
        .onChange(of: concurrentDownloads) { queue.setConcurrency($0) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            worker.cancel()
            queue.cancelAll()
        }
    }

    private var settingsSidebar: some View {
        Form {
            Section("Save Location") {
                Button(action: chooseFolder) {
                    Label("Choose Folder…", systemImage: "folder")
                }
                Text(destination?.path ?? "No folder selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityLabel("Save location")
                    .accessibilityValue(destination?.path ?? "No folder selected")
            }

            Section("Download Format") {
                Toggle("Download YouTube video", isOn: $downloadVideo)
                    .disabled(worker.busy)
                if downloadVideo {
                    Picker("Video preset", selection: $videoPreset) {
                        ForEach(VideoPreset.allCases) { option in
                            Text(option.name).tag(option)
                        }
                    }
                    .disabled(worker.busy)
                    DisclosureGroup("Advanced video options") {
                        if videoPreset != .mkvBest {
                            Picker("Video codec", selection: $videoCodec) {
                                ForEach(VideoCodec.allCases) { codec in
                                    Text(codec.name).tag(codec)
                                }
                            }
                            .disabled(worker.busy)
                            Text(videoCodec == .hevc
                                 ? "H.265 converts after downloading, using hardware encoding when available and software otherwise. It adds processing time and may change quality and file size. It does not reduce download data."
                                 : "H.264 keeps the source video without re-encoding, for broad playback compatibility.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("MKV preserves the best available source codec without converting it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("MP4 includes AAC audio. MKV keeps the best available quality and may require a player such as VLC. Resolution depends on the source.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Video downloads require a YouTube source. Artwork and Apple Music playlist export apply to audio only.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("Preset", selection: $preset) {
                        ForEach(AudioPreset.allCases) { option in
                            Text(option.name).tag(option)
                        }
                    }
                    .labelsHidden()
                    .disabled(worker.busy)
                    Text(preset.specification).font(.callout).fontWeight(.medium)
                    Text(preset.detail).font(.caption).foregroundStyle(.secondary)
                }
                Stepper("Concurrent downloads: \(concurrentDownloads)", value: $concurrentDownloads, in: 1...8)
                Text("Higher values finish sooner but use more bandwidth and processing power.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Create Apple Music playlist", isOn: $createAppleMusicPlaylist)
                    .disabled(downloadVideo)
                Text("Creates an importable .m3u8 playlist beside the downloaded tracks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("YouTube artwork", selection: $youtubeArtwork) {
                    Text("Video thumbnails").tag(YouTubeArtworkChoice.video)
                    Text("Video + playlist artwork").tag(YouTubeArtworkChoice.both)
                    Text("None").tag(YouTubeArtworkChoice.none)
                }
                .disabled(downloadVideo)
                .help("Artwork choice captured when YouTube audio links are added to the queue")
            }

            Section("Source") {
                Label("Spotify playlists", systemImage: "music.note.list")
                Label("YouTube playlists and videos", systemImage: "play.rectangle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Section("Updates") {
                Button {
                    Task { await updater.checkForUpdates(showCurrentStatus: true) }
                } label: {
                    Label(updater.busy ? "Working…" : "Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(updater.busy)
                if !updater.status.isEmpty {
                    Text(updater.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Download Settings")
    }

    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            playlistInput
            feedback
            if !queue.sources.isEmpty {
                if let playlist = worker.playlist {
                    DisclosureGroup("Preview · \(playlist.name)") {
                        playlistView(playlist).frame(height: 240)
                    }
                }
                queueView
            } else if let playlist = worker.playlist {
                playlistView(playlist)
            } else {
                emptyState
            }
        }
        .padding(24)
    }

    private var playlistInput: some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Spotify or YouTube links", text: $playlistURL)
                    .textFieldStyle(.plain)
                    .onSubmit(previewPlaylist)
                    .accessibilityHint("Enter public Spotify or YouTube links separated by whitespace; Preview accepts one link")
                Button("Preview", action: previewPlaylist)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canPreview)
                    .keyboardShortcut(.return, modifiers: [.command])
                Button("Add to Queue", action: enqueueLink)
                    .disabled(destination == nil || playlistURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Queue one or more whitespace-separated links with the current format and folder; current downloads continue")
            }
            .padding(6)
        } label: {
            Label("Playlist or Video", systemImage: "music.note")
        }
    }

    @ViewBuilder
    private var feedback: some View {
        if worker.busy {
            HStack(spacing: 10) {
                if worker.isPaused {
                    Image(systemName: "pause.circle")
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(worker.isPaused ? "All downloads paused" : worker.tracks.isEmpty ? "Loading source…" : "Downloading…")
                Spacer()
                if worker.canPauseDownloads {
                    Button(worker.isPaused ? "Resume" : "Pause") {
                        if worker.isPaused { worker.resumeDownloads() } else { worker.pauseDownloads() }
                    }
                }
                Button("Cancel Preview", role: .cancel) { worker.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .accessibilityElement(children: .combine)
        } else if let message = worker.message {
            Label(message, systemImage: "info.circle")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        if queue.sources.isEmpty, let message = queue.message {
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func playlistView(_ playlist: PlaylistMetadata) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.name).font(.title2).fontWeight(.semibold)
                    Text("By \(playlist.author_name) · \(worker.tracks.count) tracks")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: startDownload) {
                    Label("Add Preview to Queue", systemImage: "text.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canDownload)
                .keyboardShortcut("d", modifiers: [.command])
            }

            List(worker.tracks) { track in
                TrackRow(
                    track: track,
                    status: worker.isPaused && worker.statuses[track.id] == "Downloading" ? "Paused" : worker.statuses[track.id],
                    progress: worker.transferProgress[track.id],
                    paused: worker.isPaused,
                    manualURL: Binding(
                        get: { worker.manualURL(for: track.id) },
                        set: { worker.setManualURL($0, for: track.id) }
                    ),
                    canRetry: destination != nil && !worker.busy
                        && (!downloadVideo || isYouTubeURL(worker.previewedURL ?? "")),
                    retry: { retryTrack(track) }
                )
                .contentShape(Rectangle())
                .contextMenu {
                    if queue.isPaused {
                        Button { queue.resumeAll() } label: {
                            Label("Resume all downloads", systemImage: "play.fill")
                        }
                    } else {
                        Button { queue.pauseAll() } label: {
                            Label("Pause all downloads", systemImage: "pause.fill")
                        }
                        .disabled(!queue.hasWork)
                    }
                    Divider()
                    Button { showInFinder(track) } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .disabled(worker.location(for: track.id) == nil && destination == nil)
                }
            }
            .listStyle(.inset)
            .overlay {
                if worker.tracks.isEmpty {
                    Text("This playlist has no downloadable tracks.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "music.note.list")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Add a playlist or video").font(.title2).fontWeight(.semibold)
            Text("Paste a public Spotify playlist or YouTube link above to review it before downloading.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 390)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var queueView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Download queue · \(queue.items.count) items").font(.title2).fontWeight(.semibold)
                Spacer()
                Button("Clear Finished") { queue.clearFinished() }
            }
            HStack {
                Button("Pause All") { queue.pauseAll() }.disabled(!queue.hasWork || queue.isPaused)
                Button("Resume All") { queue.resumeAll() }.disabled(!queue.hasPausedItems)
                Button("Cancel All", role: .cancel) { queue.cancelAll() }.disabled(!queue.hasWork)
                    .keyboardShortcut(worker.busy ? nil : .cancelAction)
                Spacer()
                Text("\(queue.items.filter { $0.state == .active }.count) active · \(queue.items.filter { $0.state == .queued }.count) queued")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if queue.isPaused {
                Label("Queue paused. Added links will wait for Resume All.", systemImage: "pause.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message = queue.message { Text(message).font(.caption).textSelection(.enabled) }
            if let notice = queue.capacityNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            List {
                ForEach(queue.sources.filter { $0.playlistURL != nil || $0.artworkURL != nil }) { source in
                    HStack {
                        Text(source.metadata?.name ?? "Completed source").font(.caption).lineLimit(1)
                        Spacer()
                        if let playlist = source.playlistURL {
                            Button("Show Playlist") { reveal(playlist) }.font(.caption)
                        }
                        if let artwork = source.artworkURL {
                            Button("Show Artwork") { reveal(artwork) }.font(.caption)
                        }
                    }
                }
                ForEach(queue.sources.filter { $0.loading || $0.error != nil || $0.artworkTask != nil }) { source in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.metadata?.name ?? source.url).lineLimit(1)
                        Text(source.error ?? (source.artworkTask != nil ? "Saving playlist artwork…" : source.started ? "Loading link…" : "Link queued for preview"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(queue.items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(item.sourceName) · \(item.settings.displayName) · \(item.settings.destination.lastPathComponent)")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .help(item.settings.destination.path)
                        TrackRow(track: item.track, status: item.status, progress: item.progress, paused: item.held,
                            manualURL: Binding(get: { item.manualURL }, set: { queue.setManualURL($0, for: item) }),
                            canRetry: item.state == .failed || item.state == .canceled,
                            retry: { queue.retry(item, manualURL: item.manualURL) })
                    }
                    .contentShape(Rectangle())
                    .contextMenu {
                        if item.state == .paused {
                            Button { queue.resume(item) } label: { Label("Resume Download", systemImage: "play.fill") }
                        } else {
                            Button { queue.pause(item) } label: { Label("Pause Download", systemImage: "pause.fill") }
                                .disabled(item.state != .active && item.state != .queued)
                        }
                        Button("Cancel Download", role: .cancel) { queue.cancel(item) }.disabled(item.state.terminal)
                        if item.state == .failed || item.state == .canceled {
                            Button("Retry Download") { queue.retry(item) }
                        }
                        Divider()
                        Button("Pause All Downloads") { queue.pauseAll() }.disabled(!queue.hasWork)
                        Button("Resume All Downloads") { queue.resumeAll() }.disabled(!queue.hasPausedItems)
                        Divider()
                        Button("Show in Finder") { reveal(queue.location(for: item)) }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            Button(action: previewPlaylist) {
                Label("Refresh Playlist", systemImage: "arrow.clockwise")
            }
            .disabled(!canPreview)
            .help("Reload the playlist or video")

            Button(action: startDownload) {
                Label("Add Preview to Queue", systemImage: "text.badge.plus")
            }
            .disabled(!canDownload)
            .help("Add the previewed items to the queue with the current format and folder")
        }
    }

    private var canPreview: Bool {
        !worker.busy && inputLinks.count == 1
    }

    private var inputLinks: [String] { playlistURL.split(whereSeparator: \.isWhitespace).map(String.init) }

    private var canDownload: Bool {
        !worker.busy && destination != nil && !worker.tracks.isEmpty
            && worker.previewedURL == playlistURL.trimmingCharacters(in: .whitespacesAndNewlines)
            && (!downloadVideo || isYouTubeURL(worker.previewedURL ?? ""))
    }

    private func previewPlaylist() {
        guard canPreview else { return }
        let url = playlistURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if isYouTubeURL(url) && !downloadVideo {
            youtubeURLIsPlaylist = isYouTubePlaylistURL(url)
            showYouTubeThumbnailPrompt = true
        } else {
            youtubeArtwork = .video
            worker.preview(url: url)
        }
    }

    private func previewSelectedURL() {
        guard canPreview else { return }
        worker.preview(url: playlistURL.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func isYouTubeURL(_ value: String) -> Bool {
        guard let host = URLComponents(string: value)?.host?.lowercased() else {
            return false
        }
        return [
            "youtu.be", "youtube.com", "www.youtube.com",
            "m.youtube.com", "music.youtube.com",
        ].contains(host)
    }

    private func isYouTubePlaylistURL(_ value: String) -> Bool {
        guard let components = URLComponents(string: value) else { return false }
        return components.path == "/playlist"
            || components.queryItems?.contains(where: { $0.name == "list" && !($0.value ?? "").isEmpty }) == true
    }

    private func startDownload() {
        guard canDownload, let settings = queueSettings, let metadata = worker.playlist else { return }
        queue.enqueuePreview(url: playlistURL.trimmingCharacters(in: .whitespacesAndNewlines), metadata: metadata,
            tracks: worker.tracks, settings: settings, manualURLs: worker.manualURLs)
    }

    private var queueSettings: DownloadSettings? {
        guard let destination else { return nil }
        return DownloadSettings(destination: destination, preset: selectedOutputPreset,
            createPlaylist: createAppleMusicPlaylist && !downloadVideo, youtubeArtwork: youtubeArtwork.rawValue)
    }

    private func enqueueLink() {
        guard let settings = queueSettings else { return }
        let links = inputLinks
        for (index, link) in links.enumerated() {
            if !queue.enqueue(url: link, settings: settings) {
                playlistURL = links[index...].joined(separator: " ")
                return
            }
        }
        playlistURL = ""
    }

    private func retryTrack(_ track: Track) {
        guard let destination else { return }
        let url = worker.manualURL(for: track.id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        worker.retryTrack(
            track.id,
            url: url,
            destination: destination,
            preset: selectedOutputPreset
        )
    }

    private var selectedOutputPreset: String {
        guard downloadVideo else { return preset.rawValue }
        if videoCodec == .hevc && videoPreset != .mkvBest {
            return videoPreset == .mp4_720 ? "video-mp4-hevc-720" : "video-mp4-hevc-1080"
        }
        return videoPreset.rawValue
    }

    private func showInFinder(_ track: Track) {
        if let item = queue.items.last(where: { $0.track.id == track.id && $0.sourceURL == worker.previewedURL }) {
            reveal(queue.location(for: item))
            return
        }
        reveal(worker.location(for: track.id) ?? destination)
    }

    private func reveal(_ location: URL?) {
        guard let location else { return }
        if (try? location.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            NSWorkspace.shared.open(location)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([location])
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose where to save these tracks"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { destination = panel.url }
    }
}

private struct TrackRow: View {
    let track: Track
    let status: String?
    let progress: TransferProgress?
    let paused: Bool
    @Binding var manualURL: String
    let canRetry: Bool
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("\(track.position ?? 0)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)
            VStack(alignment: .leading, spacing: 5) {
                Text(track.name).lineLimit(1)
                Text(track.artists.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let progress {
                    TransferProgressView(progress: progress, paused: paused)
                }
                if status?.hasPrefix("Failed") == true {
                    HStack {
                        TextField("Direct YouTube URL", text: $manualURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .accessibilityLabel("Manual YouTube match for \(track.name)")
                        Button("Re-download", action: retry)
                            .disabled(
                                !canRetry
                                    || manualURL.trimmingCharacters(
                                        in: .whitespacesAndNewlines
                                    ).isEmpty
                            )
                    }
                }
            }
            Spacer()
            Text(durationText).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Label(status ?? "Ready", systemImage: statusSymbol)
                .font(.caption)
                .foregroundStyle(statusColor)
                .frame(minWidth: 90, alignment: .leading)
        }
        .padding(.vertical, 3)
    }

    private var durationText: String {
        String(format: "%d:%02d", track.duration / 60, track.duration % 60)
    }

    private var statusSymbol: String {
        guard let status else { return "circle" }
        if status == "Downloading" { return "arrow.down.circle" }
        if status == "Paused" { return "pause.circle" }
        if status == "Saved" { return "checkmark.circle.fill" }
        if status.hasPrefix("Failed") { return "exclamationmark.triangle.fill" }
        return "circle"
    }

    private var statusColor: Color {
        guard let status else { return .secondary }
        if status == "Saved" { return .green }
        if status.hasPrefix("Failed") { return .red }
        return .secondary
    }
}

private struct TransferProgressView: View {
    let progress: TransferProgress
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(paused ? "Paused · \(progress.stage)" : progress.stage)
                Spacer()
                if let fraction = progress.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
            }
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .accessibilityLabel(progress.stage)
            } else if !paused {
                ProgressView().progressViewStyle(.linear)
                    .accessibilityLabel(progress.stage)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(details(at: context.date))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .frame(maxWidth: 480)
        .padding(.top, 3)
    }

    private func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }

    private func time(_ seconds: Double) -> String {
        let seconds = Int(min(seconds, 31_536_000))
        if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }

    private func details(at date: Date) -> String {
        if paused { return "Paused or waiting for a download slot; right-click for resume options" }
        let elapsed = max(0, date.timeIntervalSince(progress.updatedAt))
        var parts: [String] = []
        if let downloaded = progress.downloadedBytes {
            let total = progress.totalBytes.map { " of about \(bytes($0))" } ?? ""
            parts.append("\(bytes(downloaded))\(total)")
        }
        if elapsed < 10 {
            if let speed = progress.speed, speed > 0 { parts.append("\(bytes(speed))/s") }
            if let eta = progress.eta { parts.append("About \(time(eta)) remaining") }
        }
        if elapsed >= 30 && progress.stage.hasPrefix("Downloading") {
            parts.append("No update for \(time(elapsed)); source may be slow or retrying")
        } else if parts.isEmpty {
            parts.append("\(time(elapsed)) elapsed")
        }
        return parts.joined(separator: " · ")
    }
}
