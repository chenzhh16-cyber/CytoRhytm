"""Build the two-icon Finder window from a stapled app and its Retina artwork."""
from pathlib import Path
import sys

from dmgbuild import build_dmg

app, image, background = map(Path, sys.argv[1:])
build_dmg(str(image), app.stem, settings={
    "format": "UDZO",
    "filesystem": "HFS+",
    "files": [str(app)],
    "symlinks": {"Applications": "/Applications"},
    "hide_extensions": [app.name],
    "background": str(background),
    "window_rect": ((180, 150), (640, 360)),
    "icon_size": 106,
    "text_size": 13,
    "icon_locations": {app.name: (164, 209), "Applications": (476, 209)},
})
