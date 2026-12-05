"""Finder settings for the LEO Deck distribution image."""

import json
from pathlib import Path


stage = Path(defines["stage"])
artwork = Path(defines["artwork"])
with (artwork / "layout.json").open() as layout_file:
    layout = json.load(layout_file)

format = "UDZO"
filesystem = "HFS+"
files = [str(stage / name) for name in ("LEO Deck.app", "LICENSE", "NOTICE")]
symlinks = {"Applications": "/Applications"}
hide = ["LICENSE", "NOTICE"]

background = str(artwork / "background.tiff")
# Finder counts the title bar in these bounds. Keep the complete artwork visible.
window_rect = ((120, 120), (layout["width"], layout["height"] + 34))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
text_size = 12
icon_size = layout["iconSize"]
icon_locations = {name: tuple(location) for name, location in layout["icons"].items()}
