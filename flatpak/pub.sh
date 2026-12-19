#!/bin/bash
# flatpak/pub.sh — Publish the GPG-signed Flatpak OSTree repository to the web
# server
#
# Usage:
#   ./flatpak/pub.sh                          Publish to the default server
#   ./flatpak/pub.sh --clean                  Remove old repo on server first
#   ./flatpak/pub.sh --gpg-key KEYID          Sign with a specific GPG key
#   ./flatpak/pub.sh --gen-key                Generate a signing key if none exists
#   ./flatpak/pub.sh --help                   Show this help
#
# This script:
#   1. Optionally generates a GPG signing key for the flatpak repo.
#   2. Re-exports the app from the build directory with GPG commit signing
#      (flatpak build-export --gpg-sign), which signs the OSTree commits.
#   3. Updates the repo summary with GPG signing (flatpak build-update-repo).
#   4. Exports the public key to the repository so users can import it.
#   5. rsyncs the signed repository to the web server.
#
# The server currently serves HTTP only.  GPG signing is required so that
# Flatpak clients can verify the repository's integrity over the unencrypted
# connection.  Both the commits AND the summary must be signed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$PROJECT_ROOT/flatpak-repo"
BUILD_DIR="$PROJECT_ROOT/flatpak-build"
REMOTE="rseward@www-01"
REMOTE_PATH="/var/www/www.bluestone-consulting.com/flatpak/zigvectorgames/"
GPG_KEY=""
GEN_KEY=0
CLEAN=0

# Default GPG key identity for flatpak signing
GPG_NAME="Bluestone Consulting Flatpak"
GPG_EMAIL="flatpak@bluestone-consulting.com"

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Publish the GPG-signed Flatpak OSTree repository to the web server."
    echo ""
    echo "Options:"
    echo "  --clean          Delete old repo on server before uploading"
    echo "  --gpg-key KEYID  Sign with a specific GPG key ID"
    echo "  --gen-key        Generate a signing key if none exists"
    echo "  --help, -h       Show this help"
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --clean)   CLEAN=1; shift ;;
        --gpg-key) shift; GPG_KEY="$1"; shift ;;
        --gen-key) GEN_KEY=1; shift ;;
        --help|-h) usage ;;
        *) echo "Unknown option: $1"; usage ;;
    esac
done

if [ ! -d "$REPO_DIR" ]; then
    echo "ERROR: flatpak-repo/ not found at $REPO_DIR"
    echo "Run './flatpak/build.sh' first."
    exit 1
fi

# ── GPG key management ────────────────────────────────────────────

# Try to find an existing key, or generate one if --gen-key was passed.
if [ -z "$GPG_KEY" ]; then
    # Look for an existing key with our identity
    GPG_KEY=$(gpg --list-secret-keys --keyid-format=long 2>/dev/null \
        | grep -A1 "$GPG_EMAIL" 2>/dev/null \
        | grep -o '[A-F0-9]\{16\}' | head -1 || true)

    if [ -z "$GPG_KEY" ] && [ "$GEN_KEY" -eq 1 ]; then
        echo "Generating GPG signing key for Flatpak repository..."
        gpg --batch --passphrase '' --quick-generate-key \
            "$GPG_NAME <$GPG_EMAIL>" \
            default default never 2>/dev/null || true
        GPG_KEY=$(gpg --list-secret-keys --keyid-format=long 2>/dev/null \
            | grep -A1 "$GPG_EMAIL" 2>/dev/null \
            | grep -o '[A-F0-9]\{16\}' | head -1 || true)
    fi
fi

if [ -z "$GPG_KEY" ]; then
    echo "ERROR: No GPG key found."
    echo "The server uses HTTP, which requires GPG-signed commits."
    echo "Generate a key with: $0 --gen-key"
    echo "Or use an existing key: $0 --gpg-key <KEYID>"
    exit 1
fi

echo "Using GPG key: $GPG_KEY"

# ── Re-export with GPG commit signing ─────────────────────────────

if [ -d "$BUILD_DIR" ]; then
    echo "Re-exporting from build directory with GPG signing..."
    flatpak build-export --gpg-sign="$GPG_KEY" "$REPO_DIR" "$BUILD_DIR" 2>&1 | grep -E "^Commit:|^Error:" || true
else
    echo "ERROR: flatpak-build/ not found. The build directory is needed to"
    echo "re-export with GPG commit signing."
    echo "Rebuild with: ./flatpak/build.sh"
    echo "Then run: $0"
    exit 1
fi

# ── Sign the repository summary ───────────────────────────────────

echo "Signing repository summary..."
flatpak build-update-repo \
    --generate-static-deltas \
    --gpg-sign="$GPG_KEY" \
    "$REPO_DIR"

# Export the public key so users can import it
echo "Exporting public key..."
gpg --export --armor "$GPG_KEY" > "$REPO_DIR/flatpak-signing-key.gpg"

# ── Publish to the web server ─────────────────────────────────────

echo "Publishing Flatpak repository to $REMOTE:$REMOTE_PATH"

if [ "$CLEAN" -eq 1 ]; then
    echo "Removing old repository on server..."
    ssh "$REMOTE" "rm -rf $REMOTE_PATH && mkdir -p $REMOTE_PATH"
fi

rsync -avz --delete \
    "$REPO_DIR/" \
    "$REMOTE:$REMOTE_PATH"

# ── Summary ────────────────────────────────────────────────────────

echo ""
echo "Published to http://www.bluestone-consulting.com/flatpak/zigvectorgames/"
echo ""
echo "Users can install with:"
echo "  wget -O /tmp/zigvectorgames-key.gpg http://www.bluestone-consulting.com/flatpak/zigvectorgames/flatpak-signing-key.gpg"
echo "  flatpak remote-add --gpg-import=/tmp/zigvectorgames-key.gpg zigvectorgames http://www.bluestone-consulting.com/flatpak/zigvectorgames/"
echo "  flatpak install zigvectorgames io.github.rseward.zigvectorgames"