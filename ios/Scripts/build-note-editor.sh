#!/bin/bash
# Rebuilds Resources/NoteEditor/index.html, the Notes editor's page, from NoteEditor/. The built
# page is checked in, so this only needs running after NoteEditor/ changes. Needs bun.
set -euo pipefail
cd "$(dirname "$0")/../NoteEditor"
bun install --frozen-lockfile
bun build.js
