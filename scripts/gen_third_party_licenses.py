#!/usr/bin/env python3
"""Generates the third-party notices shown in each app's Acknowledgements:

  - src-tauri/resources/third-party-licenses.txt for the desktop app.
  - ios/Resources/Notices/Rust-LICENSES.txt for the Rust code in the iOS app.
    The other files in that folder are written by hand.

The desktop file inventories everything TalkMate distributes:
  - Rust crates: the runtime dependency closure from `cargo metadata`
    (dev-only and build-only dependencies are excluded).
  - npm packages: the production dependency closure from package.json.
  - Swift packages and bundled/downloaded models: the manual lists below,
    since no manifest captures them.

Licence texts are harvested from each package's own LICENSE/NOTICE files,
deduplicated, and referenced per package. A crate published without them gets
the files its repository has at the commit it was published from, or else the
standard text of the licence it declares, which the notices say. It needs network access and installed npm
packages. Run it again after changing dependencies:

    python3 scripts/gen_third_party_licenses.py
"""

from concurrent.futures import ThreadPoolExecutor
import functools
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_PATH = os.path.join(ROOT, "src-tauri", "resources", "third-party-licenses.txt")
IOS_OUT_PATH = os.path.join(ROOT, "ios", "Resources", "Notices", "Rust-LICENSES.txt")
RAW = "https://raw.githubusercontent.com"

# Git-sourced crates that don't declare `license` in their Cargo.toml.
# Verified manually against their repositories.
LICENSE_OVERRIDES = {
    "rdev": "MIT (fork of Narsil/rdev)",
    "tauri-nspanel": "MIT OR Apache-2.0",
}

# Repositories of crates that don't declare `repository`, from crates.io or the
# workspace they are published from.
REPOSITORY_OVERRIDES = {
    "libappindicator-sys": "https://github.com/tauri-apps/libappindicator-rs",
    "rsqlite-vfs": "https://github.com/Spxg/sqlite-wasm-rs",
    "zune-core": "https://github.com/etemesi254/zune-image",
}

# Licence files that a package and the commit it came from don't have: added to
# the repository later, kept under another name, or the commit isn't recorded.
UPSTREAM_TEXTS = {
    "cesu8": [
        f"{RAW}/emk/cesu8-rs/5630217b20e87fb4713d5b333f5368d6a176243b/COPYRIGHT-RUST.txt",
    ],
    "fax": [f"{RAW}/pdf-rs/fax/8abb1ad8763cf83b933115be73b6401e565ede81/LICENSE"],
    "fax_derive": [f"{RAW}/pdf-rs/fax/8abb1ad8763cf83b933115be73b6401e565ede81/LICENSE"],
    "malloc_buf": [
        f"{RAW}/SSheldon/malloc_buf/d9a3e539642bd90e07df458d226b19cdfa606863/LICENSE",
    ],
    "r-efi": [f"{RAW}/r-efi/r-efi/97b55bed1c2c91dcbf787674849f05337ff80b33/AUTHORS"],
    "realfft": [
        f"{RAW}/HEnquist/realfft/9fdcf59c60c7ecacbf75774d378a068811a2e6ea/LICENSE",
    ],
    "rustls-platform-verifier-android": [
        f"{RAW}/rustls/rustls-platform-verifier/f9ec702b7353b4a483eb26543f6aa379f62f5a71/{name}"
        for name in ("LICENSE-MIT", "LICENSE-APACHE")
    ],
    **dict.fromkeys(
        [
            f"@tauri-apps/plugin-{name}"
            for name in ("clipboard-manager", "opener", "os", "process", "updater")
        ],
        [
            f"{RAW}/tauri-apps/plugins-workspace/e9f90cf8ff69a04b7fff4cb86829174a0e62a075/{name}"
            for name in ("LICENSE_MIT", "LICENSE_APACHE-2.0")
        ],
    ),
    **dict.fromkeys(
        ("winapi-i686-pc-windows-gnu", "winapi-x86_64-pc-windows-gnu"),
        [
            f"{RAW}/retep998/winapi-rs/fa4e2c5a6dc495c71e6031bdde2e52870ebf6fdf/{name}"
            for name in ("LICENSE-MIT", "LICENSE-APACHE")
        ],
    ),
}

# The licences to give the standard text of, in order of preference, when a
# package has no full copy of the one it declares. Apache's needs no filling in.
STANDARD_LICENCES = ("Apache-2.0", "MIT", "MPL-2.0")

# Wording that only a full licence text has, rather than a page of links to one.
FULL_TEXT = re.compile(
    "|".join(
        words.replace(" ", r"\s+")
        for words in (
            "Permission is hereby granted, free of charge",
            "Permission to use, copy, modify",
            "TERMS AND CONDITIONS FOR USE, REPRODUCTION",
            "Redistribution and use in source",
            "Each Contributor hereby grants You",
            "Altered source versions must be plainly marked",
            "This is free and unencumbered software",
            "Community Data License Agreement",
            "Statement of Purpose",
            "PERMISSION & CONDITIONS",
            "UNICODE LICENSE V3",
        )
    ),
    re.IGNORECASE,
)

# The standard library is compiled into both apps, but is not a package.
RUST_STD = (
    "Rust standard library",
    "https://github.com/rust-lang/rust",
    "MIT OR Apache-2.0",
    "Copyright (c) The Rust Project Contributors.",
    [f"{RAW}/rust-lang/rust/1.101.0/{name}" for name in ("LICENSE-MIT", "LICENSE-APACHE")],
)

# Swift packages linked on macOS (see server/native/swift/fluidaudio-shim), the
# models TalkMate bundles or downloads, and the drawings, sounds and code copied
# into the app. No manifest walk covers these. Each ends with where to read its
# licence text, a file here or an address, unless its note already says.
MANUAL_ENTRIES = [
    (
        "LibriSpeech (bundled provider benchmark speech)",
        "https://www.openslr.org/12",
        "CC BY 4.0 (https://creativecommons.org/licenses/by/4.0/)",
        "Vassil Panayotov, Guoguo Chen, Daniel Povey, Sanjeev Khudanpur. "
        "Utterances 1272-135031-0012, 1272-128104-0000, 1272-128104-0002; "
        "converted from FLAC to PCM WAV without changing the speech.",
    ),
    (
        "FluidAudio (Swift package, macOS)",
        "https://github.com/FluidInference/FluidAudio",
        "Apache-2.0",
        "On-device speech recognition engine. Copyright FluidInference contributors.",
        ["ios/Resources/Notices/FluidAudio-LICENSE.txt"],
    ),
    (
        "wordfreq English word frequencies (Vocabulary)",
        "https://github.com/rspeer/wordfreq",
        "CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/)",
        "Robyn Speer, wordfreq 3.1.1. TalkMate keeps the 20,000 most frequent "
        "English words, letters and apostrophes only.",
    ),
    (
        "Fluent UI System Icons (app icons)",
        "https://github.com/microsoft/fluentui-system-icons",
        "MIT",
        "Copyright (c) 2020 Microsoft Corporation. The icon drawings in "
        "src/components/icons/glyphs.ts.",
        [f"{RAW}/microsoft/fluentui-system-icons/06f559c29c761ca979894d07a14b3a44c94a24d1/LICENSE"],
    ),
    (
        "Iconoir (app icons)",
        "https://github.com/iconoir-icons/iconoir",
        "MIT",
        "Copyright (c) 2021 Luca Burgio. The book, undo and refresh icons.",
        [f"{RAW}/iconoir-icons/iconoir/7f3b481b874cdd864d81274ac0b6532403b1a0ff/LICENSE"],
    ),
    (
        "Phosphor Icons (app icons)",
        "https://github.com/phosphor-icons/core",
        "MIT",
        "Copyright (c) 2023 Phosphor Icons. The toggle icon.",
        [f"{RAW}/phosphor-icons/core/6cb9423c66c49cb5d3cb420a66837c9e96d5491b/LICENSE"],
    ),
    (
        "Lucide (app icons)",
        "https://github.com/lucide-icons/lucide",
        "ISC",
        "Copyright (c) for portions of Lucide are held by Cole Bemis 2013-2023 "
        "as part of Feather (MIT). All other copyright (c) for Lucide are held "
        "by Lucide Contributors 2025. The copy, log out, devices and image icons.",
        [f"{RAW}/lucide-icons/lucide/867c0581af76d38ce1da2940fa5d5e182bf1883f/LICENSE"],
    ),
    (
        "Hex (dictation rules and audio)",
        "https://github.com/anomalyco/hex",
        "MIT",
        "Copyright (c) 2026 Christopher Langton. TalkMate uses dictation rules "
        "and audio code adapted from Hex. HEX_SOURCES.md lists the files and commits.",
        ["ios/Resources/Notices/Hex-LICENSE.txt"],
    ),
    (
        "Handy (app code and the Pop sounds)",
        "https://github.com/cjpais/Handy",
        "MIT",
        "Copyright (c) 2025 CJ Pais. TalkMate includes code from Handy, and its "
        "pop_start.wav and pop_stop.wav unchanged.",
        ["src-tauri/THIRD-PARTY-LICENSES/handy-LICENSE"],
    ),
    (
        "Fluid Speech Pro by FluidVoice (speech recognition model)",
        "https://huggingface.co/FluidVoice-Labs/fluid-speech-pro",
        "CC BY 4.0 (https://creativecommons.org/licenses/by/4.0/)",
        "Copyright (c) 2026 FluidVoice. Built on NVIDIA Parakeet TDT 0.6B v3 "
        "(CC BY 4.0, NVIDIA Corporation) and Moondream Parakeet Ultra "
        "(CC BY 4.0, Moondream). TalkMate converts it to an 8-bit Core ML package "
        "for macOS, with the audio preprocessor from FluidInference's Parakeet TDT "
        "0.6B v3 Core ML package (CC BY 4.0), and to a Q8_0 GGUF for Windows and "
        "Linux in the layout of Handy's Parakeet Ultra GGUF (CC BY 4.0).",
    ),
    (
        "Cohere Transcribe 2 and Cohere Transcribe 2 Nano by Cohere Labs "
        "(speech recognition models)",
        "https://huggingface.co/CohereLabs/cohere-transcribe-2.0",
        "Apache-2.0",
        "Copyright Cohere Labs. Downloaded as the Q8_0 GGUF conversions from "
        "https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf and "
        "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf. "
        "For the full model, TalkMate builds an English vocabulary decoder locally "
        "using Diarize Context v2.3 (Apache-2.0) from "
        "https://huggingface.co/diarize-io/cohere-transcribe-2.0-context-lora.",
    ),
    (
        "Qwen3-ASR 1.7B (speech recognition model)",
        "https://huggingface.co/Qwen/Qwen3-ASR-1.7B",
        "Apache-2.0",
        "Copyright Alibaba Cloud (Qwen team). Downloaded as the Q8_0 GGUF "
        "conversion from https://huggingface.co/handy-computer/Qwen3-ASR-1.7B-gguf.",
    ),
    (
        "Rumble 2 Flash by Reson8 (speech recognition model, optional)",
        "https://huggingface.co/Reson8/Rumble-2-Flash",
        "Apache-2.0",
        "Copyright Reson8. A fine-tune of Qwen3-ASR 0.6B (Apache-2.0, Alibaba "
        "Cloud). Downloaded as TalkMate's Q8_0 GGUF conversion from "
        "https://huggingface.co/TalkMate/rumble-2-flash-gguf.",
    ),
    (
        "MiniDictate 01 by MiniDictate contributors (text cleanup model)",
        "https://huggingface.co/woahdae/s1-mini-minidictate-01-GGUF",
        "Apache-2.0 with S1-mini's naming term",
        "A fine-tune of “S1-mini” by “Superwhisper” (Copyright 2026 Superwhisper), "
        "based on Qwen3-0.6B (Apache-2.0, Copyright 2024 Alibaba Cloud). Licence requires "
        "keeping the name “S1-mini” by “Superwhisper” with that exact capitalization. "
        "Downloaded unmodified as its Q4_K_M GGUF build.",
    ),
    (
        "S1-mini by Superwhisper (text cleanup model, optional)",
        "https://huggingface.co/superwhisper/s1-mini-GGUF",
        "Apache-2.0",
        "Based on Qwen3-0.6B (Apache-2.0). Licence requires keeping the name "
        "“S1-mini” by “Superwhisper” with that exact capitalization.",
    ),
    (
        "S1-ASR-Cleanup by Daniel Rosehill (text cleanup model, optional)",
        "https://huggingface.co/danielrosehill/S1-ASR-Cleanup",
        "Apache-2.0",
        "A fine-tune of S1-mini by Superwhisper, based on Qwen3-0.6B (Apache-2.0). "
        "Licence requires keeping the name “S1-mini” by “Superwhisper” with that "
        "exact capitalization. Downloaded as its Q4_K_M GGUF build.",
    ),
    (
        "Emberon-2 by Promethic Labs (text cleanup model, optional)",
        "https://huggingface.co/PromethicLabs/Emberon-2",
        "LFM Open License v1.0 (https://www.liquid.ai/lfm-license)",
        "A dictation-cleanup fine-tune of LFM2.5-350M (Copyright © Liquid AI), "
        "modified by Promethic Labs (Modifications © 2026 Promethic Labs). "
        "Downloaded unmodified as its Q4_K_M GGUF build.",
    ),
    (
        "Silero VAD v6.2 (voice activity detection model, bundled)",
        "https://github.com/snakers4/silero-vad",
        "MIT",
        "Copyright Silero Team. Bundled as the transcribe.cpp GGUF conversion "
        "(https://huggingface.co/handy-computer/silero-vad-v6.2-gguf).",
        ["src-tauri/vendor/transcribe-cpp-sys/src/third_party/silero_vad/LICENSE"],
    ),
]

LICENSE_GLOBS = ("LICENSE*", "LICENCE*", "COPYING*", "NOTICE*", "LICENSES/*")

# The names to try in a repository, which can't be listed without an account.
LICENSE_NAMES = ("LICENSE", "LICENSE.md", "LICENSE.txt", "LICENSE-MIT",
                 "LICENSE-APACHE", "LICENSE-ZLIB",
                 "LICENSE-Apache-2.0_WITH_LLVM-exception", "COPYING", "NOTICE")


def package_texts(pkg_dir):
    texts = []
    for path in license_files(pkg_dir):
        with open(path, encoding="utf-8", errors="replace") as f:
            texts.append(f.read())
    return texts


def has_full_text(texts):
    return any(FULL_TEXT.search(text) for text in texts)


@functools.lru_cache(maxsize=None)
def fetch(url):
    """The text at an address, or None when there is none."""
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            return response.read().decode("utf-8", errors="replace").replace("\r\n", "\n")
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def read_text(source):
    """A licence text from an address or a file in this repository."""
    if source.startswith("https://"):
        text = fetch(source)
        if text is None:
            sys.exit(f"ERROR: no licence text at {source}")
        return text
    with open(os.path.join(ROOT, source), encoding="utf-8") as f:
        return f.read()


def published_urls(repo, pkg_dir):
    """Where a crate's repository may keep licence files, at the commit it came from."""
    info_path = os.path.join(pkg_dir, ".cargo_vcs_info.json")
    match = re.match(r"https?://github\.com/([^/]+/[^/]+?)(?:\.git)?(?:/|$)", repo)
    if not match or not os.path.exists(info_path):
        return []
    with open(info_path, encoding="utf-8") as f:
        info = json.load(f)
    base = f"{RAW}/{match[1]}/{info['git']['sha1']}"
    folders = dict.fromkeys([base, f"{base}/{info.get('path_in_vcs', '')}".rstrip("/")])
    return [f"{folder}/{name}" for folder in folders for name in LICENSE_NAMES]


def published_texts(repo, pkg_dir):
    texts = map(fetch, published_urls(repo, pkg_dir))
    # A link in the repository reads as the short path it points to.
    return [text for text in texts if text and len(text) > 200]


def license_files(pkg_dir):
    """Unique licence/notice file paths in a package directory."""
    found = {}
    for pattern in LICENSE_GLOBS:
        for case in (pattern, pattern.lower(), pattern.capitalize()):
            for path in glob.glob(os.path.join(pkg_dir, case)):
                if os.path.isfile(path):
                    found[os.path.normcase(path)] = path
    return sorted(found.values())


def rust_entries(folder, target=None):
    """(name, version, licence, repo, dir, authors) for the runtime crate closure.

    With a target, only what is linked for it: macros run in the compiler, so
    they and what they use are left out.
    """
    cwd = os.path.join(ROOT, folder)
    command = ["cargo", "metadata", "--format-version", "1", "--locked", "--quiet"]
    meta = json.loads(subprocess.check_output(command, cwd=cwd))
    packages = {p["id"]: p for p in meta["packages"]}
    nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
    root = meta["resolve"]["root"]

    seen = set()

    def walk(pkg_id):
        if pkg_id in seen:
            return
        seen.add(pkg_id)
        for dep in nodes[pkg_id]["deps"]:
            # kind None is a normal dependency; "dev" and "build" are not shipped.
            if any(k.get("kind") is None for k in dep["dep_kinds"]):
                walk(dep["pkg"])

    walk(root)
    seen.discard(root)
    if target:
        # `cargo metadata` counts features that only a dev or build step turns on.
        tree = subprocess.check_output(
            ["cargo", "tree", "--locked", "--quiet", "--target", target,
             "--edges", "normal,no-proc-macro", "--prefix", "none", "--format", "{p}"],
            cwd=cwd, encoding="utf-8",
        )
        linked = {tuple(line.split()[:2]) for line in tree.splitlines() if line}
        seen = {i for i in seen if (packages[i]["name"], "v" + packages[i]["version"]) in linked}

    entries = []
    for pkg_id in seen:
        pkg = packages[pkg_id]
        # The shared core is part of TalkMate. Its dependencies still ship.
        if pkg["name"] == "talkmate-core":
            continue
        licence = pkg.get("license") or LICENSE_OVERRIDES.get(pkg["name"], "UNKNOWN")
        entries.append(
            (
                pkg["name"],
                pkg["version"],
                licence,
                pkg.get("repository") or REPOSITORY_OVERRIDES.get(pkg["name"], ""),
                os.path.dirname(pkg["manifest_path"]),
                [re.sub(r"\s*<.*", "", author) for author in pkg["authors"]],
            )
        )
    return sorted(entries)


def npm_entries():
    """(name, version, licence, repo, dir, authors) for the production npm closure."""
    manifest = json.load(open(os.path.join(ROOT, "package.json"), encoding="utf-8"))
    stack = list(manifest["dependencies"])
    entries = {}
    while stack:
        name = stack.pop()
        if name in entries:
            continue
        pkg_dir = os.path.join(ROOT, "node_modules", name)
        pkg_path = os.path.join(pkg_dir, "package.json")
        if not os.path.exists(pkg_path):
            sys.exit(f"ERROR: {name} is not installed; run bun install.")
        pkg = json.load(open(pkg_path, encoding="utf-8"))
        repo = pkg.get("repository")
        if isinstance(repo, dict):
            repo = repo.get("url", "")
        entries[name] = (
            name,
            pkg.get("version", "?"),
            pkg.get("license", "UNKNOWN"),
            repo or "",
            pkg_dir,
            [],
        )
        stack.extend(pkg.get("dependencies", {}))
    return sorted(entries.values())


def write_notices(path, intro, manual_title, manual_entries, sections):
    # Fetched side by side here, then read from the cache in order below.
    urls = {
        url
        for _, entries in sections
        for _, _, _, repo, pkg_dir, _ in entries
        if not has_full_text(package_texts(pkg_dir))
        for url in published_urls(repo, pkg_dir)
    }
    with ThreadPoolExecutor(24) as pool:
        list(pool.map(fetch, urls))

    texts = {}  # sha256 -> (index, text)
    missing = []

    def refs(found):
        """The numbers of these texts, as the entries name them."""
        numbers = set()
        for text in found:
            text = "\n".join(line.rstrip() for line in text.strip().split("\n"))
            digest = hashlib.sha256(text.encode()).hexdigest()
            numbers.add(texts.setdefault(digest, (len(texts) + 1, text))[0])
        return "texts " + ", ".join(f"#{n}" for n in sorted(numbers))

    def package_note(name, version, licence, repo, pkg_dir, authors):
        found = package_texts(pkg_dir)
        for more in (
            lambda: published_texts(repo, pkg_dir),
            lambda: [read_text(url) for url in UPSTREAM_TEXTS.get(name, [])],
        ):
            if not has_full_text(found):
                found += more()
        if has_full_text(found):
            return refs(found)
        standard = next((s for s in STANDARD_LICENCES if s in licence), None)
        if not standard:
            missing.append(f"{name} {version}")
            return ""
        found.append(read_text(f"{RAW}/spdx/license-list-data/v3.27.0/text/{standard}.txt"))
        note = f"{refs(found)}; standard {standard} text, as its authors publish no full copy"
        return note + (f"; authors: {', '.join(authors)}" if authors else "")

    out = [*intro, "", f"{'=' * 8} {manual_title} {'=' * 8}", ""]
    for name, url, licence, note, *sources in manual_entries:
        ref_note = f" ({refs(map(read_text, sources[0]))})" if sources else ""
        out.append(f"{name} — {licence}{ref_note} — {url}")
        out.append(f"  {note}")
    out.append("")
    for title, entries in sections:
        out += [f"{'=' * 8} {title} {'=' * 8}", ""]
        for name, version, licence, repo, pkg_dir, authors in entries:
            note = package_note(name, version, licence, repo, pkg_dir, authors)
            repo_note = f" — {repo}" if repo else ""
            out.append(f"{name} {version} — {licence} ({note}){repo_note}")
        out.append("")
    if missing:
        sys.exit("ERROR: find a licence text for " + ", ".join(missing))

    out.append(f"{'=' * 8} LICENCE TEXTS {'=' * 8}")
    out.append("")
    for index, text in texts.values():
        out.append(f"{'-' * 8} [#{index}] {'-' * 8}")
        out.append(text)
        out.append("")

    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out).rstrip() + "\n")
    size = os.path.getsize(path) // 1024
    print(f"wrote {os.path.relpath(path, ROOT)} ({size} KB, {len(texts)} unique texts)")


def main():
    write_notices(
        OUT_PATH,
        [
            "TalkMate — Third-Party Software Notices",
            "",
            "The third-party software, models and data below keep their own licences.",
            "Numbered references point to the licence texts at the end of this file.",
        ],
        "MODELS & ENGINES",
        [*MANUAL_ENTRIES, RUST_STD],
        [("RUST CRATES", rust_entries("src-tauri")), ("NPM PACKAGES", npm_entries())],
    )
    write_notices(
        IOS_OUT_PATH,
        [
            "Rust code in TalkMate for iPhone and iPad",
            "",
            "The text rules TalkMate shares with its desktop app use the software below.",
            "Numbered references point to the licence texts at the end of this file.",
        ],
        "STANDARD LIBRARY",
        [RUST_STD],
        [("RUST CRATES", rust_entries("ios/Bridge", "aarch64-apple-ios"))],
    )


if __name__ == "__main__":
    main()
