# CLAUDE.md

This file provides guidance to Claude Code when working with code in this repository.

## Project Overview

LacyLights RPi is a **production deployment platform** for running LacyLights on Raspberry Pi hardware as a turnkey stage lighting controller. It provides deployment scripts, systemd service configuration, and management utilities for a dedicated lighting appliance.

**Role in LacyLights Ecosystem:**
- **Production platform** for Raspberry Pi (parallel to lacylights-mac for macOS)
- Downloads releases from dist.lacylights.com (lacylights-terraform infrastructure)
- Hosts two application components:
  - lacylights-go (backend API server)
  - lacylights-fe (web frontend via Next.js server)
- Updates itself (the `lacylights-rpi` component) from the web interface with `scripts/update-platform.sh`
- Manages systemd services for automatic startup
- Configures dual-network (WiFi for internet + Ethernet for DMX)
- Provides diagnostic and maintenance utilities

**Note:** This is NOT a development environment. Development can be done on any OS by running the component repos directly. This platform is for end users running LacyLights in production.

## Development Commands

### Deployment
```bash
./scripts/deploy.sh              # Deploy all components to Pi
./scripts/deploy.sh --backend-only   # Deploy backend only
./scripts/deploy.sh --frontend-only  # Deploy frontend only
```

### Setup (Fresh Pi)
```bash
./scripts/setup-new-pi.sh pi@raspberrypi.local  # Remote setup
sudo ./scripts/setup-local-pi.sh                 # Local setup
```

### Modular Setup Scripts
```bash
sudo ./setup/00-wifi-setup.sh         # Initial WiFi configuration
sudo ./setup/01-system-setup.sh       # Install dependencies
sudo ./setup/02-network-setup.sh      # Configure networking
sudo ./setup/03-database-setup.sh     # Setup SQLite
sudo ./setup/04-permissions-setup.sh  # User and permissions
sudo ./setup/05-service-install.sh    # Install systemd service
sudo ./setup/06-nginx-setup.sh        # Configure Nginx reverse proxy
```

### Utilities (Run on Pi)
```bash
~/lacylights-setup/utils/check-health.sh      # System health check
~/lacylights-setup/utils/view-logs.sh         # View service logs
~/lacylights-setup/utils/network-diagnostic.sh # Network diagnostics
~/lacylights-setup/utils/wifi-diagnostic.sh   # WiFi troubleshooting
```

## Architecture

### Directory Structure

```
lacylights-rpi/
├── install.sh              # One-command installer
├── scripts/
│   ├── deploy.sh           # General deployment
│   ├── setup-new-pi.sh     # Fresh Pi setup (remote)
│   ├── setup-local-pi.sh   # Fresh Pi setup (local)
│   └── create-image.sh     # Create SD card image
├── setup/
│   ├── 00-wifi-setup.sh        # WiFi configuration
│   ├── 01-system-setup.sh      # System packages
│   ├── 02-network-setup.sh     # Network config
│   ├── 03-database-setup.sh    # Database setup
│   ├── 04-permissions-setup.sh # Permissions
│   ├── 05-service-install.sh   # systemd service
│   └── 06-nginx-setup.sh       # Nginx reverse proxy
├── systemd/
│   └── lacylights.service  # systemd service definition
├── config/
│   ├── .env.example        # Environment template
│   └── sudoers.d/
│       └── lacylights      # WiFi sudo permissions
├── utils/
│   ├── check-health.sh     # Health diagnostics
│   ├── view-logs.sh        # Log viewer
│   ├── network-diagnostic.sh
│   └── wifi-diagnostic.sh
├── nginx/                  # Nginx configuration
└── docs/                   # Documentation
```

### File Locations on Pi

| Path | Purpose |
|------|---------|
| `/opt/lacylights/backend/` | Go backend binary and data |
| `/opt/lacylights/frontend-src/` | Frontend application files |
| `/opt/lacylights/scripts/` | Update scripts, replaced by platform updates |
| `/opt/lacylights/platform/` | Installed platform version (`.lacylights-version`) and the update `notice` |
| `/etc/systemd/system/lacylights.service` | systemd service |
| `/etc/sudoers.d/lacylights` | WiFi management permissions |
| `~/lacylights-setup/` | Setup scripts and utilities |

### Network Architecture

**Dual-network setup with automatic routing:**

| Interface | Purpose | Routing Priority |
|-----------|---------|-----------------|
| `eth0` (Ethernet) | DMX/Art-Net (local only) | Low (metric 200) |
| `wlan0` (WiFi) | Internet access | High (metric 100) |

Traffic automatically routes:
- Internet → WiFi (when connected)
- Local DMX → Ethernet
- Works standalone without WiFi

## Important Patterns

### Script Conventions
- All scripts use bash
- Scripts are idempotent (safe to run multiple times)
- Exit on error: `set -e`
- Verbose output for debugging
- Version detection from `VERSION` file

### Environment Variables (on Pi)

Backend runtime environment variables are loaded from a `.env` file. See `config/.env.example` for all available options.

```bash
# /opt/lacylights/backend/.env
DATABASE_URL="file:./prisma/lacylights.db"
PORT=4000
ARTNET_ENABLED=true
ARTNET_BROADCAST=192.168.1.255
ARTNET_REFRESH_RATE=40
DMX_UNIVERSE_COUNT=4
LOG_LEVEL=info
WIFI_ENABLED=true
WIFI_DEVICE=wlan0
```

### System User
- **User:** `lacylights` (system user, no login)
- **Group:** `lacylights`
- **Permissions:** WiFi management via passwordless sudo

### Service Management
```bash
sudo systemctl status lacylights   # Check status
sudo systemctl restart lacylights  # Restart
sudo systemctl stop lacylights     # Stop
sudo journalctl -u lacylights -f   # Follow logs
```

### Platform Updates
`scripts/update-platform.sh` (root, via `run-update.sh lacylights-rpi [version]`) installs a lacylights-rpi release on a Pi: the nginx sites and the update scripts. It does not change systemd units, sudoers, polkit, NetworkManager files or OS packages.

- **When an nginx site file changes** (`nginx/lacylights`, `config/nginx/sites-available/lacylights`, `nginx/sites-available/lacylights-captive`), add its new SHA-256 to `config/nginx/shipped.sha256` and keep the old lines. A Pi's file is replaced only when its hash is listed. `tests/nginx-config-test.sh` checks this.
- The line `# supports: lacylights-rpi` in `run-update.sh` is read by the backend; do not change it.
- Releases must hold the files that `validate_package` requires, including the `nginx/` folder.
- The installed version is recorded by the updater, and by `setup/06-nginx-setup.sh` and `scripts/deploy.sh` only when the Pi holds every file an update would install from that checkout (`update-platform.sh list-files` and `record-version`). Otherwise, or when that fails, they remove the record and carry on. What an update installs is listed once, in the arrays at the top of `update-platform.sh`.
- **Every script that changes one of those files removes the record first** (`setup/02`, `04`, `05-service-install-go`, `06` and `deploy.sh`); only `setup/06` and `deploy.sh` write it again. `update-platform.sh` is the exception: a failed update leaves the record alone, because the backend relies on that. A new script of this kind needs the removal and a case in `tests/update-platform-test.sh`.

## Testing Guidelines

- Test scripts on a fresh Pi image before release
- Verify all setup steps complete without errors
- Test network routing (DMX on eth0, internet on wlan0)
- Verify service auto-starts on reboot
- Test one-command installer from clean state
- Before pushing, run `tests/shellcheck-all.sh` (ShellCheck at `-S error` on every tracked shell script; the CI `shellcheck` job pins v0.11.0, while the older `release-index` and `update-script` steps still use the ShellCheck that comes preinstalled on the GitHub Actions runner), every other `shellcheck` command in `.github/workflows/test.yml` (some of them fail on warnings too, not just errors), and the test scripts in `tests/` and `release-index/test.sh`

## CI/CD

| Workflow | File | Purpose |
|----------|------|---------|
| Test | `test.yml` | PR and main checks: `release-index` (release index tests), `update-script` (update-repos, wrapper and platform update tests), `shellcheck` (pinned ShellCheck v0.11.0 at `-S error` on every shell script, picked by `.sh` name or shebang) |
| Release | `release.yml` | Create release, upload to dist.lacylights.com |

Raising the `shellcheck` job to `-S warning` is planned as a separate change (tracked in [issue #82](https://github.com/bbernstein/lacylights-rpi/issues/82)).
The runner picks files by a `.sh` name or a plain shebang (`#!/bin/bash`, `#!/usr/bin/env bash`, `#!/usr/bin/env -S bash -e`). Rare `env` forms (such as `-a NAME` or `-Sbash`) are not handled, and shebangs for other shells ShellCheck knows (`ash`, `ksh93`, `bats`) are not picked, so give new scripts a `.sh` name or a plain shebang. A picked file must still pass ShellCheck: after `-S`, `env` options that take a value (`-u NAME`, `-C DIR`) need a `# shellcheck shell=bash` line under the shebang.

### Release Process
1. Create GitHub release with version tag
2. Workflow packages scripts as tarball
3. Uploads to S3 (dist.lacylights.com)
4. Updates DynamoDB metadata
5. Pi can download via `install.sh`

## Configuration

### Hardware Requirements
- **Raspberry Pi 4** (4GB+ RAM recommended)
- **MicroSD card** (32GB+ Class 10)
- **Power supply** (5V 3A official)
- **Ethernet cable** for DMX network
- Built-in WiFi for internet

### Software Requirements (on Pi)
- Raspberry Pi OS (64-bit)
- SSH enabled
- Internet connection for setup
- Updated CA certificates

## Related Repositories

| Repository | Relationship |
|------------|--------------|
| [lacylights-go](https://github.com/bbernstein/lacylights-go) | Backend deployed to Pi |
| [lacylights-fe](https://github.com/bbernstein/lacylights-fe) | Frontend deployed to Pi |
| [lacylights-terraform](https://github.com/bbernstein/lacylights-terraform) | Hosts release downloads |
| [lacylights-test](https://github.com/bbernstein/lacylights-test) | Integration tests |

## Important Notes

- This is a **deployment** repository, not an application
- Application code changes go to lacylights-go or lacylights-fe
- Scripts download pre-built releases from dist.lacylights.com
- The Go backend is a compiled binary (no build on Pi)
- Frontend runs via Next.js server (Nginx proxies to port 3000)

## Common Tasks

### Deploy Code Changes
```bash
# After making changes to lacylights-go or lacylights-fe
cd lacylights-rpi
./scripts/deploy.sh
```

### Check System Health
```bash
ssh pi@lacylights.local '~/lacylights-setup/utils/check-health.sh'
```

### View Logs
```bash
ssh pi@lacylights.local 'sudo journalctl -u lacylights -f'
```

### Create SD Card Image
```bash
./scripts/create-image.sh
# Output: ~/Desktop/lacylights-YYYYMMDD.img.gz
```

## URLs on Running Pi

| URL | Purpose |
|-----|---------|
| http://lacylights.local | Web interface |
| http://lacylights.local:4000/graphql | GraphQL API |

## Troubleshooting

### Service Won't Start
```bash
sudo systemctl status lacylights
sudo journalctl -u lacylights -n 50
ls -la /opt/lacylights/backend/lacylights-server
```

### Network Issues
```bash
~/lacylights-setup/utils/network-diagnostic.sh
ip route show
nmcli connection show
```

### WiFi Issues
```bash
~/lacylights-setup/utils/wifi-diagnostic.sh
nmcli device wifi list
```
