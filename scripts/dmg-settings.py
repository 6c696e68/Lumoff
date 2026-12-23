# dmgbuild settings for the Lumoff disk image. Used by scripts/make-dmg.sh.
# The icon positions match the arrow in scripts/make-dmg-background.swift.

app = defines["app"]  # noqa: F821

format = "UDZO"
filesystem = "HFS+"

files = [(app, "Lumoff.app")]
symlinks = {"Applications": "/Applications"}

background = defines["background"]  # noqa: F821
default_view = "icon-view"
# Finder can keep its sidebar (about 250 points) and toolbar whatever is set
# below, so both icons stay in the left 520 points of a wider window.
window_rect = ((200, 120), (800, 440))
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False

icon_size = 112
text_size = 13
icon_locations = {
    "Lumoff.app": (180, 170),
    "Applications": (440, 170),
    # Only seen when Finder shows hidden files: keep them out of the way.
    ".background.tiff": (180, 700),
    ".DS_Store": (440, 700),
}
