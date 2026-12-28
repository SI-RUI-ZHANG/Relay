# Settings for dmgbuild. Positions match Packaging/Installer.swift.
app = defines["app"]
format = "UDZO"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = app + "/Contents/Resources/Relay.icns"
background = defines["background"]
window_rect = ((240, 180), (560, 332))
icon_locations = {"Relay Preview.app": (132, 138), "Applications": (428, 138)}
icon_size = 96
text_size = 13
