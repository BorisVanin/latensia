# dmgbuild settings for the Latensia disk image (used by build-dmg.sh).
#
# dmgbuild writes the Finder window layout straight into the disk's .DS_Store, so Finder is never
# scripted and the values below are stored exactly as written.
#
# Paths come from build-dmg.sh: -D app=... -D icon=...
import os.path

app = defines["app"]

format = "UDZO"
icon = defines["icon"]              # icon of the mounted disk
files = [app]
symlinks = {"Applications": "/Applications"}

default_view = "icon-view"
show_toolbar = False
show_status_bar = False             # stored explicitly: otherwise Finder adds the status bar and
show_pathbar = False                # path bar whenever the user has them on (View menu)
show_sidebar = False
show_tab_view = False
show_icon_preview = False

window_rect = ((200, 120), (560, 348))  # frame: ~320 pt of content under the title bar
icon_size = 128
text_size = 13
icon_locations = {
    os.path.basename(app): (150, 160),
    "Applications": (410, 160),
}
