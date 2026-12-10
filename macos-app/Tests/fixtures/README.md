These one-second silent color clips are generated test media, not downloaded content.
They exercise stream selection, copying, and HEVC conversion in the release runtime.
Recreate the source fixtures with a full development FFmpeg build:

```sh
ffmpeg -f lavfi -i color=c=blue:s=1280x720:r=1:d=1 -c:v libx264 -pix_fmt yuv420p -an video-720.mp4
ffmpeg -f lavfi -i color=c=blue:s=1920x1080:r=1:d=1 -c:v libx264 -pix_fmt yuv420p -an video-1080.mp4
ffmpeg -f lavfi -i color=c=blue:s=2560x1440:r=1:d=1 -c:v libvpx-vp9 -an video-1440.webm
ffmpeg -f lavfi -i anullsrc=r=48000:cl=mono -t 1 -c:a libopus -vn audio-opus.webm
```
