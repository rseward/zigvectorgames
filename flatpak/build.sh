#!/bin/bash
# flatpak/build.sh — Build and optionally install the zigvectorgames Flatpak
#
# This flatpak packages all five sample games (VecPong, VecLander, VecInvaders,
# VecTetris, VecBlackhole) as a single application with separate desktop entries.
#
# Usage:
#   ./flatpak/build.sh                     Build and install for the current user
#   ./flatpak/build.sh --update            Rebuild and update an existing install in place
#   ./flatpak/build.sh --build             Build only (don't install)
#   ./flatpak/build.sh --run GAME=NAME     Build, install, and run a specific game
#   ./flatpak/build.sh --repo DIR          Build into an OSTree repo at DIR
#   ./flatpak/build.sh --arch ARCH         Target arch (x86_64 or aarch64, default: host arch)
#   ./flatpak/build.sh --clean             Remove build directory and start fresh
#   ./flatpak/build.sh --help              Show this help
#
# Prerequisites:
#   flatpak installed
#   For x86_64:  org.freedesktop.{Platform,Sdk}//25.08 installed (x86_64)
#   For aarch64: org.freedesktop.{Platform,Sdk}//25.08 installed (aarch64)
#   (the script will attempt to install missing runtimes automatically)
#
# Multi-arch builds:
#   To build for aarch64 (e.g. Raspberry Pi 500+) on an x86_64 host:
#     ./flatpak/build.sh --arch aarch64
#   This requires the aarch64 runtime+SDK and QEMU binfmt support
#   (transparently handled by flatpak on most modern distros).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_ID="io.github.rseward.zigvectorgames"
MANIFEST="$SCRIPT_DIR/${APP_ID}.yml"
BUILD_DIR="$PROJECT_ROOT/flatpak-build"
REPO_DIR_DEFAULT="$PROJECT_ROOT/flatpak-repo"
RUNTIME_VER="25.08"
ARCH="$(uname -m)"

# Sample games to build and package
GAMES="vecpong veclander vecinvaders vectetris vecblackhole"

ACTION="install"
REPO_DIR=""
CLEAN=0
RUN_GAME=""

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --build       Build only (don't install)"
    echo "  --install     Build and install for current user (default)"
    echo "  --update      Rebuild and update an existing install in place"
    echo "  --run GAME    Build, install, and run the specified game"
    echo "  --repo DIR    Build into an OSTree repository at DIR"
    echo "  --arch ARCH   Target architecture (x86_64 or aarch64, default: $(uname -m))"
    echo "  --clean       Remove build directory before building"
    echo "  --help, -h    Show this help"
    echo ""
    echo "Available games for --run: ${GAMES}"
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --build)    ACTION="build"; shift ;;
        --install)  ACTION="install"; shift ;;
        --update)   ACTION="update"; shift ;;
        --run)      ACTION="run"; shift; RUN_GAME="$1"; shift ;;
        --repo)     ACTION="repo"; shift; REPO_DIR="$1"; shift ;;
        --arch)     shift; ARCH="$1"; shift ;;
        --clean)    CLEAN=1; shift ;;
        --help|-h)  usage ;;
        *)          echo "Unknown option: $1"; usage ;;
    esac
done

[ -z "$REPO_DIR" ] && REPO_DIR="$REPO_DIR_DEFAULT"

# ── Verify prerequisites ──────────────────────────────────────────

if ! command -v flatpak &>/dev/null; then
    echo "ERROR: flatpak is not installed."
    exit 1
fi

# Ensure a user-level flathub remote exists
if ! flatpak remotes --user 2>/dev/null | grep -q "flathub"; then
    echo "Adding user-level flathub remote..."
    flatpak remote-add --user flathub \
        https://flathub.org/repo/flathub.flatpakrepo 2>/dev/null || true
fi

# Ensure runtimes are installed for the target arch
ensure_runtime() {
    local ref="$1"
    if ! flatpak list --user --arch="$ARCH" 2>/dev/null | grep -q "${ref%%//*}.*${RUNTIME_VER}"; then
        echo "Installing ${ref} (${ARCH})..."
        flatpak install --user -y flathub --arch="$ARCH" "$ref"
    fi
}

echo "Checking Flatpak runtimes for ${ARCH}..."
ensure_runtime "org.freedesktop.Platform//${RUNTIME_VER}"
ensure_runtime "org.freedesktop.Sdk//${RUNTIME_VER}"

# ── Clean if requested ────────────────────────────────────────────

if [ "$CLEAN" -eq 1 ]; then
    echo "Cleaning build directory and Zig caches..."
    rm -rf "$BUILD_DIR"
    rm -rf "$PROJECT_ROOT/.zig-cache"
    for game in $GAMES; do
        rm -rf "$PROJECT_ROOT/examples/$game/.zig-cache" 2>/dev/null || true
    done
fi

# ── Download Zig toolchain for the target arch ────────────────────

ZIG_VER="0.15.2"
ZIG_DIR="/tmp/zig-${ARCH}-${ZIG_VER}"

if [ ! -d "$ZIG_DIR" ] || [ ! -x "$ZIG_DIR/zig" ]; then
    ZIG_URL="https://ziglang.org/download/${ZIG_VER}/zig-${ARCH}-linux-${ZIG_VER}.tar.xz"
    echo "Downloading Zig ${ZIG_VER} for ${ARCH}..."
    curl -sL -o "/tmp/zig-${ARCH}.tar.xz" "$ZIG_URL"
    mkdir -p "$ZIG_DIR"
    tar xf "/tmp/zig-${ARCH}.tar.xz" -C /tmp
    # The tarball extracts to zig-${ARCH}-linux-${ZIG_VER}/
    mv "/tmp/zig-${ARCH}-linux-${ZIG_VER}"/* "$ZIG_DIR/" 2>/dev/null || true
    rm -rf "/tmp/zig-${ARCH}-linux-${ZIG_VER}"
fi

echo "Zig toolchain: $ZIG_DIR/zig ($("$ZIG_DIR/zig" version))"

# ── Build ─────────────────────────────────────────────────────────

echo "Building ${APP_ID} for ${ARCH}..."

# Step 1: Initialize the build directory with the SDK
rm -rf "$BUILD_DIR"
flatpak build-init --arch="$ARCH" \
    "$BUILD_DIR" "$APP_ID" \
    "org.freedesktop.Sdk" "org.freedesktop.Platform" "$RUNTIME_VER"

# Step 2: Install Zig toolchain into the build directory's /app/opt
mkdir -p "$BUILD_DIR/files/opt/zig"
cp -r "$ZIG_DIR"/* "$BUILD_DIR/files/opt/zig/"
chmod a+x "$BUILD_DIR/files/opt/zig/zig"

# Step 2.5: Clean Zig build caches to prevent stale host-built artifacts
# from being reused inside the flatpak sandbox.
echo "Cleaning Zig caches for sandbox build..."
rm -rf "$PROJECT_ROOT/.zig-cache"
for game in $GAMES; do
    rm -rf "$PROJECT_ROOT/examples/$game/.zig-cache" 2>/dev/null || true
done

# Step 3: Build vgame platform and all sample games inside the flatpak sandbox
#   --share=network is required because build.zig.zon fetches the raylib-zig
#   dependency from git.
echo "Compiling vgame platform..."
flatpak build \
    --filesystem="$PROJECT_ROOT" \
    --share=network \
    --env=PATH=/app/opt/zig:/usr/bin:/bin \
    "$BUILD_DIR" \
    sh -c 'cd "'"$PROJECT_ROOT"'" && zig build -Dlinux_display_backend=both' 2>&1 | grep -v "^ld.lld: warning:" || true

for game in $GAMES; do
    echo "Compiling ${game}..."
    flatpak build \
        --filesystem="$PROJECT_ROOT" \
        --share=network \
        --env=PATH=/app/opt/zig:/usr/bin:/bin \
        "$BUILD_DIR" \
        sh -c 'cd "'"$PROJECT_ROOT"'/examples/'"$game"'" && zig build -Dlinux_display_backend=both --release=fast' 2>&1 | grep -v "^ld.lld: warning:" || true
done

# Step 4: Install files into the build directory
echo "Installing files..."
mkdir -p "$BUILD_DIR/files/bin"

# Install launch wrapper
cp "$SCRIPT_DIR/vgame-launch.sh" "$BUILD_DIR/files/bin/vgame-launch"
chmod +x "$BUILD_DIR/files/bin/vgame-launch"

# Install each game binary and its resources
for game in $GAMES; do
    cp "$PROJECT_ROOT/examples/$game/zig-out/bin/$game" "$BUILD_DIR/files/bin/$game"

    # Create the game's share directory
    mkdir -p "$BUILD_DIR/files/share/zigvectorgames/$game"

    # Copy resources if they exist
    if [ -d "$PROJECT_ROOT/examples/$game/resources" ]; then
        mkdir -p "$BUILD_DIR/files/share/zigvectorgames/$game/resources"
        cp "$PROJECT_ROOT"/examples/$game/resources/* \
           "$BUILD_DIR/files/share/zigvectorgames/$game/resources/"
    fi

    # Install desktop entry
    mkdir -p "$BUILD_DIR/files/share/applications"
    cp "$SCRIPT_DIR/io.github.rseward.zigvectorgames.${game}.desktop" \
       "$BUILD_DIR/files/share/applications/"
done

# Install icons
mkdir -p "$BUILD_DIR/files/share/icons/hicolor/128x128/apps"
mkdir -p "$BUILD_DIR/files/share/icons/hicolor/256x256/apps"
cp "$SCRIPT_DIR/io.github.rseward.zigvectorgames.png" \
   "$BUILD_DIR/files/share/icons/hicolor/128x128/apps/io.github.rseward.zigvectorgames.png"
cp "$SCRIPT_DIR/io.github.rseward.zigvectorgames-256.png" \
   "$BUILD_DIR/files/share/icons/hicolor/256x256/apps/io.github.rseward.zigvectorgames.png"

# Install AppStream metainfo
mkdir -p "$BUILD_DIR/files/share/metainfo"
cp "$SCRIPT_DIR/io.github.rseward.zigvectorgames.metainfo.xml" \
   "$BUILD_DIR/files/share/metainfo/"

# Step 5: Finalize the build with permissions
echo "Finalizing..."
flatpak build-finish \
    --socket=wayland \
    --socket=fallback-x11 \
    --share=ipc \
    --socket=pulseaudio \
    --device=all \
    --command=vgame-launch \
    "$BUILD_DIR"

# Step 6: Export to OSTree repository (GPG-signed if a key is available)
echo "Exporting to repository..."
GPG_SIGN_ARGS=""
# Look for an existing flatpak signing key
GPG_KEY=$(gpg --list-secret-keys --keyid-format=long 2>/dev/null \
    | grep -A1 "flatpak@bluestone-consulting.com" 2>/dev/null \
    | grep -o '[A-F0-9]\{16\}' | head -1 || true)
if [ -n "$GPG_KEY" ]; then
    echo "Signing export with GPG key: $GPG_KEY"
    GPG_SIGN_ARGS="--gpg-sign=$GPG_KEY"
fi
flatpak build-export $GPG_SIGN_ARGS "$REPO_DIR" "$BUILD_DIR" 2>&1 | grep -E "^Commit:|^Error:" || true

# ── Post-build action ─────────────────────────────────────────────

REMOTE_NAME="zigvectorgames-local"

case "$ACTION" in
    build)
        echo ""
        echo "Build complete."
        echo "  Build dir: $BUILD_DIR"
        echo "  Repo:      $REPO_DIR"
        echo ""
        echo "To install: $0 --install"
        ;;
    install)
        echo "Installing for current user (${ARCH})..."
        # Remove old app and remote if they exist, then add fresh
        flatpak uninstall --user -y "$APP_ID" 2>/dev/null || true
        flatpak remote-delete --user --force "$REMOTE_NAME" 2>/dev/null || true
        flatpak remote-add --user --no-gpg-verify "$REMOTE_NAME" "$REPO_DIR"
        flatpak install --user -y --arch="$ARCH" "$REMOTE_NAME" "$APP_ID"
        echo "Installed. Games available:"
        for game in $GAMES; do
            echo "  flatpak run ${APP_ID} ${game}"
        done
        ;;
    update)
        echo "Updating existing install (${ARCH})..."
        # If the app isn't installed yet, fall back to a fresh install
        if ! flatpak list --user --arch="$ARCH" 2>/dev/null | grep -q "$APP_ID"; then
            echo "App not installed — performing fresh install..."
            flatpak uninstall --user -y "$APP_ID" 2>/dev/null || true
            flatpak remote-delete --user --force "$REMOTE_NAME" 2>/dev/null || true
            flatpak remote-add --user --no-gpg-verify "$REMOTE_NAME" "$REPO_DIR"
            flatpak install --user -y --arch="$ARCH" "$REMOTE_NAME" "$APP_ID"
        else
            # Re-add the remote so flatpak sees the latest OSTree commit,
            # then update the app in place (no uninstall needed).
            flatpak remote-delete --user --force "$REMOTE_NAME" 2>/dev/null || true
            flatpak remote-add --user --no-gpg-verify "$REMOTE_NAME" "$REPO_DIR"
            flatpak update --user -y --arch="$ARCH" "$APP_ID"
        fi
        echo "Updated. Games available:"
        for game in $GAMES; do
            echo "  flatpak run ${APP_ID} ${game}"
        done
        ;;
    run)
        if [ -z "$RUN_GAME" ]; then
            echo "ERROR: --run requires a game name. Available: ${GAMES}"
            exit 1
        fi
        echo "Installing for current user (${ARCH})..."
        flatpak uninstall --user -y "$APP_ID" 2>/dev/null || true
        flatpak remote-delete --user --force "$REMOTE_NAME" 2>/dev/null || true
        flatpak remote-add --user --no-gpg-verify "$REMOTE_NAME" "$REPO_DIR"
        flatpak install --user -y --arch="$ARCH" "$REMOTE_NAME" "$APP_ID"
        echo "Launching ${RUN_GAME}..."
        flatpak run "$APP_ID" "$RUN_GAME"
        ;;
    repo)
        echo ""
        echo "OSTree repository at: $REPO_DIR"
        echo ""
        echo "To install from this repo:"
        echo "  flatpak remote-add --no-gpg-verify zigvectorgames $REPO_DIR"
        echo "  flatpak install zigvectorgames $APP_ID"
        ;;
esac