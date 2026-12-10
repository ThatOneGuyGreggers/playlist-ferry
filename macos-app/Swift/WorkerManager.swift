import Foundation
import Combine
import Darwin

struct Track: Decodable, Identifiable {
    let id: String
    let name: String
    let artists: [String]
    let duration: Int
    let position: Int?
    let download_data: String?
}

struct PlaylistMetadata: Decodable {
    let name: String
    let author_name: String
    let cover_url: String?
}

struct TransferProgress {
    let stage: String
    let fraction: Double?
    let downloadedBytes: Double?
    let totalBytes: Double?
    let speed: Double?
    let eta: Double?
    let updatedAt = Date()

    init(stage: String = "Preparing download", fraction: Double? = nil,
         downloadedBytes: Double? = nil, totalBytes: Double? = nil,
         speed: Double? = nil, eta: Double? = nil) {
        func bounded(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
            return value
        }
        self.stage = String(stage.prefix(80))
        self.fraction = bounded(fraction).map { min($0, 1) }
        self.downloadedBytes = bounded(downloadedBytes)
        self.totalBytes = bounded(totalBytes)
        self.speed = bounded(speed)
        self.eta = bounded(eta)
    }
}

private struct WorkerEvent: Decodable {
    let event: String
    let message: String?
    let id: String?
    let playlist_path: String?
    let artwork_path: String?
    let failed: Int?
    let metadata: PlaylistMetadata?
    let songs: [Track]?
    let stage: String?
    let fraction: Double?
    let downloaded_bytes: Double?
    let total_bytes: Double?
    let speed: Double?
    let eta: Double?
    let path: String?
}

// Retain only a bounded diagnostic tail while continuously draining stderr.
private final class WorkerDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var tail = Data()

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        tail.append(data)
        if tail.count > 8_192 { tail = Data(tail.suffix(8_192)) }
    }

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: tail.suffix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class WorkerManager: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var isPaused = false
    @Published private(set) var playlist: PlaylistMetadata?
    @Published private(set) var previewedURL: String?
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var statuses: [String: String] = [:]
    @Published private(set) var transferProgress: [String: TransferProgress] = [:]
    @Published private(set) var manualURLs: [String: String] = [:]
    @Published private(set) var playlistPath: URL?
    @Published private(set) var message: String?
    @Published private(set) var filePaths: [String: URL] = [:]
    private var downloadDestination: URL?
    private var downloading = false

    var canPauseDownloads: Bool { busy && downloading }

    func location(for trackID: String) -> URL? {
        if let file = filePaths[trackID], FileManager.default.fileExists(atPath: file.path) { return file }
        if let downloadDestination, FileManager.default.fileExists(atPath: downloadDestination.path) { return downloadDestination }
        return nil
    }

    private var process: Process?
    private var deadline: DispatchWorkItem?
    private var retryingTrackID: String?
    private let testRuntime: (URL, URL)?
    private let downloadIdleTimeout: TimeInterval
    private var lastDownloadActivity: TimeInterval = 0

    init(python: URL? = nil, script: URL? = nil, downloadIdleTimeout: TimeInterval = 900) {
        self.downloadIdleTimeout = max(0.1, downloadIdleTimeout)
        if let python, let script { testRuntime = (python, script) }
        else { testRuntime = nil }
    }

    func preview(url: String) {
        guard !busy else { return }
        retryingTrackID = nil
        playlist = nil
        previewedURL = nil
        tracks = []
        statuses = [:]
        transferProgress = [:]
        manualURLs = [:]
        playlistPath = nil
        filePaths = [:]
        downloadDestination = nil
        start(["version": 1, "action": "preview", "url": url])
    }

    func download(
        url: String,
        destination: URL,
        preset: String,
        createPlaylist: Bool,
        concurrentDownloads: Int,
        youtubeArtwork: String = "video",
        manualURLs: [String: String]
    ) {
        guard !busy else { return }
        retryingTrackID = nil
        guard previewedURL == url else {
            message = "Preview this playlist or video before downloading."
            return
        }
        statuses = [:]
        transferProgress = [:]
        playlistPath = nil
        filePaths = [:]
        downloadDestination = destination
        start(["version": 1, "action": "download", "url": url,
               "destination": destination.path, "preset": preset,
               "create_playlist": createPlaylist,
               "concurrent_downloads": concurrentDownloads,
               "youtube_artwork": youtubeArtwork,
               "manual_urls": manualURLs.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                   .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }])
    }

    func manualURL(for trackID: String) -> String {
        manualURLs[trackID] ?? ""
    }

    func downloadItem(track: Track, sourceURL: String, destination: URL, preset: String,
                      youtubeArtwork: String, manualURL: String = "") {
        guard !busy else { return }
        guard let data = track.download_data else {
            message = "Preview this item again before downloading."
            return
        }
        tracks = [track]
        previewedURL = sourceURL
        downloadDestination = destination
        statuses = [track.id: "Downloading"]
        transferProgress = [track.id: TransferProgress()]
        filePaths = [:]
        start(["version": 1, "action": "download_item", "url": sourceURL,
               "track_id": track.id, "download_data": data, "destination": destination.path,
               "preset": preset, "youtube_artwork": youtubeArtwork,
               "manual_url": manualURL.trimmingCharacters(in: .whitespacesAndNewlines)])
    }

    func setManualURL(_ url: String, for trackID: String) {
        manualURLs[trackID] = url
    }

    func retryTrack(
        _ trackID: String,
        url: String,
        destination: URL,
        preset: String
    ) {
        guard !busy else { return }
        guard let sourceURL = previewedURL else {
            message = "Preview this playlist before retrying a track."
            return
        }
        statuses[trackID] = "Downloading"
        downloadDestination = destination
        transferProgress[trackID] = TransferProgress()
        retryingTrackID = trackID
        var request: [String: Any] = [
            "version": 1,
            "action": "retry_track",
            "url": sourceURL,
            "track_id": trackID,
            "manual_url": url.trimmingCharacters(in: .whitespacesAndNewlines),
            "destination": destination.path,
            "preset": preset,
        ]
        if let playlistPath { request["playlist_path"] = playlistPath.path }
        start(request)
    }

    func cancel() {
        deadline?.cancel()
        if let task = process { Self.stop(task) }
        process = nil
        busy = false
        isPaused = false
        downloading = false
        finishActiveTracks("Canceled")
        if let trackID = retryingTrackID { statuses[trackID] = "Failed: Canceled" }
        retryingTrackID = nil
        message = "Canceled."
    }

    func pauseDownloads() {
        guard canPauseDownloads, !isPaused, let task = process, task.isRunning else { return }
        let pid = task.processIdentifier
        guard kill(-pid, SIGSTOP) == 0 || kill(pid, SIGSTOP) == 0 else {
            message = "Could not pause this download."
            return
        }
        deadline?.cancel()
        isPaused = true
    }

    func resumeDownloads() {
        guard canPauseDownloads, isPaused, let task = process, task.isRunning else { return }
        let pid = task.processIdentifier
        guard kill(-pid, SIGCONT) == 0 || kill(pid, SIGCONT) == 0 else {
            message = "Could not resume this download."
            return
        }
        isPaused = false
        for (id, progress) in transferProgress {
            transferProgress[id] = TransferProgress(
                stage: progress.stage, fraction: progress.fraction,
                downloadedBytes: progress.downloadedBytes, totalBytes: progress.totalBytes
            )
        }
        lastDownloadActivity = ProcessInfo.processInfo.systemUptime
        monitorDownload(task)
    }

    private func finishActiveTracks(_ reason: String) {
        for id in Array(transferProgress.keys) {
            if statuses[id] == "Downloading" { statuses[id] = "Failed: \(reason)" }
        }
        transferProgress = [:]
    }

    private func monitorDownload(_ task: Process) {
        let check = DispatchWorkItem { [weak self, weak task] in
            guard let self, let task, self.process === task, !self.isPaused else { return }
            if ProcessInfo.processInfo.systemUptime - self.lastDownloadActivity >= self.downloadIdleTimeout {
                Self.stop(task)
                self.message = "The download stopped reporting progress. Check your connection and retry; partial files can resume."
            } else {
                self.monitorDownload(task)
            }
        }
        deadline = check
        DispatchQueue.main.asyncAfter(deadline: .now() + min(15, downloadIdleTimeout / 2), execute: check)
    }

    nonisolated private static func stop(_ task: Process) {
        guard task.isRunning else { return }
        let pid = task.processIdentifier
        // A suspended worker must continue before it can handle termination.
        if kill(-pid, SIGCONT) != 0 { _ = kill(pid, SIGCONT) }
        // The Python worker creates its own group; handle the startup race too.
        if kill(-pid, SIGTERM) != 0 { task.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if task.isRunning {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
            }
        }
    }

    private func start(_ request: [String: Any]) {
        guard !busy else { return }
        message = nil
        do {
            if let (python, script) = testRuntime {
                try launch(request, python: python, script: script, bundled: false)
                return
            }
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let resources = Bundle.main.resourceURL
            let bundledScript = resources?.appendingPathComponent("worker.py")
            let isBundled = bundledScript.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let script = isBundled ? bundledScript! : root.appendingPathComponent("macos-app/worker/worker.py")
            let bundledPython = resources?.appendingPathComponent("python/bin/python3")
            let developmentPython = root.appendingPathComponent("macos-app/.venv/bin/python")
            let testPython = resources?.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".venv/bin/python")
            let isTestBundle = Bundle.main.bundleIdentifier?.hasSuffix(".test") == true
            let candidates = (isBundled && !isTestBundle
                ? [bundledPython]
                : [bundledPython, testPython, developmentPython]
            ).compactMap { $0 }
            guard FileManager.default.fileExists(atPath: script.path),
                  let python = candidates.first(where: {
                      FileManager.default.isExecutableFile(atPath: $0.path)
                  }) else {
                message = "The app runtime is missing. Reinstall Playlist Ferry or set up the development environment."
                finishActiveTracks("Could not start download")
                return
            }
            try launch(request, python: python, script: script, bundled: isBundled && !isTestBundle)
        } catch {
            message = "Could not start the worker: \(error.localizedDescription)"
            process = nil
            busy = false
            finishActiveTracks("Could not start download")
        }
    }

    private func launch(_ request: [String: Any], python: URL, script: URL, bundled: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject: request)
        guard data.count <= 16_384 else {
            message = "The playlist request is too large."
            return
        }
        let input = Pipe(), output = Pipe(), errors = Pipe()
        let task = Process()
        let diagnostics = WorkerDiagnostics()
        // Foundation's Process can reject a valid virtual-environment Python
        // symlink. env performs the normal executable handoff while retaining
        // the venv path, so Python still discovers pyvenv.cfg and site-packages.
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = [python.path, "-I", "-B", script.path]
        var environment = ProcessInfo.processInfo.environment
        for name in ["PYTHONPATH", "PYTHONHOME", "DYLD_LIBRARY_PATH", "DYLD_INSERT_LIBRARIES", "SPOTDL_SOURCE_ROOT", "SPOTDL_FFMPEG", "PLAYLIST_FERRY_BUNDLED", "PLAYLIST_FERRY_NODE"] {
            environment.removeValue(forKey: name)
        }
        if bundled {
            environment["PLAYLIST_FERRY_BUNDLED"] = "1"
            environment["PATH"] = script.deletingLastPathComponent().appendingPathComponent("tools").path + ":/usr/bin:/bin"
        } else {
            let toolDirectories = [
                script.deletingLastPathComponent().appendingPathComponent("tools"),
                URL(fileURLWithPath: "/usr/local/bin"),
                URL(fileURLWithPath: "/opt/homebrew/bin"),
            ]
            if let tools = toolDirectories.first(where: {
                FileManager.default.isExecutableFile(
                    atPath: $0.appendingPathComponent("ffmpeg").path
                ) && FileManager.default.isExecutableFile(
                    atPath: $0.appendingPathComponent("ffprobe").path
                )
            }) {
                environment["SPOTDL_FFMPEG"] = tools.appendingPathComponent("ffmpeg").path
                environment["PATH"] = tools.path + ":/usr/bin:/bin"
                let node = tools.appendingPathComponent("node")
                if FileManager.default.isExecutableFile(atPath: node.path) {
                    environment["PLAYLIST_FERRY_NODE"] = node.path
                }
            }
        }
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        task.environment = environment
        task.standardInput = input
        task.standardOutput = output
        task.standardError = errors
        // Children must not keep protocol pipes open after their worker exits.
        task.terminationHandler = { finished in
            _ = kill(-finished.processIdentifier, SIGKILL)
        }
        try task.run()
        process = task
        downloading = request["action"] as? String != "preview"
        isPaused = false
        busy = true
        DispatchQueue.global(qos: .utility).async {
            let handle = errors.fileHandleForReading
            defer { try? handle.close() }
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                diagnostics.append(chunk)
            }
        }
        do {
            try input.fileHandleForWriting.write(contentsOf: data + Data([0x0A]))
            try input.fileHandleForWriting.close()
        } catch {
            Self.stop(task)
            try? input.fileHandleForWriting.close()
            throw error
        }
        if request["action"] as? String == "preview" {
            let timeout = DispatchWorkItem { [weak self, weak task] in
                guard let task, self?.process === task else { return }
                Self.stop(task)
                self?.message = "The preview timed out. Check your connection and try a smaller playlist."
            }
            deadline = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
        } else {
            lastDownloadActivity = ProcessInfo.processInfo.systemUptime
            monitorDownload(task)
        }
        readEvents(
            output,
            task: task,
            diagnostics: diagnostics,
            expectsDownload: request["action"] as? String != "preview",
            requestURL: request["url"] as? String ?? ""
        )
    }

    private func readEvents(_ output: Pipe, task: Process, diagnostics: WorkerDiagnostics, expectsDownload: Bool, requestURL: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let handle = output.fileHandleForReading
            defer { try? handle.close() }
            var buffer = Data()
            var failure: String?
            var sawTerminal = false
            while failure == nil {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard line.count <= 4_194_304,
                          let event = try? JSONDecoder().decode(WorkerEvent.self, from: line) else {
                        failure = "The worker returned an invalid response."
                        break
                    }
                    sawTerminal = sawTerminal || (event.event == "error" || event.event == (expectsDownload ? "complete" : "playlist"))
                    DispatchQueue.main.async {
                        guard self?.process === task else { return }
                        if ["playlist", "track_started", "track_progress", "track_complete", "track_failed", "complete"].contains(event.event) {
                            self?.lastDownloadActivity = ProcessInfo.processInfo.systemUptime
                        }
                        self?.apply(event)
                        if event.event == "playlist" { self?.previewedURL = requestURL }
                    }
                }
                if buffer.count > 4_194_304 { failure = "The worker response exceeded the supported size." }
            }
            if failure != nil { Self.stop(task) }
            task.waitUntilExit()
            if !buffer.isEmpty && failure == nil { failure = "The worker returned an incomplete response." }
            let result = failure
            let completed = sawTerminal
            DispatchQueue.main.async {
                guard let self, self.process === task else { return }
                self.deadline?.cancel()
                self.deadline = nil
                if let result { self.message = result }
                else if (task.terminationStatus != 0 || !completed) && self.message == nil {
                    let detail = diagnostics.summary
                    self.message = detail.isEmpty ? "The worker stopped without completing the operation." : "Worker failed: \(detail)"
                }
                self.process = nil
                self.busy = false
                self.isPaused = false
                self.downloading = false
                self.finishActiveTracks(self.message ?? "Worker stopped")
            }
        }
    }

    private func apply(_ event: WorkerEvent) {
        if let id = event.id, let path = event.path, path.hasPrefix("/") {
            filePaths[id] = URL(fileURLWithPath: path)
        }
        switch event.event {
        case "playlist":
            playlist = event.metadata
            tracks = event.songs ?? []
            statuses = [:]
            transferProgress = [:]
        case "track_started":
            if let id = event.id {
                statuses[id] = "Downloading"
                transferProgress[id] = TransferProgress()
            }
        case "track_progress":
            if let id = event.id, statuses[id] == "Downloading" {
                transferProgress[id] = TransferProgress(
                    stage: event.stage ?? "Downloading", fraction: event.fraction,
                    downloadedBytes: event.downloaded_bytes, totalBytes: event.total_bytes,
                    speed: event.speed, eta: event.eta
                )
            }
        case "track_complete":
            if let id = event.id {
                statuses[id] = "Saved"
                transferProgress[id] = nil
            }
        case "track_failed":
            if let id = event.id {
                statuses[id] = "Failed: \(event.message ?? "Unknown error")"
                transferProgress[id] = nil
            }
        case "complete":
            retryingTrackID = nil
            if let path = event.playlist_path { playlistPath = URL(fileURLWithPath: path) }
            if event.playlist_path != nil && event.artwork_path != nil {
                message = "Finished with \(event.failed ?? 0) failed tracks. Apple Music playlist and YouTube playlist artwork created."
            } else if event.playlist_path != nil {
                message = "Finished with \(event.failed ?? 0) failed tracks. Apple Music playlist created."
            } else if event.artwork_path != nil {
                message = "Finished with \(event.failed ?? 0) failed tracks. YouTube playlist artwork saved."
            } else {
                message = "Finished with \(event.failed ?? 0) failed tracks."
            }
        case "error":
            if let trackID = retryingTrackID {
                statuses[trackID] = "Failed: \(event.message ?? "Unknown error")"
                retryingTrackID = nil
            }
            message = event.message ?? "The worker reported an error."
        default:
            message = "The worker sent an unknown event."
        }
    }
}
