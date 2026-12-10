import Foundation

@main
struct WorkerManagerTests {
    @MainActor
    static func main() async throws {
        let tests = WorkerManagerTests()
        try await tests.testMalformedProtocolStopsAndReportsFailure()
        try await tests.testMissingDownloadCompletionIsReported()
        try await tests.testCanceledJobCannotOverwriteNewPlaylist()
        try await tests.testWorkerExitStopsChildHoldingProtocolPipe()
        try await tests.testUnpreviewedPlaylistCannotDownload()
        try await tests.testSymlinkedPythonRuntimeLaunches()
        try await tests.testConcurrentProgressAndProcessing()
        try await tests.testCancelClearsProgress()
        try await tests.testActiveDownloadOutlivesIdleTimeout()
        try await tests.testSilentDownloadTimesOut()
        try await tests.testPauseResumeAndCancelProcessGroup()
        try await tests.testDownloadLocationsFollowPartialAndSavedFiles()
        print("All twelve native worker regression checks passed.")
    }

    private func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "WorkerRegression", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    @MainActor
    private func manager(_ source: String, idleTimeout: TimeInterval = 900) throws -> (WorkerManager, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("worker.py")
        try source.write(to: script, atomically: true, encoding: .utf8)
        return (WorkerManager(python: URL(fileURLWithPath: "/usr/bin/python3"), script: script, downloadIdleTimeout: idleTimeout), root)
    }

    @MainActor
    private func finish(_ worker: WorkerManager) async throws {
        for _ in 0..<200 {
            if !worker.busy { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        worker.cancel()
        try expect(false, "Worker did not stop within five seconds")
    }

    @MainActor
    func testPauseResumeAndCancelProcessGroup() async throws {
        let (worker, root) = try manager("""
        import json, sys, time, os
        from pathlib import Path
        if os.getpgrp() != os.getpid(): os.setsid()
        request = json.loads(sys.stdin.readline())
        print(json.dumps({'event':'playlist','songs':[]}), flush=True)
        if request['action'] == 'download':
            path = Path(request['destination']) / 'heartbeat'
            if os.fork() == 0:
                while True:
                    with path.open('ab') as stream: stream.write(b'x')
                    time.sleep(0.02)
            print(json.dumps({'event':'track_started','id':'a'}), flush=True)
            while True:
                print(json.dumps({'event':'track_progress','id':'a','stage':'Downloading','fraction':0.5}), flush=True)
                time.sleep(0.05)
        """, idleTimeout: 1.5)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        worker.download(url: "fixture", destination: root, preset: "video-mp4-720", createPlaylist: false, concurrentDownloads: 1, manualURLs: [:])
        let heartbeat = root.appendingPathComponent("heartbeat")
        for _ in 0..<200 {
            if worker.transferProgress["a"] != nil && FileManager.default.fileExists(atPath: heartbeat.path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        worker.pauseDownloads()
        try expect(worker.isPaused, "Pause did not suspend the job: \(worker.message ?? "no message")")
        try await Task.sleep(nanoseconds: 100_000_000)
        let count = try Data(contentsOf: heartbeat).count
        try await Task.sleep(nanoseconds: 1_700_000_000)
        try expect(try Data(contentsOf: heartbeat).count == count, "Pause left the worker's child running")
        try expect(worker.busy && worker.isPaused, "Paused job hit the inactivity timeout")
        worker.resumeDownloads()
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(!worker.isPaused && worker.busy, "Resume did not restart the job")
        try expect(try Data(contentsOf: heartbeat).count > count, "Resume did not restart the child")
        worker.pauseDownloads()
        worker.cancel()
        try await Task.sleep(nanoseconds: 150_000_000)
        let stoppedCount = try Data(contentsOf: heartbeat).count
        try await Task.sleep(nanoseconds: 150_000_000)
        try expect(try Data(contentsOf: heartbeat).count == stoppedCount, "Cancel left a paused child running")
        try expect(!worker.busy && !worker.isPaused, "Cancel retained the paused state")
    }

    @MainActor
    func testDownloadLocationsFollowPartialAndSavedFiles() async throws {
        let (worker, root) = try manager("""
        import json, sys, time
        from pathlib import Path
        request = json.loads(sys.stdin.readline())
        def emit(event, **data): print(json.dumps(dict(event=event, **data)), flush=True)
        emit('playlist', songs=[])
        if request['action'] == 'download':
            partial = Path(request['destination']) / 'video.mp4.part'
            saved = partial.with_suffix('')
            partial.write_bytes(b'video')
            emit('track_started', id='a')
            emit('track_progress', id='a', stage='Downloading', path=str(partial))
            time.sleep(0.5)
            partial.rename(saved)
            emit('track_complete', id='a', path=str(saved))
            emit('complete', failed=0)
        """)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        worker.download(url: "fixture", destination: root, preset: "video-mp4-720", createPlaylist: false, concurrentDownloads: 1, manualURLs: [:])
        for _ in 0..<200 {
            if worker.filePaths["a"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(worker.location(for: "a")?.lastPathComponent == "video.mp4.part", "Partial file was not revealed")
        try await finish(worker)
        try expect(worker.location(for: "a")?.lastPathComponent == "video.mp4", "Saved file was not retained")
        try FileManager.default.removeItem(at: root.appendingPathComponent("video.mp4"))
        try expect(worker.location(for: "a") == root, "Missing file did not fall back to the destination folder")
    }

    @MainActor
    func testActiveDownloadOutlivesIdleTimeout() async throws {
        let (worker, root) = try manager("""
        import json, sys, time
        request = json.loads(sys.stdin.readline())
        def emit(event, **data):
            print(json.dumps(dict(event=event, **data)), flush=True)
        emit('playlist', songs=[])
        if request['action'] == 'download':
            emit('track_started', id='a')
            for i in range(30):
                emit('track_progress', id='a', stage='Downloading video', fraction=i/30)
                time.sleep(0.1)
            emit('track_complete', id='a')
            emit('complete', failed=0)
        """, idleTimeout: 1.5)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        worker.download(url: "fixture", destination: root, preset: "video-mp4-720", createPlaylist: false, concurrentDownloads: 1, manualURLs: [:])
        try await finish(worker)
        try expect(worker.statuses["a"] == "Saved", "Active download hit a total-duration timeout: \(worker.message ?? "")")
    }

    @MainActor
    func testSilentDownloadTimesOut() async throws {
        let (worker, root) = try manager("""
        import json, sys, time
        request = json.loads(sys.stdin.readline())
        print(json.dumps({'event':'playlist','songs':[]}), flush=True)
        if request['action'] == 'download':
            print(json.dumps({'event':'track_started','id':'a'}), flush=True)
            time.sleep(30)
        """, idleTimeout: 0.5)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        worker.download(url: "fixture", destination: root, preset: "video-mp4-720", createPlaylist: false, concurrentDownloads: 1, manualURLs: [:])
        try await finish(worker)
        try expect(worker.message?.contains("stopped reporting progress") == true, "Silent download was not timed out")
        try expect(worker.transferProgress.isEmpty, "Timed-out download retained progress")
        try expect(worker.statuses["a"]?.hasPrefix("Failed") == true, "Timed-out row still says downloading")
    }

    @MainActor
    func testConcurrentProgressAndProcessing() async throws {
        let source = """
        import json, time
        def emit(event, **data):
            print(json.dumps(dict(event=event, **data)), flush=True)
        emit('playlist', songs=[])
        for track in ['a', 'b']:
            emit('track_started', id=track)
        emit('track_progress', id='a', stage='Downloading video', fraction=0.5, speed=2048, eta=30)
        emit('track_progress', id='b', stage='Downloading audio', fraction=0.25)
        time.sleep(0.5)
        emit('track_progress', id='a', stage='Merging video and audio')
        emit('track_complete', id='b')
        time.sleep(0.5)
        emit('track_complete', id='a')
        emit('complete', failed=0)
        """
        let (worker, root) = try manager(source)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        // The fixture supplies download events after preview to exercise decoding.
        worker.preview(url: "fixture")
        for _ in 0..<200 {
            if worker.transferProgress["b"]?.fraction == 0.25 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(worker.transferProgress["a"]?.fraction == 0.5, "Video percentage missing")
        try expect(worker.transferProgress["a"]?.speed == 2048, "Transfer speed missing")
        try expect(worker.transferProgress["b"]?.fraction == 0.25, "Concurrent progress crossed tracks")
        for _ in 0..<200 {
            if worker.transferProgress["a"]?.stage == "Merging video and audio" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(worker.transferProgress["a"]?.stage == "Merging video and audio", "Processing stage missing")
        try expect(worker.transferProgress["a"]?.fraction == nil, "Processing retained stale percentage")
        try await finish(worker)
        try expect(worker.transferProgress.isEmpty, "Finished tracks retained progress")
        try expect(worker.statuses["a"] == "Saved" && worker.statuses["b"] == "Saved", "Completion status missing")
        try expect(worker.message?.contains("unknown event") != true, "Progress event was rejected")
    }

    @MainActor
    func testCancelClearsProgress() async throws {
        let (worker, root) = try manager("""
        import json, time
        print(json.dumps({'event':'playlist','songs':[]}), flush=True)
        print(json.dumps({'event':'track_started','id':'a'}), flush=True)
        print(json.dumps({'event':'track_progress','id':'a','stage':'Downloading','fraction':0.5}), flush=True)
        time.sleep(30)
        """)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        for _ in 0..<200 {
            if worker.transferProgress["a"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(worker.transferProgress["a"] != nil, "Fixture did not start")
        worker.cancel()
        try expect(worker.transferProgress.isEmpty, "Canceled progress remained visible")
        try expect(worker.statuses["a"] == "Failed: Canceled", "Canceled track still says downloading")
    }

    @MainActor
    func testMalformedProtocolStopsAndReportsFailure() async throws {
        let (worker, root) = try manager("print('not json', flush=True)\n")
        defer { try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        try expect(worker.message?.contains("invalid response") == true, "Malformed output was not reported")
    }

    @MainActor
    func testMissingDownloadCompletionIsReported() async throws {
        let (worker, root) = try manager("print('{\"event\":\"playlist\",\"songs\":[]}', flush=True)\n")
        defer { try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        worker.download(url: "fixture", destination: root, preset: "apple-universal", createPlaylist: true, concurrentDownloads: 3, manualURLs: [:])
        try await finish(worker)
        try expect(worker.message?.contains("without completing") == true, "Missing completion was not reported")
    }

    @MainActor
    func testCanceledJobCannotOverwriteNewPlaylist() async throws {
        let source = """
        import json, sys, time, signal, os
        if os.getpgrp() != os.getpid():
            os.setsid()
        signal.signal(signal.SIGTERM, lambda *args: None)
        request = json.loads(sys.stdin.readline())
        if request['url'] == 'old':
            time.sleep(0.3)
        print(json.dumps({'event':'playlist','metadata':{'name':request['url'],'author_name':'fixture'},'songs':[]}), flush=True)
        """
        let (worker, root) = try manager(source)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "old")
        try await Task.sleep(nanoseconds: 100_000_000)
        worker.cancel()
        worker.preview(url: "new")
        try await finish(worker)
        try await Task.sleep(nanoseconds: 500_000_000)
        try expect(worker.playlist?.name == "new", "Canceled job replaced the new playlist: name=\(worker.playlist?.name ?? "nil") message=\(worker.message ?? "nil")")
        try expect(!worker.busy, "Worker remained busy")
    }
    @MainActor
    func testWorkerExitStopsChildHoldingProtocolPipe() async throws {
        let source = """
        import os, time, json, signal
        if os.fork() == 0:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(30)
            os._exit(0)
        print(json.dumps({'event':'playlist','songs':[]}), flush=True)
        """
        let (worker, root) = try manager(source)
        defer { worker.cancel(); try? FileManager.default.removeItem(at: root) }
        worker.preview(url: "fixture")
        try await finish(worker)
        try expect(!worker.busy, "Child process kept the worker busy")
    }

    @MainActor
    func testUnpreviewedPlaylistCannotDownload() async throws {
        let (worker, root) = try manager("print('should not start', flush=True)\n")
        defer { try? FileManager.default.removeItem(at: root) }
        worker.download(url: "different", destination: root, preset: "apple-universal", createPlaylist: true, concurrentDownloads: 3, manualURLs: [:])
        try expect(!worker.busy, "Unpreviewed playlist started a worker")
        try expect(worker.message?.contains("Preview") == true, "Missing preview instruction")
    }

    @MainActor
    func testSymlinkedPythonRuntimeLaunches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let python = root.appendingPathComponent("python")
        try FileManager.default.createSymbolicLink(
            at: python, withDestinationURL: URL(fileURLWithPath: "/usr/local/bin/python3")
        )
        let script = root.appendingPathComponent("worker.py")
        try "print('{\"event\":\"playlist\",\"metadata\":{\"name\":\"symlink\",\"author_name\":\"fixture\"},\"songs\":[]}', flush=True)\n"
            .write(to: script, atomically: true, encoding: .utf8)
        let worker = WorkerManager(python: python, script: script)
        worker.preview(url: "fixture")
        try await finish(worker)
        try expect(
            worker.playlist?.name == "symlink",
            "Symlinked Python runtime did not launch: \(worker.message ?? "no message")"
        )
    }

}
