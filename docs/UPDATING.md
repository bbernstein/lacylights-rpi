# LacyLights Update Guide

Guide for updating the LacyLights system, packages, and dependencies.

## Types of Updates

1. **Application Updates** - New LacyLights features and fixes
2. **System Updates** - Raspberry Pi OS patches and security updates
3. **Dependency Updates** - Node.js, npm packages
4. **Firmware Updates** - Raspberry Pi firmware

## Platform Updates (from the web interface)

The update page lists **lacylights-rpi** next to the frontend and backend. It
is the platform itself: the update scripts and the nginx site config. It can
be updated to version 0.2.23 or later.

What a platform update does:

- Downloads the release from dist.lacylights.com and checks its SHA-256. A
  release that fails any check changes nothing.
- Replaces an nginx site config (the main site and the captive portal) only if
  it is still a version LacyLights shipped. A config you edited by hand is
  kept, and the update page shows a note about it. A new config that nginx
  rejects is put back.
- Replaces the update scripts in `/opt/lacylights/scripts/`, and the WiFi and
  button scripts there if the Pi already has them.

It does not change systemd units, sudoers, polkit, NetworkManager files or OS
packages.

`setup/06-nginx-setup.sh` and `scripts/deploy.sh` record the platform version
only when the Pi then holds every script and nginx site that a platform update
would install from that checkout. Otherwise they remove the record, naming any
files that differ; the update page shows the version as unknown, and a platform
update installs the rest. A failure to record does not stop either script.

Every setup script that replaces one of those files removes the record first, so
after running one of them, or after a deployment that stopped partway, the
version shows as unknown until a platform update, `deploy.sh` or
`setup/06-nginx-setup.sh` records it.

`deploy.sh` does not install `wifi-mode-check.sh` or `gpio-button-monitor.sh`.
A platform update (where the Pi already has them) and
`setup/05-service-install-go.sh` do. A platform update does not restart them:
the new versions take effect after a restart of the Pi (`sudo reboot`).

From a shell on the Pi:

```bash
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi          # latest
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi v0.2.23  # one version
cat /opt/lacylights/platform/.lacylights-version                            # installed
```

`update-repos.sh update-all` also updates the platform; run it with `sudo`.

### Pis without the platform updater

A Pi set up before platform updates existed has no platform updater yet, and
`update-repos.sh update lacylights-rpi` fails there with "Invalid repository
name". Start its first platform update from the update page, after updating the
backend. The shell commands above work from then on.

## Application Updates

### Updating LacyLights Code

Most common - updating your LacyLights application code:

```bash
# On your development machine
cd lacylights-go  # or lacylights-fe
git pull origin main

# Deploy to Pi
cd ../lacylights-rpi
./scripts/deploy.sh
```

The deployment script automatically:
- Builds Go binary locally (cross-compiled for ARM)
- Syncs changes to Pi
- Restarts service
- Runs health checks

Note: The Go backend is a pre-compiled binary - there's no build step on the Pi.

**Frontend Build Note:** When updating the frontend via the update script, a full Next.js build is performed on the Raspberry Pi. This process:
- Takes 3-5 minutes on a Pi 4 (longer on older models)
- Creates the `.next` directory required for Next.js to run
- Embeds version information (NEXT_PUBLIC_VERSION) for verification
- Automatically rolls back on build failure

See [DEPLOYMENT.md](DEPLOYMENT.md) for detailed deployment instructions.

### Checking Application Version

```bash
# Backend version (check systemd service status)
ssh pi@lacylights.local 'sudo systemctl status lacylights | grep "lacylights-server"'

# Alternative: Check backend version directly (if binary supports --version flag)
# Note: The binary must implement the --version flag for this to work
# ssh pi@lacylights.local '/opt/lacylights/backend/lacylights-server --version'

# Frontend version
ssh pi@lacylights.local 'cd /opt/lacylights/frontend-src && cat package.json | grep version'

# Check what's running
curl -s http://lacylights.local:4000/graphql \
  -H "Content-Type: application/json" \
  -d '{"query": "{ __typename }"}' \
  | grep Query
```

## System Updates

### Raspberry Pi OS Updates

Regular system updates for security and stability:

```bash
ssh pi@lacylights.local

# Update package lists
sudo apt-get update

# Show available updates
apt list --upgradable

# Install updates
sudo apt-get upgrade -y

# Reboot if needed (check if /var/run/reboot-required exists)
if [ -f /var/run/reboot-required ]; then
    echo "Reboot required"
    sudo reboot
fi
```

**Frequency:** Weekly or monthly, depending on security requirements

### Full Distribution Upgrade

For major Raspberry Pi OS version updates:

```bash
ssh pi@lacylights.local

# Full upgrade (may take 30+ minutes)
sudo apt-get update
sudo apt-get dist-upgrade -y

# Clean up old packages
sudo apt-get autoremove -y
sudo apt-get autoclean

# Reboot
sudo reboot
```

**Frequency:** When major OS versions are released

**Caution:** Test in development first. May require manual intervention.

### Automatic Updates (Optional)

Enable unattended-upgrades for security patches:

```bash
ssh pi@lacylights.local
sudo apt-get install unattended-upgrades
sudo dpkg-reconfigure -plow unattended-upgrades

# Configure (edit if needed)
sudo nano /etc/apt/apt.conf.d/50unattended-upgrades
```

**Pros:** Always up-to-date security patches
**Cons:** Automatic reboots may interrupt shows

## Dependency Updates

### Node.js Updates

#### Update to Latest LTS

```bash
ssh pi@lacylights.local

# Add NodeSource repository (if not already added)
curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo -E bash -

# Update Node.js
sudo apt-get install -y nodejs

# Verify version
node --version
npm --version

# Rebuild LacyLights frontend with new Node version
cd /opt/lacylights/frontend-src
npm rebuild
npm run build

# Restart service
sudo systemctl restart lacylights
```

#### Update to Specific Version

```bash
# For Node.js 26
curl -fsSL https://deb.nodesource.com/setup_26.x | sudo -E bash -
sudo apt-get install -y nodejs
```

### npm Package Updates

#### Update Application Dependencies

On your development machine:

```bash
# Check for outdated packages
cd lacylights-go
npm outdated

# Update dependencies
npm update

# Or update specific package
npm update <package-name>

# Run tests
npm test

# Deploy if tests pass
cd ../lacylights-rpi
./scripts/deploy.sh
```

#### Update Global npm

On the Pi:

```bash
ssh pi@lacylights.local
sudo npm install -g npm@latest
npm --version
```

## Firmware Updates

### Raspberry Pi Firmware

Firmware updates improve hardware compatibility and performance:

```bash
ssh pi@lacylights.local

# Update firmware
sudo rpi-update

# Reboot
sudo reboot
```

**Caution:** Only use for specific issues. May cause instability.

**Alternative (safer):**
```bash
# Standard firmware updates (recommended)
sudo apt-get update
sudo apt-get upgrade
```

## Backup Before Updates

Always backup before major updates:

### Quick Backup

```bash
ssh pi@lacylights.local

# Backup database (stop the service first so the copy is complete)
# Copy only after a successful, clean stop (see the note below)
if ! sudo systemctl stop lacylights; then
    echo "stop failed: NOT backed up"
elif [ -e /opt/lacylights/backend/prisma/lacylights.db-wal ] || [ -e /opt/lacylights/backend/prisma/lacylights.db-journal ]; then
    echo "lacylights.db-wal or -journal still present: NOT backed up; start and stop the service again, then copy"
else
    cp /opt/lacylights/backend/prisma/lacylights.db ~/lacylights-db-$(date +%Y%m%d).db
fi
sudo systemctl start lacylights
# The stop also stopped the GPIO recovery button (it Requires= lacylights): start it again
if systemctl is-enabled --quiet lacylights-gpio 2>/dev/null; then sudo systemctl start lacylights-gpio; fi

# Backup configuration
sudo cp /opt/lacylights/backend/.env ~/lacylights-env-$(date +%Y%m%d).backup

# Copy to local machine
scp pi@lacylights.local:~/lacylights-*.{db,backup} ./backups/
```

A clean stop folds `lacylights.db-wal` into `lacylights.db` and deletes it (an older rollback-journal backend deletes `lacylights.db-journal` after every write), and a copy taken while the service runs can miss recent changes. **If `lacylights.db-wal` or `lacylights.db-journal` is still there after the stop, the server did not shut down cleanly and the snippet makes no backup: start and stop the service once more and run the copy again before you download the backup or go on.** If the file is still there after another stop, another program (for example a `sqlite3` shell) still has the database open: close it, then stop the service again. Close such programs before a restore too.

### Full System Backup

For SD card image backup:

1. Shut down Pi:
   ```bash
   ssh pi@lacylights.local 'sudo shutdown -h now'
   ```

2. Remove SD card and create image on your computer:
   ```bash
   # macOS
   diskutil list
   sudo dd if=/dev/rdisk2 of=lacylights-backup.img bs=1m

   # Linux
   lsblk
   sudo dd if=/dev/sdb of=lacylights-backup.img bs=4M status=progress
   ```

3. Compress image:
   ```bash
   gzip lacylights-backup.img
   ```

## Update Strategy

### Development Environment

1. Update code on development machine
2. Run tests locally
3. Test on development Pi (if available)
4. Deploy to production Pi
5. Monitor for issues

### Production Environment

1. **Schedule updates** - Plan during downtime
2. **Backup first** - Database and config
3. **Test updates** - On dev/staging first if possible
4. **Have rollback plan** - Know how to revert
5. **Monitor after update** - Check logs and performance

## Update Schedule

Recommended update frequency:

| Component | Frequency | Timing |
|-----------|-----------|--------|
| Application code | As needed | After testing |
| Security updates | Weekly | Low-usage times |
| OS updates | Monthly | Scheduled downtime |
| Node.js | Quarterly | When new LTS released |
| Firmware | As needed | Only if required |

## Monitoring Updates

### Check for Available Updates

```bash
ssh pi@lacylights.local

# OS updates
apt list --upgradable

# npm packages (in each project)
cd /opt/lacylights/backend
npm outdated

cd /opt/lacylights/frontend-src
npm outdated
```

### Update Notifications

Set up email notifications for available updates:

```bash
# Install apticron
sudo apt-get install apticron

# Configure
sudo nano /etc/apticron/apticron.conf
# Set EMAIL="your@email.com"
```

## Troubleshooting Updates

### Update Fails

**Problem:** apt-get upgrade fails

**Solutions:**

1. Check disk space:
   ```bash
   df -h
   ```

2. Fix broken packages:
   ```bash
   sudo apt-get install -f
   sudo dpkg --configure -a
   ```

3. Clear package cache:
   ```bash
   sudo apt-get clean
   sudo apt-get update
   ```

### Service Won't Start After Update

**Problem:** LacyLights fails to start after update

**Solutions:**

1. Check logs:
   ```bash
   sudo journalctl -u lacylights -n 50
   ```

2. Rebuild:
   ```bash
   cd /opt/lacylights/backend
   npm install --production
   npm run build
   sudo systemctl restart lacylights
   ```

3. Restore backup:
   ```bash
   # The dated files written by "Quick Backup" above (set YYYYMMDD)
   DB_BACKUP=~/lacylights-db-YYYYMMDD.db
   ENV_BACKUP=~/lacylights-env-YYYYMMDD.backup

   # Restore database (remove the old -wal/-shm/-journal files so SQLite
   # does not replay them onto the restored database)
   if ! sudo systemctl stop lacylights; then
       echo "stop failed: nothing restored"
   elif [ -f "$DB_BACKUP" ]; then
       sudo rm -f /opt/lacylights/backend/prisma/lacylights.db-wal \
            /opt/lacylights/backend/prisma/lacylights.db-shm \
            /opt/lacylights/backend/prisma/lacylights.db-journal
       sudo cp "$DB_BACKUP" /opt/lacylights/backend/prisma/lacylights.db
       # Fix permissions
       sudo chown lacylights:lacylights /opt/lacylights/backend/prisma/lacylights.db
   else
       echo "$DB_BACKUP not found: database not restored"
   fi

   # Restore config
   sudo cp "$ENV_BACKUP" /opt/lacylights/backend/.env

   # Restart
   sudo systemctl restart lacylights
   # The stop also stopped the GPIO recovery button (it Requires= lacylights): start it again
   if systemctl is-enabled --quiet lacylights-gpio 2>/dev/null; then sudo systemctl start lacylights-gpio; fi
   ```

### Database Migration Issues

**Problem:** Prisma migration fails after update

**Solutions:**

1. Check migration status:
   ```bash
   cd /opt/lacylights/backend
   npx prisma migrate status
   ```

2. Deploy migrations:
   ```bash
   npx prisma migrate deploy
   ```

3. Reset if necessary (CAUTION: deletes data):
   ```bash
   # Backup first! (stop the service so the copy is complete; it stays
   # stopped until the reset is done)
   # Reset only after a successful, clean stop and a successful backup
   # (see the note below)
   if ! sudo systemctl stop lacylights; then
       echo "stop failed: nothing copied or reset"
   elif [ -e /opt/lacylights/backend/prisma/lacylights.db-wal ] || [ -e /opt/lacylights/backend/prisma/lacylights.db-journal ]; then
       echo "lacylights.db-wal or -journal still present: start and stop the service again; nothing copied or reset"
   else
       cp /opt/lacylights/backend/prisma/lacylights.db ~/backup-before-reset.db && npx prisma migrate reset --force
   fi

   # Restore data if needed (copy backup back)

   # Start the service again
   sudo systemctl start lacylights
   # The stop also stopped the GPIO recovery button (it Requires= lacylights): start it again
   if systemctl is-enabled --quiet lacylights-gpio 2>/dev/null; then sudo systemctl start lacylights-gpio; fi
   ```

   A clean stop folds `lacylights.db-wal` into `lacylights.db` and deletes it (an older rollback-journal backend deletes `lacylights.db-journal` after every write), and a copy taken while the service runs can miss recent changes. **If `lacylights.db-wal` or `lacylights.db-journal` is still there after the stop, the server did not shut down cleanly and the snippet neither copies nor resets (it only starts the service again): run this whole block once more. If the file is still there, do not reset.** A file that stays usually means another program (for example a `sqlite3` shell) still has the database open: close it, then run the block again. Close such programs before a restore too.

### Dependency Conflicts

**Problem:** npm packages have conflicting dependencies

**Solutions:**

1. Clear npm cache:
   ```bash
   npm cache clean --force
   ```

2. Remove node_modules and reinstall:
   ```bash
   cd /opt/lacylights/backend
   rm -rf node_modules package-lock.json
   npm install --production
   ```

3. Update one package at a time to identify conflict:
   ```bash
   npm update <package> --save
   npm test
   ```

## Rolling Back Updates

### Automatic Backend Rollback

This applies to backend updates made with `update-repos.sh` (or the web interface), not to `deploy.sh`.

If the Pi has a read-only root filesystem, run `sudo mount -o remount,rw /` before any command in this section that changes a file. See [READ_ONLY_FILESYSTEM.md](READ_ONLY_FILESYSTEM.md).

The Pi needs the `update-repos.sh` that has this rollback. Updates, including those from the web page, never replace that script. To check:

```bash
ssh pi@lacylights.local "sudo grep -q BACKEND_PREV_SUFFIX /opt/lacylights/scripts/update-repos.sh && echo ok"
```

If this does not print `ok`, copy the new script to the Pi (not while an update is running):

```bash
# On your development machine, in lacylights-rpi
scp scripts/update-repos.sh pi@lacylights.local:
ssh pi@lacylights.local "sudo install -o lacylights -g lacylights -m 755 update-repos.sh /opt/lacylights/scripts/update-repos.sh"
```

How it works:

- Before it replaces the backend, the update keeps the previous binary as `/opt/lacylights/backend/lacylights-server.prev`. Only one is kept: the binary from before the last such update. `deploy.sh`, the setup scripts and `migrate-to-go.sh` do not change this file.
- After it starts the new backend, it waits up to about two minutes (at most four, if the backend accepts connections but does not answer) for `http://127.0.0.1:<PORT>/health`. `<PORT>` is the `PORT` in `/opt/lacylights/backend/.env` (4000 if it is not set).
- If `/health` answers, the update is done at once. If systemd reports the backend as `failed`, the old binary is put back and started at once.
- If there is no answer after 60 checks (2 seconds between checks), the last 30 checks decide. They take at least a minute.
  - All 30 saw the same process running: the new backend is kept, with a warning in `/opt/lacylights/logs/update.log`. It may still be migrating its database.
  - Any of the 30 saw a restart or a stopped backend: the old binary is put back and started.
- So a backend that crashes once and then runs without answering is kept. If the log has the warning "is running but did not answer", and the backend still does not answer after the migration had time to finish, look at `sudo journalctl -u lacylights -n 50` and go back by hand (see below).
- The rollback restores the program, not the database. To restore the database too, see [Rollback Database](#rollback-database).
- The frontend is not rolled back. If you updated both, put the matching frontend back with `sudo /opt/lacylights/scripts/update-repos.sh update lacylights-fe vX.Y.Z`.
- The web page can say that the update timed out while it is still running. Do not turn the Pi off, and do not start another update (also not over SSH) until this one ends: a second update at the same time can overwrite the saved binary. First look at the end of `/opt/lacylights/logs/update.log`.
- After a failed update, the next one from the web page may not start. If nothing new appears in the log, run `sudo systemctl reset-failed lacylights-self-update` and try again.

To go back by hand after a successful update (not if `deploy.sh`, a setup script or `migrate-to-go.sh` has replaced the backend since that update: the saved binary is then older than the one before that change). The newer release may already have changed (migrated) the database. If the old program does not work with it, also follow [Rollback Database](#rollback-database).

```bash
# Put the previous backend binary back
ssh pi@lacylights.local
PREV=/opt/lacylights/backend/lacylights-server.prev
if ! sudo systemctl stop lacylights; then
    echo "stop failed: nothing restored"
elif sudo test -f "$PREV"; then
    sudo mv "$PREV" /opt/lacylights/backend/lacylights-server || echo "mv failed: nothing restored"
    sudo chown lacylights:lacylights /opt/lacylights/backend/lacylights-server
else
    echo "$PREV not found: nothing restored"
fi
sudo systemctl reset-failed lacylights
sudo systemctl start lacylights
# The stop also stopped the GPIO recovery button (it Requires= lacylights): start it again
if systemctl is-enabled --quiet lacylights-gpio 2>/dev/null; then sudo systemctl start lacylights-gpio; fi
```

These steps do not change `.lacylights-version`, so it still names the newer release, and an update to that same release would do nothing ("already at"). Write the version that you put back into the file:

```bash
# Replace vX.Y.Z with the release that you put back
echo vX.Y.Z | sudo tee /opt/lacylights/backend/.lacylights-version
```

Do not delete the file: the web interface then no longer lists the backend, and cannot update it.

### If a Backend Update Was Interrupted

If the Pi has a read-only root filesystem, run `sudo mount -o remount,rw /` before the commands in this section. A restart makes it read-only again. See [READ_ONLY_FILESYSTEM.md](READ_ONLY_FILESYSTEM.md).

If the Pi loses power or restarts during a backend update, no rollback runs. The same can happen if you started the update over SSH and the connection dropped. Each update saves whatever program it finds as `.prev`. So if you run the update again, a new program that does not work can replace the saved old one.

**Before you run any update again** (also from the web page), make sure that none is still running, and keep copies of both programs:

```bash
# Keep copies that no update changes (safe to run more than once)
ssh pi@lacylights.local
BACKEND=/opt/lacylights/backend
KEEP="$BACKEND/kept-$(date +%Y%m%d-%H%M%S)"
if pgrep -af 'update-repos[.]sh'; then
    echo "an update is still running: wait until it ends, nothing copied"
else
    sudo mkdir "$KEEP" &&
        sudo cp -p "$BACKEND/lacylights-server" "$BACKEND/lacylights-server.prev" "$KEEP/"
    sudo ls -l --full-time "$KEEP" "$BACKEND/.lacylights-version"
fi
```

The line of `.lacylights-version` shows when the last accepted update finished (it wrote that file). The old program is the copy dated at most 5 minutes before that time. Do not guess: download the old program instead (see below) if no copy fits, if both fit, or if you wrote `.lacylights-version` by hand since that update (its date is then wrong). Do not use the messages in `update.log` to decide: a later try can hide the interrupted one.

A power cut can damage a file that was just written. Do not use a copy that is empty or much smaller than the other one.

Now run the update again.

- If the update works and the web page works again, delete the `kept-...` folder. Keep it as long as the backend does not answer: an update that ends with the warning "is running but did not answer" also counts as updated.
- If the update says "lacylights-go directory not found", it was interrupted while it replaced that folder. Run `sudo mkdir -p /opt/lacylights/repos/lacylights-go` and try again. What was in the folder is in a `lacylights-go_backup_...` file in `/opt/lacylights/backups`, from the time of the interrupted update.
- If the backend does not run, or still does not answer after a database migration had time to finish, put the old program back: use the commands in [Automatic Backend Rollback](#automatic-backend-rollback), but set `PREV` to your copy, for example `PREV=/opt/lacylights/backend/kept-20260101-120000/lacylights-server.prev`.

**If the old program is already lost**, download it again. This needs an internet connection and a published release. If you installed the old program with `deploy.sh`, see [Rollback Application Code](#rollback-application-code) instead.

```bash
ssh pi@lacylights.local
# Shows the last release whose update was accepted. Write it down.
cat /opt/lacylights/backend/.lacylights-version
# Replace vA.B.C with the release that failed. Without this step, the update says
# "already at" and does nothing.
echo vA.B.C | sudo tee /opt/lacylights/backend/.lacylights-version
# Replace vX.Y.Z with the release that worked (normally the one you wrote down)
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-go vX.Y.Z
```

An update is also accepted, with a warning in `update.log`, if the backend ran but never answered. If that happened with the release you wrote down, use an older release.

If the file shows `unknown` or does not exist, choose a release from the list that `/opt/lacylights/scripts/update-repos.sh available lacylights-go` prints.

If the last command says "lacylights-go directory not found", create the folder as described above and run it again. If it fails for another reason (for example, no internet), write the release that you wrote down back into the file. If you do not, the web page shows the failed release as installed.

The newer release may already have changed (migrated) the database. If the old program does not work with it, also follow [Rollback Database](#rollback-database).

### Rollback Application Code

```bash
# On development machine
cd lacylights-go
git log --oneline  # Find commit to rollback to
git checkout <previous-commit-hash>

# Deploy
cd ../lacylights-rpi
./scripts/deploy.sh
```

### Rollback System Updates

```bash
ssh pi@lacylights.local

# Downgrade specific package
sudo apt-get install <package>=<older-version>

# Hold package at current version
sudo apt-mark hold <package>

# Or restore from backup image
# (requires SD card image restoration)
```

### Rollback Database

```bash
# Restore from backup (remove the old -wal/-shm/-journal files so SQLite
# does not replay them onto the restored database)
ssh pi@lacylights.local
DB_BACKUP=~/lacylights-db-YYYYMMDD.db  # the dated file from "Quick Backup"
if ! sudo systemctl stop lacylights; then
    echo "stop failed: nothing restored"
elif [ -f "$DB_BACKUP" ]; then
    sudo rm -f /opt/lacylights/backend/prisma/lacylights.db-wal \
         /opt/lacylights/backend/prisma/lacylights.db-shm \
         /opt/lacylights/backend/prisma/lacylights.db-journal
    sudo cp "$DB_BACKUP" /opt/lacylights/backend/prisma/lacylights.db
    sudo chown lacylights:lacylights /opt/lacylights/backend/prisma/lacylights.db
else
    echo "$DB_BACKUP not found: nothing restored"
fi
sudo systemctl start lacylights
# The stop also stopped the GPIO recovery button (it Requires= lacylights): start it again
if systemctl is-enabled --quiet lacylights-gpio 2>/dev/null; then sudo systemctl start lacylights-gpio; fi
```

## Best Practices

### Before Updating

1. ✅ Review changelog/release notes
2. ✅ Backup database and configuration
3. ✅ Schedule during low-usage time
4. ✅ Test on development system first
5. ✅ Have rollback plan ready

### During Update

1. ✅ Monitor progress and logs
2. ✅ Don't interrupt the process
3. ✅ Note any warnings or errors
4. ✅ Verify each step completes

### After Update

1. ✅ Check service status
2. ✅ Run health checks
3. ✅ Test key functionality
4. ✅ Monitor logs for errors
5. ✅ Document what was updated

## Emergency Update (Security)

For critical security patches:

```bash
# Quick security update
ssh pi@lacylights.local
sudo apt-get update
sudo apt-get upgrade -y

# Restart if needed
sudo reboot

# Verify service comes back up
sudo systemctl status lacylights
```

## See Also

- [DEPLOYMENT.md](DEPLOYMENT.md) - Deploying application updates
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) - Fixing issues after updates
- [INITIAL_SETUP.md](INITIAL_SETUP.md) - Fresh installation
