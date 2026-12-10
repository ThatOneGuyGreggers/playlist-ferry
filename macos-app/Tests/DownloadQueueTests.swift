import Foundation

@main
struct DownloadQueueTests {
    @MainActor
    static func main() async throws {
        let tests = DownloadQueueTests()
        try await tests.testIndividualPauseFreesSlotAndPreservesSettings()
        try await tests.testPauseAllHoldsAddedLinksAndCancelDoesNotResurrect()
        try await tests.testFailedLinkDoesNotBlockNextSource()
        try await tests.testPlaylistOrderAndRepairAfterClearingFinishedRows()
        try await tests.testPausedFileCannotBeWrittenByDuplicateJob()
        print("All five download queue regression checks passed.")
    }

    private func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "DownloadQueueRegression", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try expect(false, "Queue condition did not complete within fifteen seconds")
    }

    @MainActor
    private func fixture() throws -> (DownloadQueue, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("fixture.py")
        try """
        import json, sys, time, os
        from pathlib import Path
        from urllib.parse import urlparse, parse_qs
        if os.getpgrp() != os.getpid(): os.setsid()
        request=json.loads(sys.stdin.readline())
        def emit(event, **data): print(json.dumps(dict(event=event, **data)), flush=True)
        if request['action']=='preview':
            token=parse_qs(urlparse(request['url']).query).get('v',['fixture'])[0]
            if token.startswith('bad'):
                emit('error', message='Unavailable fixture source')
                sys.exit(2)
            track=dict(id=token,name=token,artists=['Fixture'],duration=2,position=1,download_data='snapshot:'+token)
            emit('playlist',metadata=dict(name=token,author_name='Fixture'),songs=[track])
        elif request['action']=='download_item':
            track=request['track_id']
            root=Path(request['destination'])
            (root/(track+'.request.json')).write_text(json.dumps(request))
            emit('track_started',id=track)
            if track=='fail-item' and not request.get('manual_url'):
                emit('track_failed',id=track,message='No fixture match')
                emit('complete',failed=1)
                sys.exit(0)
            partial=root/(track+'.part')
            steps=50 if track.startswith('slow') else 12 if track=='first' else 5
            for i in range(steps):
                with partial.open('ab') as stream: stream.write(b'x')
                emit('track_progress',id=track,stage='Downloading',fraction=i/steps,path=str(partial))
                time.sleep(0.05)
            suffix='mp4' if request['preset'].startswith('video-') else 'm4a'
            output=root/(track+'.'+suffix)
            partial.rename(output)
            emit('track_complete',id=track,path=str(output))
            emit('complete',failed=0)
        else:
            emit('error',message='Unexpected fixture action')
            sys.exit(2)
        """.write(to: script, atomically: true, encoding: .utf8)
        let queue = DownloadQueue(makeWorker: {
            WorkerManager(python: URL(fileURLWithPath: "/usr/bin/python3"), script: script)
        })
        return (queue, root)
    }

    private func link(_ token: String) -> String { "https://www.youtube.com/watch?v=\(token)" }

    private func settings(_ root: URL, preset: String = "video-mp4-720", playlist: Bool = false) -> DownloadSettings {
        DownloadSettings(destination: root, preset: preset, createPlaylist: playlist, youtubeArtwork: "none")
    }

    private func track(_ id: String, position: Int) -> Track {
        Track(id: id, name: id, artists: ["Fixture"], duration: 2, position: position, download_data: "snapshot:" + id)
    }

    @MainActor
    func testIndividualPauseFreesSlotAndPreservesSettings() async throws {
        let (queue, root) = try fixture()
        defer { queue.cancelAll(); try? FileManager.default.removeItem(at: root) }
        queue.setConcurrency(1)
        queue.enqueue(url: link("slowAAAAAA1"), settings: settings(root))
        try await until { queue.items.first?.progress?.fraction != nil }
        let first = queue.items[0]
        queue.pause(first)
        try expect(first.state == .paused && first.worker.isPaused, "Individual pause did not stop its worker")
        try await Task.sleep(nanoseconds: 100_000_000)
        let partial = root.appendingPathComponent("slowAAAAAA1.part")
        let size = try Data(contentsOf: partial).count
        let secondFolder = root.appendingPathComponent("Second folder")
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
        queue.enqueue(url: link("slowBBBBBB1"), settings: settings(secondFolder, preset: "video-mp4-hevc-1080"))
        try await until { queue.items.count == 2 && queue.items[1].progress?.fraction != nil }
        let second = queue.items[1]
        try expect(try Data(contentsOf: partial).count == size, "Pausing one item did not stop its data writes")
        try expect(second.state == .active, "Paused item retained the only concurrency slot")
        try expect(first.settings.preset == "video-mp4-720" && second.settings.preset == "video-mp4-hevc-1080", "New link overwrote old format settings")
        queue.resume(first)
        try expect(first.state == .queued && first.worker.isPaused, "Resume exceeded the concurrency limit")
        try await until { queue.items.allSatisfy { $0.state == .saved } }
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: secondFolder.appendingPathComponent("slowBBBBBB1.request.json"))) as! [String: Any]
        try expect(record["destination"] as? String == secondFolder.path, "New link lost its captured folder")
        try expect(record["download_data"] as? String == "snapshot:slowBBBBBB1", "Worker did not receive the preview snapshot")
    }

    @MainActor
    func testPauseAllHoldsAddedLinksAndCancelDoesNotResurrect() async throws {
        let (queue, root) = try fixture()
        defer { queue.cancelAll(); try? FileManager.default.removeItem(at: root) }
        queue.enqueue(url: link("slowAAAAAA1"), settings: settings(root))
        try await until { queue.items.first?.progress?.fraction != nil }
        queue.pauseAll()
        queue.enqueue(url: link("fastBBBBBB1"), settings: settings(root))
        try await Task.sleep(nanoseconds: 200_000_000)
        try expect(queue.items.count == 1 && queue.sources[1].started == false, "Added link started during Pause All")
        queue.resumeAll()
        try await until { queue.items.count == 2 }
        queue.cancelAll()
        try await Task.sleep(nanoseconds: 300_000_000)
        try expect(queue.items.allSatisfy { $0.state == .canceled }, "Canceled workers resurrected queue entries")
        queue.enqueue(url: link("fastCCCCCC1"), settings: settings(root))
        try await until { queue.items.last?.state == .saved }
        try expect(queue.items.dropLast().allSatisfy { $0.state == .canceled }, "Old events changed canceled items")
    }

    @MainActor
    func testFailedLinkDoesNotBlockNextSource() async throws {
        let (queue, root) = try fixture()
        defer { queue.cancelAll(); try? FileManager.default.removeItem(at: root) }
        queue.enqueue(url: link("badAAAAAAA1"), settings: settings(root))
        queue.enqueue(url: link("fastBBBBBB1"), settings: settings(root))
        try await until { queue.items.first?.state == .saved }
        try expect(queue.sources[0].error?.contains("Unavailable") == true, "Metadata failure was not retained")
        try expect(queue.items.count == 1, "Failed source inserted phantom downloads")
    }

    @MainActor
    func testPlaylistOrderAndRepairAfterClearingFinishedRows() async throws {
        let (queue, root) = try fixture()
        defer { queue.cancelAll(); try? FileManager.default.removeItem(at: root) }
        let metadata = PlaylistMetadata(name: "Order/Test", author_name: "Fixture", cover_url: nil)
        queue.enqueuePreview(url: link("fastAAAAAA1"), metadata: metadata,
            tracks: [track("first", position: 1), track("fail-item", position: 2)],
            settings: settings(root, preset: "apple-universal", playlist: true), manualURLs: [:])
        try await until { queue.sources[0].playlistURL != nil }
        let playlist = queue.sources[0].playlistURL!
        let failed = queue.items.first { $0.state == .failed }!
        queue.clearFinished()
        try expect(queue.items.count == 1, "Clear Finished removed the failed item")
        queue.retry(failed, manualURL: "https://www.youtube.com/watch?v=jNQXAC9IVRw")
        try await until { failed.state == .saved && queue.sources[0].finalized }
        try expect(queue.sources[0].playlistURL == playlist, "Retry created another playlist")
        let lines = try String(contentsOf: playlist, encoding: .utf8).components(separatedBy: "\n")
        let first = lines.firstIndex { $0.hasSuffix("/first.m4a") }
        let second = lines.firstIndex { $0.hasSuffix("/fail-item.m4a") }
        try expect(first != nil && second != nil && first! < second!, "Repair lost completed records or changed source order")
    }

    @MainActor
    func testPausedFileCannotBeWrittenByDuplicateJob() async throws {
        let (queue, root) = try fixture()
        defer { queue.cancelAll(); try? FileManager.default.removeItem(at: root) }
        queue.enqueue(url: link("slowAAAAAA1"), settings: settings(root))
        try await until { queue.items.first?.progress?.fraction != nil }
        queue.pause(queue.items[0])
        queue.enqueue(url: link("slowAAAAAA1"), settings: settings(root))
        queue.enqueue(url: link("fastBBBBBB1"), settings: settings(root))
        try await until { queue.items.count == 3 && queue.items[2].state == .saved }
        try expect(queue.items[1].state == .queued && !queue.items[1].worker.busy, "Duplicate job wrote a paused worker's file")
        queue.resume(queue.items[0])
        try await until { queue.items.allSatisfy { $0.state == .saved } }
    }
}
