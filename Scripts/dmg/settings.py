# dmgbuild settings for VC Audio Guard. Paths come from -D stage=… -D art=…
import os

stage = defines["stage"]
art = defines["art"]

format = "UDZO"
filesystem = "HFS+"
size = None

files = [
    os.path.join(stage, "VC Audio Guard.app"),
    os.path.join(stage, "Read Me First.rtf"),
    os.path.join(stage, "Browser Extensions"),
    os.path.join(stage, "Support"),
]
symlinks = {"Applications": "/Applications"}
badge_icon = None

background = os.path.join(art, "background.tiff")
window_rect = ((200, 160), (660, 440))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = "auto"

arrange_by = None
grid_spacing = 100
label_pos = "bottom"
text_size = 12
icon_size = 88

# Finder coordinates: origin top-left, positions are icon centres.
icon_locations = {
    "VC Audio Guard.app": (180, 200),
    "Applications": (480, 200),
    "Read Me First.rtf": (150, 355),
    "Browser Extensions": (330, 355),
    "Support": (510, 355),
}
