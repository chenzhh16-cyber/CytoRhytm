"""Build the two-icon Finder window from a stapled app and its Retina artwork."""
from pathlib import Path
import subprocess
import sys

from dmgbuild import build_dmg

app, image, background = map(Path, sys.argv[1:])


def verify_app(mount_point, options):
    # Finder flags such as SetFile -a E can invalidate a drag-installed copy.
    subprocess.run(["codesign", "--verify", "--deep", "--strict", Path(mount_point) / app.name], check=True)


build_dmg(str(image), app.stem, settings={
    "format": "UDZO",
    "filesystem": "HFS+",
    "files": [str(app)],
    "symlinks": {"Applications": "/Applications"},
    "create_hook": verify_app,
    "background": str(background),
    "window_rect": ((180, 150), (640, 360)),
    "icon_size": 106,
    "text_size": 13,
    "icon_locations": {app.name: (164, 209), "Applications": (476, 209)},
})
