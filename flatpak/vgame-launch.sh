#!/bin/sh
# Launch wrapper for the Flatpak build.
# Each vgame example game loads resources from a relative "resources/" path,
# so we cd to the install directory before executing the binary.
# The game name is passed as the first argument.
GAME="$1"
shift
cd "/app/share/zigvectorgames/${GAME}"
exec "/app/bin/${GAME}" "$@"