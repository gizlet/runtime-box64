"""Pinned upstream source archives for io.gizlet.runtime-box64 (SHA-256 verified)."""

load("@gizlet_os//third_party:pinned_files.bzl", "pinned_files_extension")

BOX64_VERSION = "0.4.4"
BOX64_ARCHIVE = "box64-0.4.4.tar.gz"
BOX64_URL = "https://github.com/ptitSeb/box64/archive/refs/tags/v" + BOX64_VERSION + ".tar.gz"
BOX64_SHA256 = "99c6de4f509e46ab1de15df740d0e0ea338a7790efa3f67510dfbb975cc24029"

SDL2_VERSION = "2.32.10"
SDL2_ARCHIVE = "SDL2-2.32.10.tar.gz"
SDL2_URL = "https://github.com/libsdl-org/SDL/releases/download/release-2.32.10/" + SDL2_ARCHIVE
SDL2_SHA256 = "5f5993c530f084535c65a6879e9b26ad441169b3e25d789d83287040a9ca5165"

upstream = pinned_files_extension(
    name = "upstream",
    files = {
        BOX64_ARCHIVE: [BOX64_URL, BOX64_SHA256],
        SDL2_ARCHIVE: [SDL2_URL, SDL2_SHA256],
    },
    doc = "Provides SHA-256 pinned Box64 0.4.4 and Runtime 1 SDL2 2.32.10 source archives.",
)
