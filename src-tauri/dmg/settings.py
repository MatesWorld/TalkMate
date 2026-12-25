# The installer window, for dmgbuild. It writes the layout itself; Tauri's own
# DMG step scripts Finder, which needs a signed-in desktop. The layout stays in
# tauri.conf.json. Paths are relative to the repository root.
import json

with open("src-tauri/tauri.conf.json", encoding="utf-8") as config:
    layout = json.load(config)["bundle"]["macOS"]["dmg"]

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
format = "UDZO"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = "src-tauri/icons/icon.icns"
background = "src-tauri/" + layout["background"]
window_rect = (
    (200, 120),
    (layout["windowSize"]["width"], layout["windowSize"]["height"]),
)
icon_size = 128
text_size = 16
icon_locations = {
    "TalkMate.app": (layout["appPosition"]["x"], layout["appPosition"]["y"]),
    "Applications": (
        layout["applicationFolderPosition"]["x"],
        layout["applicationFolderPosition"]["y"],
    ),
}
