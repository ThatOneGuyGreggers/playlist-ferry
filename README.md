# Playlist Ferry for macOS

A SwiftUI app and Python worker for previewing public Spotify playlists, YouTube playlists, and individual YouTube videos. Spotify tracks are matched to audio through spotDL; YouTube sources download their exact linked videos. It offers Apple device audio presets, track status, destination selection, and cancellation.

Version 2.1.0 adds video downloads, H.264 and H.265/HEVC options, inline progress, individual and queue-wide pause/resume, Finder controls, and a multi-link download queue. Each queued link keeps its own format, destination, artwork, and playlist settings. Release ZIPs bundle Python, FFmpeg, FFprobe, Deno, and the software HEVC fallback for macOS 13 or later on Intel and Apple Silicon. Builds are ad hoc signed and may require approval in Privacy & Security on first launch.

Project documentation lives in the [Wiki](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki), including the [user guide](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/USER_GUIDE), [build instructions](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/BUILDING), the [development plan](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/MACOS_APP_PLAN), [changelog](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/CHANGELOG), and [code review](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/CODE_REVIEW).

## App overview

![Playlist Ferry before loading a source](docs/images/playlist-ferry-overview.png)

The sidebar contains the settings applied when a download starts:

- **Choose Folder…** selects the destination for downloaded audio and any generated playlist. The path appears below the button. A destination is required before **Download** or **Re-download** becomes available.
- **Audio preset** selects one of four device-oriented formats:
  - **Apple Universal** creates 128 kbps AAC `.m4a` files at 44.1 kHz. This is the recommended default for iPhone, iPad, and AAC-capable iPods.
  - **iPhone & iPad High Quality** creates 256 kbps AAC `.m4a` files at 44.1 kHz. Files are larger, and conversion cannot restore quality absent from the YouTube source.
  - **iPod Legacy AAC** creates 128 kbps AAC `.m4a` files at 44.1 kHz using conservative settings for compatible iPods.
  - **Older iPod MP3** creates 128 kbps `.mp3` files at 44.1 kHz for early or MP3-focused iPod libraries.
- **Concurrent downloads** allows 1–8 queued items across all links to download and convert at once; the default is 3. Paused items free an active slot. Higher values may finish sooner but use more network bandwidth, CPU, memory, and temporary disk space.
- **Create Apple Music playlist** writes an ordered UTF-8 `.m3u8` file beside the downloaded tracks, using absolute macOS paths so Apple Music can locate them during import. Turn it off to download audio without creating the playlist file.
- **Source** identifies the supported inputs: public Spotify playlists, YouTube playlists, and direct YouTube video, Shorts, or Live links. A YouTube `watch` link containing both `v` and `list` parameters resolves the complete playlist.
- **Check for Updates** checks the latest GitHub release. The app also checks quietly when it opens. When a newer version is available, you can download and install the ZIP built for the Mac's architecture or choose **Later**. Before replacing the installed app, Playlist Ferry verifies the published SHA-256 checksum, bundle identifier, code signature integrity, and executable architecture; the previous app is restored if installation fails.

The main area controls the job:

- **Spotify or YouTube links** accepts supported public links. Paste one link for Preview, or multiple whitespace-separated links for Add to Queue.
- **Preview** loads metadata and displays the tracks without downloading audio. Pressing Return in the URL field or Command-Return performs the same action.
- **YouTube artwork prompt** appears before previewing a YouTube source. For playlists, **Include Track + Playlist Artwork** embeds each video's thumbnail in its audio file and saves the playlist thumbnail as a separate JPEG beside the downloads. For a direct video, **Include Thumbnail** embeds its thumbnail. **Skip Artwork** leaves artwork unset. Spotify artwork behavior is unchanged.
- **Refresh Playlist** in the toolbar reloads the current link.
- **Add to Queue** loads the entered links in the background and automatically schedules their items, while current downloads continue. Choose the destination and format before adding links. The input clears after accepted links are queued.
- **Add Preview to Queue** queues every item in the current preview, using the selected format, folder, artwork choice, and playlist setting. Command-D is its keyboard shortcut.
- **Cancel Preview** stops a source preview. **Cancel All** stops queued and active downloads. Escape cancels an active preview first, or the download queue when no preview is loading.

Automatic updating begins with the first release that includes this feature; version 2.0.0 cannot add the updater to itself. The app must be running from a writable `.app` location. Release builds are currently ad hoc signed, so verification detects corruption but does not provide Apple Developer ID identity or notarization.

## YouTube video downloads

Enable **Download YouTube video** in the sidebar, choose a preset, preview a YouTube video or playlist, select a destination, and click **Download**.

- **MP4 · Up to 720p** and **MP4 · Up to 1080p** select H.264 video with AAC audio for Apple playback by default, without re-encoding. Resolution depends on the available source formats; unavailable compatible formats report a per-item failure.
- **Advanced video options → Video codec** selects **H.264 · Copy source** or **H.265 / HEVC · Convert** for MP4. H.265 downloads the compatible source first, then encodes HEVC with an Apple-compatible `hvc1` tag and copies its AAC audio. It uses hardware encoding when available and software otherwise. Conversion adds time and can change quality and file size; it does not reduce network usage. Failed conversion preserves the downloaded source for retry.
- **MKV · Best available** keeps the highest available video and audio quality, including higher resolutions. Playback may require VLC or another compatible player.

Video mode supports concurrent downloads, cancellation, and manual retries. It skips artwork and Apple Music playlist export. Turn the switch off to use the existing audio presets or download Spotify playlists.

Long downloads can continue beyond four hours while reporting progress. The app stops a download after 15 minutes without progress or track updates. Retrying the same source with the same preset and destination normally resumes its existing partial files.

## Preview and track controls

![Playlist Ferry showing a direct YouTube video preview](docs/images/playlist-ferry-preview.png)

After a successful preview, the app shows the source title, author, track count, and an ordered track list. Each row includes the track name, artist, duration, and current status:

- **Ready** means the track is waiting to download.
- **Downloading** means matching, downloading, or conversion is in progress.
- **Inline progress** shows the active stage and a progress bar for each downloading item. Video transfers also show bytes received, speed, and estimated time remaining when available. Video and audio streams have separate percentages; merging/finalizing uses an activity bar. A delayed-update message appears after 30 seconds without download progress, while allowing the source's retries to continue.
- **Saved** means the output file was written successfully.
- **Right-click a queue row → Pause Download / Resume Download** pauses just that item, including any conversion process. Other downloads continue, and the next waiting item can take its slot. A resumed item waits for a free slot when the concurrency limit is already reached.
- **Pause All / Resume All** holds or resumes the entire queue. Links added during Pause All wait. Resume All also resumes items paused individually; resuming one row resumes only that item. Keep the app open to retain the queue and suspended jobs. Cancel and quitting stop paused processes as well.
- **Right-click a row → Show in Finder** reveals its current partial or saved file. If that file does not exist yet, it opens the destination folder.
- **Retry Download** retries a failed or canceled item; a failed row also accepts a replacement YouTube URL. Other queued items continue. Audio playlist exports preserve the source order, including repaired tracks.
- **Clear Finished** removes saved/canceled rows while retaining failures for repair. Each row shows its source, captured format, and destination folder; later settings changes affect subsequently added links. Jobs targeting the same output are serialized to protect existing partial files.
- **Failed** includes a short error and reveals a **Direct YouTube URL** field. Paste the exact replacement video and choose **Re-download** to retry only that track. A successful retry updates the existing Apple Music playlist in source order instead of processing the full list again.

## References and acknowledgments

- [spotDL / spotify-downloader](https://github.com/spotdl/spotify-downloader), by the spotDL developers, provides playlist metadata, audio matching, downloading, and metadata embedding. The `spotify-downloader` submodule pins commit `cd4a4203f5b12bd6dbbdf22d7674807858d35e05`. Its source retains the upstream [MIT license and copyright notice](spotify-downloader/LICENSE). This app is an independent project and is not an official spotDL release.
- [Apple Human Interface Guidelines summary](https://gist.github.com/eonist/f4ba31012815731284d867232f6c70e4), by eonist, informed the native interface design. It is a community summary; [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines) are the primary design reference. The [UI design guidance](https://github.com/ThatOneGuyGreggers/playlist-ferry/wiki/UI_DESIGN) records how these principles apply to this app.

These references credit the software dependency and design guidance; they do not imply endorsement. This project's original app code uses the [MIT license](LICENSE). Third-party software retains its own license and copyright notices.
