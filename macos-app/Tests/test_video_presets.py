"""Verify real yt-dlp selection, download, merge and remux using local media.

Usage: python test_video_presets.py RESOURCES
RESOURCES contains worker.py and tools/{ffmpeg,ffprobe}, as in a release bundle.
Only the source extractor is replaced; no network or YouTube account is needed.
"""

import json
import runpy
import subprocess
import sys
import tempfile
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from yt_dlp import YoutubeDL
from yt_dlp.extractor.common import InfoExtractor


def main():
    resources = Path(sys.argv[1]).resolve()
    worker = runpy.run_path(str(resources / "worker.py"))
    ffmpeg = str(resources / "tools/ffmpeg")
    ffprobe = str(resources / "tools/ffprobe")
    with tempfile.TemporaryDirectory(prefix="playlist-ferry-video-") as folder:
        root = Path(folder)
        formats = []
        # Deliberately offer 1080p first so the 720p cap must exclude it.
        for height in (1080, 720):
            # The release FFmpeg copies video streams; it has no video encoder.
            video = Path(__file__).with_name("fixtures") / f"video-{height}.mp4"
            formats.append({
                "format_id": str(height), "url": video.as_uri(), "ext": "mp4",
                "vcodec": "avc1.640028", "acodec": "none", "height": height,
                "width": height * 16 // 9, "fps": 1,
            })
        audio = root / "source-audio.m4a"
        wav = root / "source.wav"
        with wave.open(str(wav), "wb") as source:
            source.setnchannels(1)
            source.setsampwidth(2)
            source.setframerate(44100)
            source.writeframes(b"\x00\x00" * 44100)
        subprocess.run([
            ffmpeg, "-v", "error", "-i", str(wav), "-c:a", "aac", "-vn", str(audio),
        ], check=True, timeout=60)
        formats.append({
            "format_id": "audio", "url": audio.as_uri(), "ext": "m4a",
            "vcodec": "none", "acodec": "mp4a.40.2", "abr": 128,
        })
        fixtures = Path(__file__).with_name("fixtures").resolve()
        formats.extend([
            {
                "format_id": "1440", "url": (fixtures / "video-1440.webm").as_uri(),
                "ext": "webm", "vcodec": "vp9", "acodec": "none",
                "height": 1440, "width": 2560, "fps": 1,
            },
            {
                "format_id": "opus", "url": (fixtures / "audio-opus.webm").as_uri(),
                "ext": "webm", "vcodec": "none", "acodec": "opus", "abr": 160,
            },
        ])

        class FixtureIE(InfoExtractor):
            _VALID_URL = r"(?:ferryfixture:(?P<id>[a-z]+)|https://www\.youtube\.com/watch\?v=jNQXAC9IVRw)"

            def _real_extract(self, url):
                return {"id": "fixture", "title": "Video fixture", "formats": formats}

        def fixture_client(options):
            client = YoutubeDL({
                **options, "enable_file_urls": True, "ffmpeg_location": ffmpeg,
            }, auto_init=False)
            client.add_info_extractor(FixtureIE())
            return client

        song = SimpleNamespace(song_id="fixture", list_position=1, download_url="ferryfixture:video")
        events = []
        with patch("yt_dlp.YoutubeDL", side_effect=fixture_client), patch.dict(
            worker["download_video"].__globals__,
            {"emit": lambda event, **data: events.append((event, data))},
        ):
            for preset, settings in worker["VIDEO_PRESETS"].items():
                events.clear()
                output = worker["download_video"](song, root, preset)
                assert any(data["stage"].startswith("Downloading") for _, data in events), events
                assert any(data["stage"] == "Merging video and audio" for _, data in events), events
                assert all(event == "track_progress" and data["id"] == "fixture" for event, data in events), events
                assert output.suffix == "." + settings["container"], output
                probe = json.loads(subprocess.check_output([
                    ffprobe, "-v", "error", "-show_streams", "-of", "json", str(output),
                ], timeout=30))
                streams = {stream["codec_type"]: stream for stream in probe["streams"]}
                is_mp4 = settings["container"] == "mp4"
                is_hevc = settings.get("codec") == "hevc"
                assert streams["video"]["height"] == (settings["height"] or 1440), probe
                assert streams["video"]["codec_name"] == ("hevc" if is_hevc else "h264" if is_mp4 else "vp9"), probe
                if is_hevc:
                    assert streams["video"]["codec_tag_string"] == "hvc1", probe
                assert streams["audio"]["codec_name"] == ("aac" if is_mp4 else "opus"), probe
                print(f"{preset}: verified video + audio, {streams['video']['height']}p")

            # Exercise the queue protocol through a real downloader/merger,
            # using the same network-free extractor and source fixtures.
            queued = root / "queued"
            queued.mkdir()
            snapshot_song = worker["youtube_song"](
                {"id": "jNQXAC9IVRw", "title": "Queued fixture", "duration": 1}, 1, 1, "Queue"
            )
            events.clear()
            worker["handle"]({
                "version": 1, "action": "download_item", "url": "https://youtu.be/jNQXAC9IVRw",
                "track_id": snapshot_song.song_id,
                "download_data": worker["song_data"](snapshot_song)["download_data"],
                "destination": str(queued), "preset": "video-mp4-720", "youtube_artwork": "none",
            })
            completed = [data for event, data in events if event == "track_complete"]
            assert len(completed) == 1 and Path(completed[0]["path"]).is_file(), events
            assert events[-1][0] == "complete" and events[-1][1]["failed"] == 0, events
            print("download_item: snapshot, transfer, merge, and completion verified")


if __name__ == "__main__":
    main()
