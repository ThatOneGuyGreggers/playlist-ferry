import Foundation
import Combine

struct DownloadSettings {
    let destination: URL
    let preset: String
    let createPlaylist: Bool
    let youtubeArtwork: String
    var isVideo: Bool { preset.hasPrefix("video-") }
    var displayName: String {
        switch preset {
        case "video-mp4-720": return "MP4 · 720p · H.264"
        case "video-mp4-1080": return "MP4 · 1080p · H.264"
        case "video-mp4-hevc-720": return "MP4 · 720p · H.265"
        case "video-mp4-hevc-1080": return "MP4 · 1080p · H.265"
        case "video-mkv-best": return "MKV · Best available"
        case "apple-high-quality": return "Audio · AAC 256 kbps"
        case "ipod-legacy-mp3": return "Audio · MP3 128 kbps"
        case "ipod-legacy-aac": return "Audio · Legacy AAC 128 kbps"
        default: return "Audio · AAC 128 kbps"
        }
    }
}

enum DownloadState {
    case queued, active, paused, saved, failed, canceled
    var terminal: Bool { self == .saved || self == .failed || self == .canceled }
}

@MainActor
final class QueuedDownload: Identifiable {
    let id = UUID()
    let sourceID: UUID
    let sourceURL: String
    let sourceName: String
    let track: Track
    let settings: DownloadSettings
    let worker: WorkerManager
    var state = DownloadState.queued
    var manualURL = ""

    init(source: QueuedSource, track: Track, worker: WorkerManager) {
        sourceID = source.id
        sourceURL = source.url
        sourceName = source.metadata?.name ?? source.url
        settings = source.settings
        self.track = track
        self.worker = worker
    }

    var progress: TransferProgress? { worker.transferProgress[track.id] }
    var held: Bool { state == .paused || worker.isPaused }
    var status: String {
        switch state {
        case .queued: return worker.busy ? "Queued to resume" : "Queued"
        case .active: return "Downloading"
        case .paused: return "Paused"
        case .saved: return "Saved"
        case .canceled: return "Canceled"
        case .failed:
            if let status = worker.statuses[track.id], status.hasPrefix("Failed") { return status }
            return "Failed: \(worker.message ?? "Download did not finish")"
        }
    }

    // A paused process retains its files. Serialize jobs that could write the
    // same output so another link cannot overwrite those partial files.
    var outputKey: String {
        let destination = settings.destination.resolvingSymlinksInPath().path
        if settings.isVideo { return "\(destination)|\(settings.preset)|\(track.id)" }
        let name = (track.artists.joined(separator: ", ") + " - " + track.name)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").lowercased()
        return "\(destination)|\(settings.preset.contains("mp3") ? "mp3" : "m4a")|\(name)"
    }
}

@MainActor
final class QueuedSource: Identifiable {
    let id = UUID()
    let url: String
    let settings: DownloadSettings
    let loader: WorkerManager
    var metadata: PlaylistMetadata?
    var loading = true
    var started = false
    var error: String?
    var finalized = false
    var canceled = false
    var playlistURL: URL?
    var artworkURL: URL?
    var artworkTask: Task<Void, Never>?
    var saved: [UUID: (Track, URL)] = [:]

    init(url: String, settings: DownloadSettings, loader: WorkerManager) {
        self.url = url
        self.settings = settings
        self.loader = loader
    }
}

@MainActor
final class DownloadQueue: ObservableObject {
    @Published private(set) var items: [QueuedDownload] = []
    @Published private(set) var sources: [QueuedSource] = []
    @Published private(set) var isPaused = false
    @Published private(set) var message: String?
    @Published private(set) var concurrency = 3
    private let makeWorker: @MainActor () -> WorkerManager
    private var subscriptions: [UUID: AnyCancellable] = [:]
    private var pumping = false

    init(makeWorker: (@MainActor () -> WorkerManager)? = nil) {
        self.makeWorker = makeWorker ?? { WorkerManager() }
    }

    var hasWork: Bool { sources.contains { $0.loading || $0.artworkTask != nil } || items.contains { !$0.state.terminal } }
    var hasPausedItems: Bool { isPaused || items.contains { $0.state == .paused } }
    var capacityNotice: String? {
        let live = items.filter { $0.worker.busy }.count
        return live >= 16 && items.contains { $0.state == .queued && !$0.worker.busy }
            ? "Resume or cancel paused items to free worker capacity (16 live workers maximum)." : nil
    }

    func setConcurrency(_ value: Int) {
        concurrency = min(8, max(1, value))
        pump()
    }

    @discardableResult
    func enqueue(url: String, settings: DownloadSettings) -> Bool {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validate(url, settings: settings) else { return false }
        guard sources.count < 100 else { message = "Clear finished links before adding more than 100 sources."; return false }
        message = nil
        let source = QueuedSource(url: url, settings: settings, loader: makeWorker())
        sources.append(source)
        observe(source.loader, id: source.id)
        pump()
        return true
    }

    func enqueuePreview(url: String, metadata: PlaylistMetadata, tracks: [Track], settings: DownloadSettings,
                        manualURLs: [String: String]) {
        guard validate(url, settings: settings) else { return }
        guard sources.count < 100, items.count + tracks.count <= 10_000 else {
            message = "Clear finished items before adding more to the queue."
            return
        }
        message = nil
        let source = QueuedSource(url: url, settings: settings, loader: makeWorker())
        source.metadata = metadata
        source.loading = false
        sources.append(source)
        append(tracks, to: source, manualURLs: manualURLs)
        pump()
    }

    private func validate(_ url: String, settings: DownloadSettings) -> Bool {
        guard url.count <= 2048, let parts = URLComponents(string: url), parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host?.lowercased(),
              ["open.spotify.com", "youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host) else {
            message = "Enter a public HTTPS Spotify playlist or YouTube link."
            return false
        }
        if settings.isVideo && host == "open.spotify.com" {
            message = "Video downloads require a YouTube link. Choose an audio preset for Spotify."
            return false
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: settings.destination.path, isDirectory: &directory), directory.boolValue else {
            message = "Choose an available destination folder before queuing this link."
            return false
        }
        return true
    }

    private func observe(_ worker: WorkerManager, id: UUID) {
        subscriptions[id] = worker.objectWillChange.sink { [weak self] _ in
            // @Published notifies before assignment. Schedule after the worker
            // finishes applying the event before checking completion/slots.
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    private func append(_ tracks: [Track], to source: QueuedSource, manualURLs: [String: String] = [:]) {
        guard items.count + tracks.count <= 10_000 else {
            source.error = "This link would exceed the 10,000-item queue limit."
            return
        }
        for track in tracks {
            let item = QueuedDownload(source: source, track: track, worker: makeWorker())
            item.manualURL = manualURLs[track.id] ?? ""
            if isPaused { item.state = .paused }
            observe(item.worker, id: item.id)
            items.append(item)
        }
    }

    private func refresh() {
        for source in sources where source.loading && source.started && !source.loader.busy {
            source.loading = false
            if let metadata = source.loader.playlist {
                source.metadata = metadata
                append(source.loader.tracks, to: source)
            } else {
                source.error = source.loader.message ?? "Could not load this link."
            }
        }
        for item in items where item.state == .active && !item.worker.busy {
            if item.worker.statuses[item.track.id] == "Saved", let path = item.worker.filePaths[item.track.id] {
                item.state = .saved
                sources.first { $0.id == item.sourceID }?.saved[item.id] = (item.track, path)
            } else {
                item.state = .failed
            }
        }
        objectWillChange.send()
        pump()
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        if !isPaused {
            if !sources.contains(where: { $0.loading && $0.started }),
               let source = sources.first(where: { $0.loading && !$0.started }) {
                source.started = true
                source.loader.preview(url: source.url)
                if !source.loader.busy {
                    source.loading = false
                    source.error = source.loader.message ?? "Could not load this link."
                }
            }
            while items.filter({ $0.state == .active }).count < concurrency {
                let live = items.filter { $0.worker.busy }.count
                guard let item = items.first(where: { candidate in
                    candidate.state == .queued && (candidate.worker.busy || live < 16) && !items.contains(where: {
                        $0.id != candidate.id && $0.worker.busy && $0.outputKey == candidate.outputKey
                    })
                }) else { break }
                item.state = .active
                if item.worker.busy && item.worker.isPaused {
                    item.worker.resumeDownloads()
                    if item.worker.isPaused { item.state = .paused; message = item.worker.message }
                } else {
                    item.worker.downloadItem(track: item.track, sourceURL: item.sourceURL,
                        destination: item.settings.destination, preset: item.settings.preset,
                        youtubeArtwork: item.settings.youtubeArtwork, manualURL: item.manualURL)
                    if !item.worker.busy { item.state = .failed }
                }
            }
        }
        finalizeSources()
        objectWillChange.send()
    }

    func pause(_ item: QueuedDownload) {
        guard item.state == .queued || item.state == .active else { return }
        if item.worker.busy && !item.worker.isPaused {
            item.worker.pauseDownloads()
            guard item.worker.isPaused else { message = item.worker.message; return }
        }
        item.state = .paused
        pump()
    }

    func resume(_ item: QueuedDownload) {
        guard item.state == .paused else { return }
        isPaused = false
        item.state = .queued
        pump()
    }

    func pauseAll() {
        isPaused = true
        for item in items where item.state == .active || item.state == .queued {
            if item.worker.busy && !item.worker.isPaused { item.worker.pauseDownloads() }
            if !item.worker.busy || item.worker.isPaused { item.state = .paused }
        }
        objectWillChange.send()
    }

    func resumeAll() {
        isPaused = false
        for item in items where item.state == .paused { item.state = .queued }
        pump()
    }

    func cancel(_ item: QueuedDownload) {
        guard !item.state.terminal else { return }
        item.state = .canceled
        item.worker.cancel()
        pump()
    }

    func cancelAll() {
        for source in sources {
            source.canceled = true
            source.artworkTask?.cancel()
            if source.loading { source.loading = false; source.error = "Canceled"; source.loader.cancel() }
        }
        for item in items where !item.state.terminal {
            item.state = .canceled
            item.worker.cancel()
        }
        isPaused = false
        objectWillChange.send()
    }

    func retry(_ item: QueuedDownload, manualURL: String? = nil) {
        guard item.state == .failed || item.state == .canceled else { return }
        if let manualURL { item.manualURL = manualURL.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let source = sources.first(where: { $0.id == item.sourceID }) {
            source.canceled = false
            source.finalized = false
            source.error = nil
        }
        item.state = isPaused ? .paused : .queued
        pump()
    }

    func setManualURL(_ value: String, for item: QueuedDownload) {
        item.manualURL = value
        objectWillChange.send()
    }

    func location(for item: QueuedDownload) -> URL? {
        item.worker.location(for: item.track.id) ?? item.settings.destination
    }

    func clearFinished() {
        for item in items where item.state == .saved || item.state == .canceled { subscriptions[item.id] = nil }
        items.removeAll { $0.state == .saved || $0.state == .canceled }
        let retained = Set(items.map(\.sourceID))
        for source in sources where !source.loading && source.artworkTask == nil && !retained.contains(source.id) { subscriptions[source.id] = nil }
        sources.removeAll { !$0.loading && $0.artworkTask == nil && !retained.contains($0.id) }
    }

    private func filename(_ name: String) -> String {
        let clean = name.map { "/:\n\r\0".contains($0) ? "-" : String($0) }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result = String((clean.isEmpty ? "Playlist Ferry" : clean).prefix(100))
        while result.utf8.count > 180 { result.removeLast() }
        return result
    }

    private func unusedURL(_ source: QueuedSource, extension suffix: String) -> URL {
        let stem = filename(source.metadata?.name ?? "Playlist Ferry")
        var url = source.settings.destination.appendingPathComponent("\(stem).\(suffix)")
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = source.settings.destination.appendingPathComponent("\(stem) \(number).\(suffix)")
            number += 1
        }
        return url
    }

    private func finalizeSources() {
        let grouped = Dictionary(grouping: items, by: \.sourceID)
        for source in sources where !source.loading && !source.finalized && !source.canceled {
            let members = grouped[source.id] ?? []
            guard !members.isEmpty, members.allSatisfy({ $0.state.terminal }) else { continue }
            source.finalized = true
            guard !source.settings.isVideo, !source.saved.isEmpty else { continue }
            if source.settings.createPlaylist {
                do {
                    let output = source.playlistURL ?? unusedURL(source, extension: "m3u8")
                    let records = source.saved.values.sorted { ($0.0.position ?? 0) < ($1.0.position ?? 0) }
                    var lines = ["#EXTM3U"]
                    for (track, path) in records where FileManager.default.fileExists(atPath: path.path) {
                        let label = "\(track.artists.joined(separator: ", ")) - \(track.name)".replacingOccurrences(of: "\n", with: " ")
                        lines += ["#PLAYLIST-FERRY-POSITION:\(track.position ?? 0)",
                                  "#EXTINF:\(max(0, track.duration)),\(label)", path.path.replacingOccurrences(of: "\n", with: " ")]
                    }
                    try (lines.joined(separator: "\n") + "\n").write(to: output, atomically: true, encoding: .utf8)
                    source.playlistURL = output
                } catch { source.error = "Playlist export failed: \(error.localizedDescription)" }
            }
            let host = URL(string: source.url)?.host?.lowercased() ?? ""
            let youtube = host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
            if source.settings.youtubeArtwork == "both", youtube,
               source.artworkURL == nil, source.artworkTask == nil, let cover = source.metadata?.cover_url,
               let url = URL(string: cover), url.scheme == "https" {
                source.artworkTask = Task { [weak self, weak source] in
                    defer { source?.artworkTask = nil; self?.objectWillChange.send() }
                    do {
                        let request = URLRequest(url: url, timeoutInterval: 20)
                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                        var data = Data()
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            guard data.count < 5_242_880 else { throw URLError(.dataLengthExceedsMaximum) }
                            data.append(byte)
                        }
                        guard data.starts(with: [0xff, 0xd8, 0xff]) else { throw URLError(.cannotDecodeContentData) }
                        guard let self, let source else { return }
                        let output = self.unusedURL(source, extension: "jpg")
                        try data.write(to: output, options: .atomic)
                        source.artworkURL = output
                        self.objectWillChange.send()
                    } catch {
                        if !Task.isCancelled { source?.error = "Playlist artwork failed: \(error.localizedDescription)"; self?.objectWillChange.send() }
                    }
                }
            }
        }
    }
}
