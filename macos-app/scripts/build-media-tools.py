"""Build FFmpeg for audio/video conversion, retaining source and rebuild inputs."""

import argparse
import hashlib
import os
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

SOURCES = {
    "ffmpeg-9.0.1.tar.xz": (
        "https://ffmpeg.org/releases/ffmpeg-9.0.1.tar.xz",
        "cf38e0e28c7e5605942c4a77755349b0145804a397af37eb1fb4c77cb237f635",
    ),
    "lame-3.100.tar.gz": (
        "https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz",
        "ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e",
    ),
    "kvazaar-2.3.2.tar.gz": (
        "https://codeload.github.com/ultravideo/kvazaar/tar.gz/refs/tags/v2.3.2",
        "ddd0038696631ca5368d8e40efee36d2bbb805854b9b1dda8b12ea9b397ea951",
    ),
    "pkgconf-2.5.1.tar.xz": (
        "https://distfiles.ariadne.space/pkgconf/pkgconf-2.5.1.tar.xz",
        "cd05c9589b9f86ecf044c10a2269822bc9eb001eced2582cfffd658b0a50c243",
    ),
}


def run(args: list[str], directory: Path, log: Path, environment: dict | None = None) -> None:
    with log.open("ab") as output:
        result = subprocess.run(
            args,
            check=False,
            cwd=directory,
            stdout=output,
            stderr=subprocess.STDOUT,
            timeout=1800,
            env={**os.environ, "MACOSX_DEPLOYMENT_TARGET": "13.0", **(environment or {})},
        )
    if result.returncode:
        raise RuntimeError(f"Media build failed: {args}; see {log}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not shutil.which("cmake"):
        raise SystemExit("CMake 3.25 or newer is required to build the software HEVC encoder.")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    sources = output / "sources"
    sources.mkdir(exist_ok=True)
    for name, (url, digest) in SOURCES.items():
        archive = sources / name
        if not archive.exists():
            with urllib.request.urlopen(url, timeout=60) as response, archive.open(
                "wb"
            ) as target:
                total = 0
                while chunk := response.read(1_048_576):
                    total += len(chunk)
                    if total > 52_428_800:
                        raise ValueError(f"Source exceeds 50 MiB: {name}")
                    target.write(chunk)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            raise ValueError(f"Source checksum mismatch: {name}")
    shutil.copy2(Path(__file__), sources / "build-media-tools.py")
    notices = output / "licenses"
    notices.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="playlist-ferry-media-") as directory:
        root = Path(directory)
        for name in SOURCES:
            with tarfile.open(sources / name) as archive:
                archive.extractall(root, filter="data")
        lame = root / "lame-3.100"
        ffmpeg = root / "ffmpeg-9.0.1"
        prefix = root / "lame-install"
        log = sources / "build.log"
        log.write_text("Native macOS 13+ audio and video-remux toolchain build\n")
        run(
            [
                "./configure",
                f"--prefix={prefix}",
                "--disable-shared",
                "--enable-static",
                "--disable-frontend",
                "CFLAGS=-mmacosx-version-min=13.0",
            ],
            lame,
            log,
        )
        run(["make", "-j", "2"], lame, log)
        run(["make", "install"], lame, log)
        pkgconf = root / "pkgconf-2.5.1"
        run(["./configure", f"--prefix={prefix}", "--disable-shared", "--enable-static"], pkgconf, log)
        run(["make", "-j", "2"], pkgconf, log)
        run(["make", "install"], pkgconf, log)
        kvazaar = root / "kvazaar-2.3.2"
        kvazaar_build = root / "kvazaar-build"
        run([
            "cmake", "-S", str(kvazaar), "-B", str(kvazaar_build),
            f"-DCMAKE_INSTALL_PREFIX={prefix}", "-DCMAKE_INSTALL_LIBDIR=lib",
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=13.0", "-DCMAKE_BUILD_TYPE=Release",
            "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_TESTS=OFF", "-DBUILD_KVAZAAR_BINARY=OFF",
        ], root, log)
        run(["cmake", "--build", str(kvazaar_build), "-j", "2"], root, log)
        run(["cmake", "--install", str(kvazaar_build)], root, log)
        flags = [
            "--disable-doc",
            "--disable-debug",
            "--disable-shared",
            "--enable-static",
            "--disable-autodetect",
            "--disable-everything",
            "--enable-ffmpeg",
            "--enable-ffprobe",
            "--disable-x86asm",
            "--enable-libmp3lame",
            "--enable-videotoolbox",
            "--enable-libkvazaar",
            f"--pkg-config={prefix}/bin/pkgconf",
            "--pkg-config-flags=--static",
            "--enable-encoder=aac,libmp3lame,hevc_videotoolbox,libkvazaar",
            "--enable-decoder=h264,aac,aac_fixed,mp3,mp3float,opus,vorbis,flac,pcm_s16le,pcm_s24le,pcm_f32le",
            "--enable-parser=aac,mpegaudio,opus,vorbis,flac,h264,hevc,vp8,vp9,av1",
            "--enable-demuxer=mov,matroska,mp3,ogg,wav,flac,aac",
            "--enable-muxer=mp4,ipod,mp3,wav,matroska",
            "--enable-protocol=file,pipe",
            "--enable-filter=aresample,aformat,anull,atrim,asetpts,null,format,scale",
            "--enable-bsf=aac_adtstoasc,extract_extradata,vp9_superframe,av1_frame_merge,av1_frame_split",
            "--disable-network",
            f"--extra-cflags=-mmacosx-version-min=13.0 -I{prefix}/include",
            f"--extra-ldflags=-mmacosx-version-min=13.0 -L{prefix}/lib",
        ]
        (sources / "configure-options.txt").write_text("\n".join(flags) + "\n")
        run(["./configure", *flags], ffmpeg, log, {
            "PKG_CONFIG_PATH": str(prefix / "lib/pkgconfig"),
            "PKG_CONFIG_LIBDIR": str(prefix / "lib/pkgconfig"),
        })
        run(["make", "-j", "2"], ffmpeg, log)
        for name in ("ffmpeg", "ffprobe"):
            shutil.copy2(ffmpeg / name, output / name)
        shutil.copy2(ffmpeg / "COPYING.LGPLv2.1", notices / "FFmpeg-LGPL-2.1.txt")
        shutil.copy2(ffmpeg / "LICENSE.md", notices / "FFmpeg-LICENSE.txt")
        shutil.copy2(lame / "COPYING", notices / "LAME-LICENSE.txt")
        shutil.copy2(kvazaar / "LICENSE", notices / "Kvazaar-LICENSE.txt")
        shutil.copy2(pkgconf / "COPYING", notices / "pkgconf-COPYING.txt")
    print(f"Audio/video FFmpeg and matching source artifacts: {output}")


if __name__ == "__main__":
    main()
