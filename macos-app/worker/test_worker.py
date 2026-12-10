"""Protocol checks that run before installing spotDL's network dependencies."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

WORKER = Path(os.environ.get(
    "PLAYLIST_FERRY_TEST_RESOURCES", str(Path(__file__).parent)
)) / "worker.py"


def load_worker_module():
    import importlib.util

    specification = importlib.util.spec_from_file_location("worker_under_test", WORKER)
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    return module


class WorkerProtocolTests(unittest.TestCase):
    def test_queue_snapshot_downloads_one_item_without_refetching_playlist(self):
        worker = load_worker_module()
        song = worker.youtube_song({"id": "jNQXAC9IVRw", "title": "Fixture", "duration": 19}, 2, 3, "Videos")
        payload = worker.song_data(song)["download_data"]
        with tempfile.TemporaryDirectory() as folder, patch.object(worker, "load_source") as load, patch.object(worker, "download") as download:
            worker.handle({"version": 1, "action": "download_item", "url": "https://www.youtube.com/playlist?list=PLfixture",
                           "track_id": song.song_id, "download_data": payload, "destination": folder,
                           "preset": "video-mp4-720", "youtube_artwork": "none",
                           "manual_url": "https://youtu.be/dQw4w9WgXcQ"})
        load.assert_not_called()
        download.assert_called_once()
        args = download.call_args.args
        self.assertEqual(len(args[0]), 1)
        self.assertEqual(args[0][0].list_position, 2)
        self.assertIsNone(args[0][0].cover_url)
        self.assertEqual(args[0][0].download_url, "https://www.youtube.com/watch?v=jNQXAC9IVRw")
        self.assertEqual(args[-1], {song.song_id: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"})
        self.assertFalse(args[4])
        self.assertEqual(args[5], 1)

    def test_queue_snapshot_rejects_unknown_item_and_non_youtube_override(self):
        worker = load_worker_module()
        song = worker.youtube_song({"id": "jNQXAC9IVRw", "title": "Fixture"}, 1, 1, "Videos")
        with tempfile.TemporaryDirectory() as folder, patch.object(worker, "download") as download:
            request = {"version": 1, "action": "download_item", "url": "https://youtu.be/jNQXAC9IVRw",
                       "track_id": "wrong", "download_data": worker.song_data(song)["download_data"],
                       "destination": folder, "preset": "video-mp4-720"}
            with self.assertRaisesRegex(ValueError, "match"):
                worker.handle(request)
            request.update(track_id=song.song_id, manual_url="https://example.com/video")
            with self.assertRaises(ValueError):
                worker.handle(request)
        download.assert_not_called()

    def test_queue_audio_snapshot_keeps_audio_preset_and_source_metadata(self):
        worker = load_worker_module()
        song = worker.youtube_song({"id": "jNQXAC9IVRw", "title": "Fixture", "duration": 19}, 1, 1, "Videos")
        with tempfile.TemporaryDirectory() as folder, patch.object(worker, "load_source") as load, patch.object(worker, "download") as download:
            worker.handle({"version": 1, "action": "download_item", "url": "https://youtu.be/jNQXAC9IVRw",
                           "track_id": song.song_id, "download_data": worker.song_data(song)["download_data"],
                           "destination": folder, "preset": "apple-universal", "youtube_artwork": "video"})
        load.assert_not_called()
        self.assertEqual(download.call_args.args[0][0].name, "Fixture")
        self.assertEqual(download.call_args.args[2], "apple-universal")

    def test_queue_spotify_snapshot_initializes_client_without_refetching_source(self):
        worker = load_worker_module()
        song = worker.youtube_song({"id": "jNQXAC9IVRw", "title": "Fixture"}, 1, 1, "Playlist")
        song = worker.replace(song, song_id="4uLU6hMCjMI75M1A2tKUQC", url="https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC", download_url=None)
        with tempfile.TemporaryDirectory() as folder, patch.object(worker, "load_source") as load, patch.object(worker, "download") as download, patch(
            "spotdl.utils.spotify.SpotifyClient.init"
        ) as initialize:
            worker.handle({"version": 1, "action": "download_item", "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
                           "track_id": song.song_id, "download_data": worker.song_data(song)["download_data"],
                           "destination": folder, "preset": "apple-universal"})
        initialize.assert_called_once()
        load.assert_not_called()
        self.assertEqual(download.call_args.args[0][0].song_id, song.song_id)

    def request(self, payload: object):
        result = subprocess.run(
            [sys.executable, str(WORKER)],
            input=json.dumps(payload) + "\n",
            text=True,
            capture_output=True,
            timeout=5,
            check=False,
        )
        return result.returncode, json.loads(result.stdout)

    def test_rejects_non_spotify_host(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "preview",
                "url": "https://evil.example/playlist/30eOhDJsGGMtzE6WHpIpTY",
            }
        )
        self.assertEqual(code, 2)
        self.assertEqual(event["event"], "error")

    def test_rejects_unknown_protocol_version(self):
        code, event = self.request({"version": 2, "action": "preview"})
        self.assertEqual(code, 2)
        self.assertIn("version", event["message"])

    def test_rejects_download_without_destination(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "download",
                "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
            }
        )
        self.assertEqual(code, 2)
        self.assertIn("destination", event["message"])

    def test_rejects_unknown_output_preset(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "download",
                "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
                "destination": str(WORKER.parent),
                "preset": "unbounded-custom-arguments",
            }
        )
        self.assertEqual(code, 2)
        self.assertIn("preset", event["message"])

    def test_video_presets_reject_spotify_before_network_access(self):
        for preset in load_worker_module().VIDEO_PRESETS:
            with self.subTest(preset=preset):
                code, event = self.request({
                    "version": 1, "action": "download",
                    "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
                    "destination": str(WORKER.parent), "preset": preset,
                })
                self.assertEqual(code, 2)
                self.assertIn("require a YouTube", event["message"])

    def test_video_download_isolates_failures_and_skips_audio_exports(self):
        worker = load_worker_module()
        songs = [SimpleNamespace(song_id="good"), SimpleNamespace(song_id="bad")]
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "video.mp4"
            with patch.object(worker, "download_video", side_effect=[output, RuntimeError("Unavailable")]), patch.object(
                worker, "emit"
            ) as emit, patch("spotdl.download.downloader.Downloader") as audio, patch.object(
                worker, "write_apple_music_playlist"
            ) as playlist, patch.object(worker, "write_youtube_playlist_artwork") as artwork:
                worker.download(songs, Path(folder), "video-mp4-1080", "Videos", True, 1, {},
                                playlist_artwork_url="https://example.com/art.jpg")
            audio.assert_not_called()
            playlist.assert_not_called()
            artwork.assert_not_called()
            events = [(call.args[0], call.kwargs) for call in emit.call_args_list]
            self.assertIn(("track_complete", {"id": "good", "path": str(output)}), events)
            self.assertIn(("track_failed", {"id": "bad", "message": "Unavailable"}), events)
            self.assertEqual(events[-1][1]["failed"], 1)

    def test_video_output_uses_final_postprocessed_path(self):
        worker = load_worker_module()
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "merged.mkv"
            output.touch()
            song = SimpleNamespace(song_id="video", list_position=1, download_url="https://youtu.be/dQw4w9WgXcQ")
            with patch("yt_dlp.YoutubeDL") as client:
                def finish(*args, **kwargs):
                    client.call_args.args[0]["post_hooks"][0](str(output))
                client.return_value.__enter__.return_value.extract_info.side_effect = finish
                self.assertEqual(worker.download_video(song, Path(folder), "video-mkv-best"), output)
            with patch("yt_dlp.YoutubeDL"), self.assertRaisesRegex(RuntimeError, "No YouTube video"):
                worker.download_video(song, Path(folder), "video-mp4-720")

    def test_progress_reports_streams_throttles_and_handles_unknown_sizes(self):
        worker = load_worker_module()
        progress = worker.TrackProgress("video")
        with patch.object(worker, "emit") as emit, patch.object(
            worker.time, "monotonic", side_effect=[0, 0.1, 0.6, 0.7, 0.8, 0.9]
        ):
            data = {"status": "downloading", "downloaded_bytes": 50, "total_bytes": 100,
                    "speed": 1024, "eta": 2, "info_dict": {"acodec": "none"}}
            progress.download_hook(data)
            progress.download_hook(data)
            progress.download_hook({**data, "downloaded_bytes": 75})
            progress.download_hook({**data, "info_dict": {"vcodec": "none"},
                                    "total_bytes": None, "speed": float("nan"), "eta": float("inf")})
            progress.download_hook({"status": "finished"})
            progress.processing_hook({"status": "started", "postprocessor": "Merger"})
        self.assertEqual(emit.call_count, 5)
        events = [call.kwargs for call in emit.call_args_list]
        self.assertEqual(events[0]["fraction"], 0.5)
        self.assertEqual(events[1]["fraction"], 0.75)
        self.assertEqual(events[2]["stage"], "Downloading audio")
        self.assertIsNone(events[2]["fraction"])
        self.assertIsNone(events[2]["speed"])
        self.assertIsNone(events[2]["eta"])
        self.assertEqual(events[-1]["stage"], "Merging video and audio")

    def test_audio_callbacks_report_download_and_conversion_progress(self):
        worker = load_worker_module()
        from spotdl.download.progress_handler import ProgressHandler
        song = worker.youtube_song({"id": "jNQXAC9IVRw", "title": "Fixture"}, 1, 1, "Fixture")
        progress = worker.TrackProgress(song.song_id)
        handler = ProgressHandler(simple_tui=True, web_ui=True, update_callback=progress.audio_hook)
        with patch.object(worker, "emit") as emit:
            tracker = handler.get_new_tracker(song)
            tracker.yt_dlp_progress_hook({"status": "downloading", "downloaded_bytes": 50, "total_bytes": 100})
            tracker.ffmpeg_progress_hook(50)
        events = [call.kwargs for call in emit.call_args_list]
        self.assertTrue(any(event["stage"] == "Downloading" and event["fraction"] == 0.5 for event in events))
        self.assertTrue(any(event["stage"] == "Converting" and event["fraction"] == 0.48 for event in events))

    def test_hevc_failure_retains_source_and_removes_incomplete_conversion(self):
        worker = load_worker_module()
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "video.mp4"
            source.write_bytes(b"original video")
            temporary = Path(folder) / ".video.encoding.mp4"
            temporary.write_bytes(b"incomplete encode")
            probe = {"streams": [{"codec_type": "video", "codec_name": "h264", "bit_rate": "1000000"}],
                     "format": {"duration": "10"}}
            with patch.object(worker, "media_tool", side_effect=lambda name: name), patch.object(
                worker.subprocess, "check_output", side_effect=lambda args, **kwargs:
                    b" V....D hevc_videotoolbox HEVC encoder\n" if "-encoders" in args else json.dumps(probe).encode()
            ), patch.object(worker.subprocess, "Popen") as process, patch.object(worker, "emit"):
                process.return_value.__enter__.return_value.stdout = ["out_time_us=5000000\n"]
                process.return_value.__enter__.return_value.wait.return_value = 1
                with self.assertRaisesRegex(RuntimeError, "H.265 encoding failed"):
                    worker.encode_hevc(source, worker.TrackProgress("video"), 720)
            self.assertEqual(source.read_bytes(), b"original video")
            self.assertFalse(temporary.exists())

    def test_hevc_retry_does_not_encode_an_already_converted_file(self):
        worker = load_worker_module()
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "video.mp4"
            source.write_bytes(b"HEVC video")
            with patch.object(worker, "media_tool", side_effect=lambda name: name), patch.object(
                worker.subprocess, "check_output", return_value=b'{"streams":[{"codec_type":"video","codec_name":"hevc"}]}'
            ), patch.object(worker.subprocess, "Popen") as process:
                self.assertEqual(worker.encode_hevc(source, worker.TrackProgress("video"), 720), source)
            process.assert_not_called()

    def test_video_retry_keeps_position_and_downloads_exact_manual_url(self):
        worker = load_worker_module()
        songs = [worker.youtube_song(
            {"id": video_id, "title": "Video", "duration": 19}, index, 2, "Videos"
        ) for index, video_id in enumerate(["jNQXAC9IVRw", "dQw4w9WgXcQ"], 1)]
        with tempfile.TemporaryDirectory() as folder, patch.object(
            worker, "load_source", return_value=({"name": "Videos"}, songs)
        ), patch.object(worker, "download_video", return_value=Path(folder) / "video.mkv") as video, patch.object(
            worker, "emit"
        ), patch.object(worker, "update_apple_music_playlist") as playlist:
            worker.handle({
                "version": 1, "action": "retry_track",
                "url": "https://www.youtube.com/playlist?list=PLfixture",
                "track_id": songs[1].song_id, "manual_url": "https://youtu.be/jNQXAC9IVRw",
                "destination": folder, "preset": "video-mkv-best",
                "playlist_path": str(Path(folder) / "existing.m3u8"),
            })
        video.assert_called_once()
        retried_song, _, preset = video.call_args.args
        self.assertEqual(retried_song.list_position, 2)
        self.assertEqual(retried_song.download_url, "https://www.youtube.com/watch?v=jNQXAC9IVRw")
        self.assertEqual(preset, "video-mkv-best")
        playlist.assert_not_called()

    def test_rejects_non_boolean_playlist_setting(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "download",
                "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
                "destination": str(WORKER.parent),
                "preset": "apple-universal",
                "create_playlist": "yes",
            }
        )
        self.assertEqual(code, 2)
        self.assertIn("true or false", event["message"])

    def test_applies_youtube_artwork_choice(self):
        worker = load_worker_module()

        @dataclass
        class Song:
            cover_url: str | None

        song = Song("https://i.ytimg.com/example.jpg")
        self.assertEqual(
            worker.apply_youtube_artwork_choice([song], "video")[0].cover_url,
            song.cover_url,
        )
        self.assertEqual(
            worker.apply_youtube_artwork_choice([song], "both")[0].cover_url,
            song.cover_url,
        )
        self.assertIsNone(
            worker.apply_youtube_artwork_choice([song], "none")[0].cover_url
        )

    def test_writes_playlist_artwork_without_overwriting(self):
        worker = load_worker_module()

        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

            def read(self, _limit):
                return b"\xff\xd8\xff" + b"artwork"

        with tempfile.TemporaryDirectory() as directory, patch.object(
            worker, "urlopen", return_value=Response()
        ):
            root = Path(directory)
            first = worker.write_youtube_playlist_artwork(
                root, "My/Playlist", "https://example.com/art.jpg"
            )
            second = worker.write_youtube_playlist_artwork(
                root, "My/Playlist", "https://example.com/art.jpg"
            )

        self.assertEqual(first.name, "My-Playlist artwork.jpg")
        self.assertEqual(second.name, "My-Playlist artwork 2.jpg")

    def test_selects_best_flat_playlist_thumbnail(self):
        worker = load_worker_module()
        entry = {
            "thumbnail": None,
            "thumbnails": [
                {"url": "https://example.com/small.jpg", "width": 168, "height": 94},
                {"url": "https://example.com/large.jpg", "width": 336, "height": 188},
                {"url": "file:///tmp/not-allowed.jpg", "width": 999, "height": 999},
            ],
        }

        self.assertEqual(
            worker.youtube_thumbnail_url(entry),
            "https://example.com/large.jpg",
        )

    def test_uses_stable_jpeg_thumbnail_for_youtube_video_id(self):
        worker = load_worker_module()
        self.assertEqual(
            worker.youtube_thumbnail_url(
                {
                    "thumbnail":
                        "https://i.ytimg.com/vi/artPgvlOtVU/hqdefault.jpg?format=webp"
                },
                "artPgvlOtVU",
            ),
            "https://i.ytimg.com/vi/artPgvlOtVU/hqdefault.jpg",
        )

    def test_prefers_direct_video_thumbnail_field(self):
        worker = load_worker_module()
        self.assertEqual(
            worker.youtube_thumbnail_url(
                {
                    "thumbnail": "https://i.ytimg.com/direct.jpg",
                    "thumbnails": [
                        {"url": "https://i.ytimg.com/alternate.jpg", "width": 999}
                    ],
                }
            ),
            "https://i.ytimg.com/direct.jpg",
        )

    def test_rejects_non_boolean_youtube_thumbnail_setting(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "download",
                "url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                "destination": str(WORKER.parent),
                "preset": "apple-universal",
                "youtube_thumbnail": "yes",
            }
        )
        self.assertEqual(code, 2)
        self.assertIn("thumbnail setting", event["message"])

    def test_rejects_unknown_youtube_artwork_choice(self):
        code, event = self.request(
            {
                "version": 1,
                "action": "download",
                "url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                "destination": str(WORKER.parent),
                "preset": "apple-universal",
                "youtube_artwork": "unknown",
            }
        )
        self.assertEqual(code, 2)
        self.assertIn("YouTube artwork", event["message"])

    def test_playlist_artwork_keeps_track_covers_and_saves_playlist_cover(self):
        import io

        worker = load_worker_module()
        song = SimpleNamespace(
            song_id="youtube:video:1",
            name="Video",
            artists=["Channel"],
            duration=60,
            list_position=1,
            cover_url="https://example.com/video.jpg",
        )
        worker.PROTOCOL_STDOUT = io.StringIO()
        with tempfile.TemporaryDirectory() as directory, patch.object(
            worker,
            "load_source",
            return_value=(
                {
                    "name": "Playlist",
                    "author_name": "Channel",
                    "cover_url": "https://example.com/playlist.jpg",
                },
                [song],
            ),
        ), patch.object(worker, "download") as download:
            worker.handle(
                {
                    "version": 1,
                    "action": "download",
                    "url": "https://www.youtube.com/playlist?list=PL123456789",
                    "destination": directory,
                    "preset": "apple-universal",
                    "youtube_artwork": "both",
                }
            )

        self.assertEqual(download.call_args.args[0][0].cover_url, song.cover_url)
        self.assertEqual(
            download.call_args.kwargs["playlist_artwork_url"],
            "https://example.com/playlist.jpg",
        )

    def test_validates_concurrent_download_count(self):
        worker = load_worker_module()
        for value in [1, 3, 8]:
            with self.subTest(value=value):
                self.assertEqual(worker.validate_concurrent_downloads(value), value)
        for value in [0, 9, True, 2.5, "3"]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                worker.validate_concurrent_downloads(value)

    def test_rejects_oversized_request(self):
        code, event = self.request({"padding": "x" * 20_000})
        self.assertEqual(code, 2)
        self.assertIn("too large", event["message"])

    def test_rejects_credentials_ports_and_unicode_ids(self):
        worker = load_worker_module()
        for url in [
            "https://user@open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
            "https://open.spotify.com:443/playlist/30eOhDJsGGMtzE6WHpIpTY",
            "https://open.spotify.com/playlist/" + "é" * 22,
        ]:
            with self.subTest(url=url), self.assertRaises(ValueError):
                worker.validate_playlist_url(url)

    def test_accepts_youtube_video_and_playlist_urls(self):
        worker = load_worker_module()
        fixtures = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://music.youtube.com/playlist?list=PL123456789",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ",
            "https://www.youtube.com/live/dQw4w9WgXcQ",
        ]
        for url in fixtures:
            with self.subTest(url=url):
                source, validated = worker.validate_source_url(url)
                self.assertEqual(source, "youtube")
                self.assertEqual(validated, url)

    def test_watch_link_with_playlist_resolves_the_playlist(self):
        worker = load_worker_module()
        source, validated = worker.validate_source_url(
            "https://www.youtube.com/watch?v=artPgvlOtVU"
            "&list=PLyxgmM4B5YzTSFAzp4wUGiIVyxxpWCfOz"
        )

        self.assertEqual(source, "youtube")
        self.assertEqual(
            validated,
            "https://www.youtube.com/playlist?list="
            "PLyxgmM4B5YzTSFAzp4wUGiIVyxxpWCfOz",
        )

    def test_rejects_lookalike_and_malformed_youtube_urls(self):
        worker = load_worker_module()
        fixtures = [
            "https://youtube.example/watch?v=dQw4w9WgXcQ",
            "https://www.youtube.com/watch",
            "https://www.youtube.com/playlist",
            "https://user@www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be:443/dQw4w9WgXcQ",
        ]
        for url in fixtures:
            with self.subTest(url=url), self.assertRaises(ValueError):
                worker.validate_source_url(url)

    def test_validates_manual_youtube_video_matches(self):
        worker = load_worker_module()
        song_ids = {"spotify-track"}
        for url in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ",
        ]:
            with self.subTest(url=url):
                self.assertEqual(
                    worker.validate_manual_urls({"spotify-track": url}, song_ids),
                    {
                        "spotify-track":
                            "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
                    },
                )
        for overrides in [
            {"unknown": "https://youtu.be/dQw4w9WgXcQ"},
            {"spotify-track": "https://www.youtube.com/playlist?list=PL123"},
            {"spotify-track": "https://evil.example/watch?v=dQw4w9WgXcQ"},
        ]:
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                worker.validate_manual_urls(overrides, song_ids)

    def test_dependency_output_does_not_corrupt_protocol(self):
        import contextlib
        import io

        worker = load_worker_module()
        protocol = io.StringIO()
        diagnostics = io.StringIO()
        worker.PROTOCOL_STDOUT = protocol
        with contextlib.redirect_stdout(diagnostics):
            print("dependency progress")
            worker.emit("complete", failed=0)
        self.assertEqual(json.loads(protocol.getvalue())["event"], "complete")
        self.assertIn("dependency progress", diagnostics.getvalue())

    def test_missing_dependency_message_names_the_component(self):
        worker = load_worker_module()
        error = ModuleNotFoundError(
            "No module named 'example_dependency'", name="example_dependency"
        )
        self.assertIn("example_dependency", worker.failure_message(error))

    def test_writes_ordered_apple_music_playlist_without_overwriting(self):
        worker = load_worker_module()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            first = root / "First.m4a"
            second = root / "Second.m4a"
            first.touch()
            second.touch()
            songs = [
                (
                    SimpleNamespace(
                        artists=["Artist A"], name="First", duration=61,
                        list_position=1,
                    ),
                    first,
                ),
                (
                    SimpleNamespace(
                        artists=["Artist B"], name="Second", duration=122,
                        list_position=2,
                    ),
                    second,
                ),
            ]
            playlist = worker.write_apple_music_playlist(
                root, "My/Test: Playlist", songs
            )
            duplicate = worker.write_apple_music_playlist(
                root, "My/Test: Playlist", songs
            )

            self.assertEqual(playlist.name, "My-Test- Playlist.m3u8")
            self.assertEqual(duplicate.name, "My-Test- Playlist 2.m3u8")
            self.assertEqual(
                playlist.read_text(encoding="utf-8").splitlines(),
                [
                    "#EXTM3U",
                    "#PLAYLIST-FERRY-POSITION:1",
                    "#EXTINF:61,Artist A - First",
                    str(first.resolve()),
                    "#PLAYLIST-FERRY-POSITION:2",
                    "#EXTINF:122,Artist B - Second",
                    str(second.resolve()),
                ],
            )
            repaired = root / "Second repaired.m4a"
            repaired.touch()
            worker.update_apple_music_playlist(
                playlist, root, songs[1][0], repaired
            )
            repaired_lines = playlist.read_text(encoding="utf-8").splitlines()
            self.assertIn(str(repaired.resolve()), repaired_lines)
            self.assertNotIn(str(second.resolve()), repaired_lines)
            self.assertLess(
                repaired_lines.index(str(first.resolve())),
                repaired_lines.index(str(repaired.resolve())),
            )

    def test_apple_music_playlist_uses_absolute_paths_with_spaces(self):
        worker = load_worker_module()
        with tempfile.TemporaryDirectory(prefix="Playlist Ferry ") as directory:
            root = Path(directory)
            track = root / "Artist - Track name.m4a"
            track.touch()
            song = SimpleNamespace(
                artists=["Artist"], name="Track name", duration=90,
                list_position=1,
            )

            playlist = worker.write_apple_music_playlist(
                root, "Path Test", [(song, track)]
            )

            lines = playlist.read_text(encoding="utf-8").splitlines()
            self.assertEqual(lines[-1], str(track.resolve()))
            self.assertTrue(lines[-1].startswith("/"))

    def test_retry_downloads_only_the_selected_track(self):
        import io

        worker = load_worker_module()
        selected = SimpleNamespace(song_id="selected", list_name="My Playlist")
        other = SimpleNamespace(song_id="other", list_name="My Playlist")
        protocol = io.StringIO()
        worker.PROTOCOL_STDOUT = protocol
        with tempfile.TemporaryDirectory() as directory, patch.object(
            worker, "load_source", return_value=({"name": "My Playlist"}, [selected, other])
        ), patch.object(worker, "download") as download:
            worker.handle(
                {
                    "version": 1,
                    "action": "retry_track",
                    "url": "https://open.spotify.com/playlist/30eOhDJsGGMtzE6WHpIpTY",
                    "track_id": "selected",
                    "manual_url": "https://youtu.be/dQw4w9WgXcQ",
                    "destination": directory,
                    "preset": "apple-universal",
                }
            )

        download.assert_called_once()
        arguments = download.call_args.args
        self.assertEqual(arguments[0], [selected])
        self.assertEqual(
            arguments[-2],
            {"selected": "https://www.youtube.com/watch?v=dQw4w9WgXcQ"},
        )
        self.assertEqual(protocol.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
