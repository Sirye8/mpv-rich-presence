# SPDX-License-Identifier: AGPL-3.0-or-later
"""Decode one avatar or card image to the raw format used by mpv overlays."""

import ctypes
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import urllib.request


def player_path(pid):
    if os.name != "nt":
        return os.readlink(f"/proc/{pid}/exe")
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.restype = ctypes.c_void_p
    handle = kernel.OpenProcess(0x1000, False, pid)
    if not handle:
        raise OSError("Could not open mpv.")
    try:
        path = ctypes.create_unicode_buffer(32768)
        size = ctypes.c_ulong(len(path))
        if not kernel.QueryFullProcessImageNameW(ctypes.c_void_p(handle), 0, path, ctypes.byref(size)):
            raise OSError("Could not find mpv.")
        return path.value
    finally:
        kernel.CloseHandle(ctypes.c_void_p(handle))


HOSTS = {"s4.anilist.co", "lastfm-img.freetls.fastly.net", "cdn.myanimelist.net", "api-cdn.myanimelist.net"}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class HttpsRedirect(urllib.request.HTTPRedirectHandler):
    """Card artwork such as Cover Art Archive redirects to its storage. Only https targets are followed."""
    max_redirections = 3

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlsplit(newurl).scheme != "https":
            return None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


# Decoded width and height, byte limit and mask for each kind of image.
MODES = {"avatar": (64, 64, 512 * 1024, "circle"), "badge": (64, 64, 2 * 1024 * 1024, "circle"),
         "cover": (128, 128, 4 * 1024 * 1024, "rounded"),
         # Anime covers in My list, as rows and as a grid.
         "poster": (160, 240, 2 * 1024 * 1024, "plain")}
# Kinds that come only from the sites an account is connected to.
SITE_ONLY = {"avatar", "poster"}


def fetch(address, mode):
    parsed = urlsplit(address)
    # Account avatars come only from the two account hosts. Card images are the public links sent to Discord.
    if parsed.scheme != "https" or (mode in SITE_ONLY and parsed.netloc not in HOSTS) or not parsed.netloc:
        raise ValueError("Unexpected image host.")
    limit = MODES[mode][2]
    request = urllib.request.Request(address, headers={
        "User-Agent": "mpv-rich-presence (+https://github.com/Sirye8/mpv-rich-presence)",
    })
    opener = urllib.request.build_opener(NoRedirect() if mode in SITE_ONLY else HttpsRedirect())
    with opener.open(request, timeout=6) as response:
        data = response.read(limit + 1)
    if len(data) > limit or not data.startswith((b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF8", b"RIFF")):
        raise ValueError("Unsupported image.")
    return data


def decode(images, pid, mode):
    """The images as raw pixels, one after the other. They all have to be readable."""
    width, height, _, mask = MODES[mode]
    size = width * height * 4
    with tempfile.TemporaryDirectory() as directory:
        sources = []
        for number, data in enumerate(images):
            sources.append(Path(directory) / f"image{number}")
            sources[-1].write_bytes(data)
        output = Path(directory) / "pixels.bgra"
        # Fill the frame without stretching, as Discord crops artwork.
        scale = f"scale={width}:{height}:force_original_aspect_ratio=increase,crop={width}:{height},format=bgra"
        subprocess.run(
            [player_path(int(pid)), "--no-config", "--load-scripts=no", "--no-audio",
             "--no-terminal", "--frames=1", f"--vf={scale}", "--of=rawvideo",
             "--ovc=rawvideo", f"--o={output}", "--", *map(str, sources)],
            timeout=8 + 2 * len(sources), check=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        pixels = bytearray(output.read_bytes())
    if len(pixels) != size * len(images):
        raise ValueError("Unexpected image dimensions.")
    centre, radius = (width - 1) / 2, (width - 1) / 2
    corner = width * 0.1
    notch = width * 0.881
    for y in range(height):
        for x in range(width):
            if mask == "circle":
                outside = (x - centre) ** 2 + (y - centre) ** 2 > radius ** 2
            else:
                dx, dy = max(corner - x, x - (width - 1 - corner), 0), max(corner - y, y - (height - 1 - corner), 0)
                # The panel places the badge over the lower right corner. Cutting its ring here matches Discord,
                # because mpv draws images above the panel's own shapes.
                outside = dx * dx + dy * dy > corner * corner or (
                    mask == "rounded" and (x - notch) ** 2 + (y - notch) ** 2 < (width * 0.2024) ** 2)
            if outside:
                for offset in range((y * width + x) * 4, len(pixels), size):
                    pixels[offset:offset + 4] = b"\0" * 4
    return [bytes(pixels[start:start + size]) for start in range(0, len(pixels), size)]


def main(address, pid, mode="avatar"):
    sys.stdout.buffer.write(decode([fetch(address, mode)], pid, mode)[0])


def covers(pid, *addresses):
    """Several list covers in one go. Each gets a leading 1 and its pixels, or a single 0 when it failed."""
    def attempt(address):
        try:
            return fetch(address, "poster")
        except (OSError, ValueError):
            return None

    with ThreadPoolExecutor(len(addresses)) as pool:
        found = list(pool.map(attempt, addresses))
    images = [data for data in found if data]

    def one_by_one():
        for data in images:
            try:
                yield decode([data], pid, "poster")[0]
            except (OSError, ValueError, subprocess.SubprocessError):
                yield None

    try:
        ready = iter(decode(images, pid, "poster") if images else [])
    except subprocess.TimeoutExpired:
        ready = iter([None] * len(images))  # A busy computer. The panel asks again later.
    except (OSError, ValueError, subprocess.SubprocessError):
        ready = one_by_one()  # One image that cannot be read stops the others.
    for data in found:
        pixels = next(ready) if data else None
        sys.stdout.buffer.write(b"1" + pixels if pixels else b"0")


if __name__ == "__main__":
    if sys.argv[1] == "covers":
        covers(*sys.argv[2:])
    else:
        main(*sys.argv[1:])
