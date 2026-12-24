#!/bin/bash

# Secure Update Runner for LacyLights
# This script is designed to be called by systemd-run from the backend.
# It validates all inputs to prevent command injection attacks.
#
# Usage: run-update.sh <repository> [version]
#
# The next line tells the backend that this copy can update the platform.
# supports: lacylights-rpi
#
# Arguments must be validated before being used in any command.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPDATE_SCRIPT="$SCRIPT_DIR/update-repos.sh"
LOG_FILE="/opt/lacylights/logs/update.log"

# Verify update script exists before proceeding
if [ ! -x "$UPDATE_SCRIPT" ]; then
    echo "ERROR: Update script not found or not executable: $UPDATE_SCRIPT" >&2
    exit 1
fi

# Ensure log directory and file exist with correct ownership
# The script runs as root (via systemd-run), but the lacylights user needs write access
mkdir -p "$(dirname "$LOG_FILE")"
# Create log file if it doesn't exist, with fallback to sudo if needed
if ! touch "$LOG_FILE" 2>/dev/null; then
    # If touch fails (e.g., permission denied), we're likely not root yet
    echo "Warning: Could not create log file, proceeding without logging" >&2
fi
# Set ownership - if we can't chown, log a warning but continue
if ! chown lacylights:lacylights "$(dirname "$LOG_FILE")" "$LOG_FILE" 2>/dev/null; then
    echo "Warning: Could not set log file ownership" >&2
fi
chmod 664 "$LOG_FILE" 2>/dev/null || true

# Validate number of arguments
if [ $# -lt 1 ]; then
    echo "Usage: $0 <repository> [version]" >&2
    exit 1
fi

REPOSITORY="$1"
VERSION="${2:-}"

# Whitelist validation for repository name
# Only allow known repository names to prevent injection
case "$REPOSITORY" in
    lacylights-go|lacylights-fe|lacylights-rpi)
        # Valid repository
        ;;
    *)
        echo "ERROR: Invalid repository name: $REPOSITORY" >&2
        echo "Must be one of: lacylights-go, lacylights-fe, lacylights-rpi" >&2
        exit 1
        ;;
esac

# Validate version format if provided
# Only allow semantic versioning format to prevent injection
if [ -n "$VERSION" ]; then
    # Match v1.2.3 or 1.2.3 with optional prerelease (-alpha.1) and build metadata (+build)
    if ! echo "$VERSION" | grep -qE '^v?[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?(\+[a-zA-Z0-9.-]+)?$'; then
        echo "ERROR: Invalid version format: $VERSION" >&2
        echo "Must be semver format (e.g., v1.2.3 or 1.2.3-beta.1)" >&2
        exit 1
    fi
fi

# Log the update attempt
{
    echo ""
    echo "=========================================="
    echo "Update started at $(date -Iseconds)"
    echo "Repository: $REPOSITORY"
    echo "Version: ${VERSION:-latest}"
    echo "=========================================="
} >> "$LOG_FILE"

# Run the update with validated arguments
# Arguments are passed directly, not through bash -c
if [ "$REPOSITORY" = "lacylights-rpi" ]; then
    exec "$SCRIPT_DIR/update-platform.sh" "${VERSION:-latest}" >> "$LOG_FILE" 2>&1
elif [ -n "$VERSION" ]; then
    exec "$UPDATE_SCRIPT" update "$REPOSITORY" "$VERSION" >> "$LOG_FILE" 2>&1
else
    exec "$UPDATE_SCRIPT" update "$REPOSITORY" >> "$LOG_FILE" 2>&1
fi
