# Playlist Ferry 2.1.0

Download YouTube videos as well as audio, pause individual items, and keep adding links while the queue runs.

## New features

- MP4 video at up to 720p or 1080p with H.264/AAC, or best-available MKV video and sound.
- Advanced MP4 codec selection: copy H.264 or convert to H.265/HEVC after downloading. Hardware encoding falls back to bundled software encoding when needed. HEVC conversion adds processing time, may change quality/file size, and does not reduce download traffic.
- Inline progress bars with transfer stage, available percentage, bytes, speed, and ETA. Video/audio transfers and merging/HEVC encoding are shown separately.
- Right-click **Pause Download**, **Resume Download**, **Cancel Download**, **Retry Download**, and **Show in Finder**. Pausing one item frees a slot for another item while protecting its partial files.
- **Pause All**, **Resume All**, and **Cancel All** queue controls.
- **Add to Queue** accepts additional Spotify/YouTube links while downloads run, including multiple whitespace-separated links. Each source retains its chosen format, destination, artwork, and playlist settings.
- Ordered Apple Music playlist exports per audio source, with repair of the same playlist after retrying failed items and **Show Playlist/Show Artwork** controls.

## Reliability

- Replaced the four-hour total download cutoff with a 15-minute inactivity timeout. Paused items suspend their watchdog; progress can continue beyond four hours.
- Independent item processes isolate failures and pause/resume, including FFmpeg children. Identical output targets are serialized to protect partial files.
- Queued items use their preview metadata rather than fetching the entire playlist again for every item.
- Updated `ytmusicapi` to 1.12.4 after live testing found empty search results with 1.12.2.
- Expanded bundled FFmpeg for MKV output and HEVC conversion, retaining pinned source archives and dependency licenses.

## Using the queue

1. Choose the destination and audio/video settings.
2. Paste one or more public links and choose **Add to Queue**, or **Preview** a single link and choose **Add Preview to Queue**.
3. Right-click a queued row to control that item; use the queue header to control all items.

The queue is kept in memory. Keep the app open to retain it and paused jobs. A very long pause can outlast a source connection or URL and require **Retry Download**. Matching partial files normally resume when retried with the same source, preset, and destination. Changing the codec/preset creates a separate output.

## Downloads and compatibility

- Apple Silicon: `Playlist-Ferry-2.1.0-macos-arm64.zip`
- Intel: `Playlist-Ferry-2.1.0-macos-x86_64.zip`
- macOS 13 or later. Both ZIPs include the Python runtime and media tools; no separate Homebrew/Python installation is needed.
- Compare each ZIP with its matching `.sha256` file.
- Builds are ad hoc signed, without Developer ID notarization. First launch may require **System Settings → Privacy & Security → Open Anyway**.
- Existing updater-enabled versions can use **Check for Updates**. Finish or cancel current downloads before installing an update, because the in-memory queue does not survive restart.

See the updated [User guide](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/USER_GUIDE) and [Quick start](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/QUICK_START).
