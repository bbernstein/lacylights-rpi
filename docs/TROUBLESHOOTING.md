# LacyLights Troubleshooting Guide

Common issues and their solutions.

## Quick Diagnostics

Run these commands to quickly identify issues:

```bash
# Overall health check
ssh pi@lacylights.local '~/lacylights-setup/utils/check-health.sh'

# Network connectivity diagnostics
ssh pi@lacylights.local '~/lacylights-setup/utils/network-diagnostic.sh'

# WiFi-specific diagnostics
ssh pi@lacylights.local '~/lacylights-setup/utils/wifi-diagnostic.sh'

# View recent logs
ssh pi@lacylights.local '~/lacylights-setup/utils/view-logs.sh -n 100'

# View only errors
ssh pi@lacylights.local '~/lacylights-setup/utils/view-logs.sh -e'
```

## Platform Update Issues

The output of a platform update started from the update page is in
`/opt/lacylights/logs/update.log`. An update run from a shell prints to the
terminal instead.

### "nginx config was edited by hand and was not updated"

The platform update kept an nginx file because it does not match any version
LacyLights shipped, or because it is a symbolic link. Everything else was
updated. To move the main site to the current config:

1. Find the installed version:
   `cat /opt/lacylights/platform/.lacylights-version`
   If that file does not exist, run the update in step 5 first: it records the
   version.
2. Compare your file, `cat /etc/nginx/sites-available/lacylights`, with the one
   of that release. It is at
   `https://github.com/bbernstein/lacylights-rpi/blob/<version>/config/nginx/sites-available/lacylights`,
   with `<version>` as printed (for example `v0.2.23`). Do not take it from the
   default branch, which can be newer than your release: the note would stay.
3. Keep a copy of your file outside `sites-available`:
   `sudo cp /etc/nginx/sites-available/lacylights /etc/nginx/lacylights.mine`
4. Save the new file as `/etc/nginx/sites-available/lacylights` (with
   `sudo`). If that path is a symbolic link, remove the link first, so that a
   regular file takes its place. Then check and load it:
   `sudo nginx -t && sudo systemctl reload nginx`
5. Update again to clear the note. The update page offers no update to the
   version that is already installed, so run it on the Pi:
   `sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi`
   (**Update All** also does it, when another component has an update).

If you need to keep your changes, keep your file and copy over only what you
want from the new one. Later platform updates will keep leaving it alone.

The captive portal file is treated the same way, and causes the same note. On
the Pi it is `/etc/nginx/sites-available/lacylights-captive`. In the repository
it is `nginx/sites-available/lacylights-captive` (not under `config/`); take it
from the same release tag. `sudo nginx -t` checks this file only while the site
is enabled (linked in `/etc/nginx/sites-enabled/`).

### "nginx config test already fails" or nginx is missing

Fix nginx first (`sudo nginx -t` shows the problem), then update again. While
an update has left a note, an update to the installed version runs again, so it
applies the new nginx config and clears the note:

```bash
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi
```

If the note then says the nginx site file is missing, nginx was never set up
for LacyLights on this Pi: run `setup/06-nginx-setup.sh` from the repository,
then update once more to clear the note.

### The platform update failed

A failed update leaves the recorded version unchanged. If nginx rejected the
new config, the old one was put back; copies are in
`/etc/nginx/<name>.bak-<date>_<time>`.

An update that was cut off while changing nginx (power loss, reboot) is undone
at the start of the next platform update, which then carries on and installs
the release as usual. Only a site file that still holds what the cut-off update
was installing, or that is missing, is put back. A file you have changed since
is kept, and the update page shows the "edited by hand" note. Running
`scripts/deploy.sh` or `setup/06-nginx-setup.sh` successfully also clears the
unfinished change.

If nginx did not start after a power loss, the web interface is down, so run
the update from a shell and then start nginx:

```bash
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi
sudo nginx -t && sudo systemctl start nginx
```

### "nginx-change is not valid" or a backup "is missing"

`/opt/lacylights/platform/nginx-change` records an nginx change that did not
finish: the time stamp of the backups, and for each site the SHA-256 of the
file that was being installed. No platform update runs until it is settled.
Check the nginx files by hand (`sudo nginx -t`, and compare them with the
backups in `/etc/nginx/`), then remove the record:

```bash
sudo rm /opt/lacylights/platform/nginx-change
```

## Service Issues

### Service Won't Start After Boot (Network Issues)

**Symptoms:**
- Service fails on boot with network-related errors
- ArtNet broadcast connection failures on startup
- Service works when manually started after boot

**Cause:** The service started before the network interface obtained an IP address.

**Diagnosis:**
```bash
# Check if network-online.target is properly configured
systemctl status systemd-networkd-wait-online.service
# Or if using NetworkManager:
systemctl status NetworkManager-wait-online.service
```

**Solutions:**

#### 1. Enable Network Wait Service

On most Raspberry Pi OS installations, this should be enabled by default, but if not:

```bash
# For systemd-networkd (most common)
sudo systemctl enable systemd-networkd-wait-online.service

# Or if using NetworkManager:
sudo systemctl enable NetworkManager-wait-online.service
```

#### 2. Check Network-Online Target

```bash
# Verify network-online.target is reached
systemctl list-dependencies network-online.target
```

#### 3. Manual Restart After Boot

As a temporary workaround:
```bash
sudo systemctl restart lacylights
```

### Service Won't Start

**Symptoms:**
- `sudo systemctl start lacylights` fails
- Service shows as "failed" in status

**Diagnosis:**
```bash
ssh pi@lacylights.local
sudo systemctl status lacylights
sudo journalctl -u lacylights -n 50
```

**Common Causes and Solutions:**

#### 1. Missing or Invalid .env File

```bash
# Check if .env exists
sudo cat /opt/lacylights/backend/.env

# If missing, create from template
sudo cp /opt/lacylights/backend/.env.example /opt/lacylights/backend/.env

# Update DATABASE_URL with correct password
sudo nano /opt/lacylights/backend/.env

# Fix permissions
sudo chown lacylights:lacylights /opt/lacylights/backend/.env
sudo chmod 600 /opt/lacylights/backend/.env
```

#### 2. Port Already in Use

```bash
# Check what's using port 4000
sudo netstat -tlnp | grep 4000
# or
sudo ss -tlnp | grep 4000

# Kill old process if needed
sudo kill <PID>

# Restart service
sudo systemctl restart lacylights
```

#### 3. Build Artifacts Missing

```bash
# Rebuild
cd /opt/lacylights/backend
npm run build

# Restart service
sudo systemctl restart lacylights
```

### Service Crashes After Starting

**Symptoms:**
- Service starts but crashes within seconds
- "active (running)" briefly, then "failed"

**Diagnosis:**
```bash
# Watch logs in real-time
sudo journalctl -u lacylights -f

# Restart service while watching logs
sudo systemctl restart lacylights
```

**Common Causes:**

#### 1. Database Connection Error

```bash
# Check database file exists
ls -la /opt/lacylights/backend/prisma/lacylights.db

# Check permissions
sudo ls -la /opt/lacylights/backend/prisma/

# If database is missing or corrupted, re-run migrations
cd /opt/lacylights/backend
npx prisma migrate deploy
```

#### 2. Prisma Migration Needed

```bash
cd /opt/lacylights/backend
npx prisma migrate deploy
sudo systemctl restart lacylights
```

#### 3. Missing Dependencies

```bash
cd /opt/lacylights/backend
npm install --production
sudo systemctl restart lacylights
```

### Service Keeps Restarting

**Symptoms:**
- Service shows as "restarting" constantly
- Multiple "Started LacyLights" messages in logs

**Solution:**
```bash
# Stop the service completely
sudo systemctl stop lacylights

# Try running manually to see error
cd /opt/lacylights/backend
sudo -u lacylights node dist/index.js

# Fix the error shown, then start service
sudo systemctl start lacylights
```

## Network Issues

### Can't Access lacylights.local

**Symptoms:**
- `ping lacylights.local` fails
- Can't access web interface

**Solutions:**

#### 1. Find IP Address Directly

```bash
# If you can still SSH to old address
ssh pi@raspberrypi.local 'hostname -I'

# Use IP address instead
ping 192.168.1.100
http://192.168.1.100
```

#### 2. Check mDNS/Avahi

```bash
# On Pi
ssh pi@<IP>
sudo systemctl status avahi-daemon

# If not running
sudo apt-get install avahi-daemon
sudo systemctl enable avahi-daemon
sudo systemctl start avahi-daemon
```

#### 3. Check Hostname

```bash
ssh pi@<IP>
hostname
# Should show: lacylights

# If not:
sudo hostnamectl set-hostname lacylights
sudo reboot
```

### Web Interface Doesn't Load

**Symptoms:**
- Can ping lacylights.local
- HTTP connection refused or times out

**Diagnosis:**
```bash
# Check if port 4000 is listening
ssh pi@lacylights.local 'sudo netstat -tlnp | grep 4000'

# Test GraphQL directly
curl http://lacylights.local:4000/graphql \
  -H "Content-Type: application/json" \
  -d '{"query": "{ __typename }"}'
```

**Solutions:**

#### 1. Service Not Running

```bash
ssh pi@lacylights.local
sudo systemctl status lacylights
sudo systemctl start lacylights
```

#### 2. Firewall Blocking

```bash
# Check if UFW is active
sudo ufw status

# Allow port 4000
sudo ufw allow 4000/tcp
```

#### 3. Frontend Build Missing

```bash
cd /opt/lacylights/frontend-src
npm run build
sudo systemctl restart lacylights
```

## WiFi Issues

### WiFi Section Doesn't Appear

**Symptoms:**
- Settings page shows Art-Net but no WiFi section

**Cause:** WiFi not available on this system

**Diagnosis:**
```bash
# Check WiFi availability
curl -s http://lacylights.local:4000/graphql \
  -H "Content-Type: application/json" \
  -d '{"query": "{ wifiStatus { available } }"}' | grep available

# Check for WiFi device
ssh pi@lacylights.local 'nmcli device status | grep wifi'
```

**Solutions:**

#### 1. NetworkManager Not Installed

```bash
ssh pi@lacylights.local
sudo apt-get install network-manager
sudo systemctl enable NetworkManager
sudo systemctl start NetworkManager
sudo systemctl restart lacylights
```

#### 2. WiFi Device Not Detected

```bash
# Check for wlan device
ip link show

# Check rfkill
rfkill list

# Unblock if needed
sudo rfkill unblock wifi
```

### Can't Connect to WiFi Network

**Symptoms:**
- WiFi section appears
- Networks visible
- Connection fails

**Diagnosis:**
```bash
ssh pi@lacylights.local
~/lacylights-setup/utils/wifi-diagnostic.sh
```

**Common Causes:**

#### 1. Wrong Password

- Double-check password
- Try connecting manually:
  ```bash
  sudo nmcli device wifi connect "SSID" password "password"
  ```

#### 2. Weak Signal

- Check signal strength in network list
- Move Pi closer to router
- Use external WiFi antenna

#### 3. Incompatible Security

- Check network security type
- Some enterprise WiFi (802.1X) not supported
- Try WPA2-PSK network first

#### 4. Missing Permissions

```bash
# Check sudoers file
sudo visudo -c -f /etc/sudoers.d/lacylights

# Reinstall if invalid
cd ~/lacylights-setup/setup
sudo bash 04-permissions-setup.sh
```

### WiFi Disconnects Randomly

**Symptoms:**
- WiFi connects initially
- Drops connection periodically

**Solutions:**

#### 1. Power Management

```bash
# Disable WiFi power management
sudo iwconfig wlan0 power off

# Make permanent
echo 'wireless-power off' | sudo tee -a /etc/network/interfaces
```

#### 2. Weak Signal

- Check signal strength
- Reposition Pi or router
- Reduce interference (microwave, other 2.4GHz devices)

#### 3. Router Issues

- Check router logs
- Try different WiFi channel
- Update router firmware

## Database Issues

### Database Connection Failed

**Symptoms:**
- Service fails with database connection errors
- "SQLITE_ERROR" or "database locked" errors in logs

**Solutions:**

#### 1. Missing Database File

```bash
# Check if database exists
ls -la /opt/lacylights/backend/prisma/lacylights.db

# If missing, create directory and run migrations
mkdir -p /opt/lacylights/backend/prisma
cd /opt/lacylights/backend
npx prisma migrate deploy
```

#### 2. Wrong Database URL

```bash
# Check .env file
sudo grep DATABASE_URL /opt/lacylights/backend/.env

# Should be: DATABASE_URL="file:./prisma/lacylights.db"
```

#### 3. Permission Issues

```bash
# Fix ownership
sudo chown -R lacylights:lacylights /opt/lacylights/backend/prisma

# Fix permissions
sudo chmod 755 /opt/lacylights/backend/prisma
sudo chmod 644 /opt/lacylights/backend/prisma/lacylights.db
```

### Migration Errors

**Symptoms:**
- "Prisma schema is out of sync with database"
- Service fails on startup with schema errors

**Solutions:**

#### 1. Run Migrations

```bash
cd /opt/lacylights/backend
npx prisma migrate deploy
sudo systemctl restart lacylights
```

#### 2. Reset Database (CAUTION: deletes all data)

```bash
cd /opt/lacylights/backend
npx prisma migrate reset --force
sudo systemctl restart lacylights
```

## Performance Issues

### Slow Response Times

**Symptoms:**
- Web interface loads slowly
- GraphQL queries timeout

**Diagnosis:**
```bash
# Check system resources
ssh pi@lacylights.local
top
free -h
df -h
```

**Solutions:**

#### 1. High Memory Usage

```bash
# Check what's using memory
ps aux --sort=-%mem | head -10

# Restart service to clear memory
sudo systemctl restart lacylights

# Increase swap if needed
sudo dphys-swapfile swapoff
sudo sed -i 's/CONF_SWAPSIZE=.*/CONF_SWAPSIZE=2048/' /etc/dphys-swapfile
sudo dphys-swapfile setup
sudo dphys-swapfile swapon
```

#### 2. Disk Space Full

```bash
# Check disk usage
df -h

# Clear logs
sudo journalctl --vacuum-time=7d

# Clear npm cache
npm cache clean --force

# Clear old builds
cd /opt/lacylights
find . -name "node_modules" -type d -prune -exec rm -rf {} +
```

#### 3. Database Too Large

```bash
# Check database size
du -h /opt/lacylights/backend/prisma/lacylights.db

# Optimize SQLite database (reduces file size)
cd /opt/lacylights/backend
sqlite3 prisma/lacylights.db "VACUUM;"
```

### High CPU Usage

**Symptoms:**
- Pi runs hot
- Fan always on
- System sluggish

**Diagnosis:**
```bash
# Check CPU usage
top

# Check service CPU
systemctl status lacylights
```

**Solutions:**

- Check for infinite loops in logs
- Reduce Art-Net refresh rate in settings

## DMX/Art-Net Issues

### No DMX Output

**Symptoms:**
- Fixtures don't respond
- No Art-Net packets on network

**Diagnosis:**
```bash
# Check Art-Net is enabled
curl -s http://lacylights.local:4000/graphql \
  -H "Content-Type: application/json" \
  -d '{"query": "{ settings { key value } }"}' \
  | grep -i artnet

# Check network interface
ip addr show eth0
```

**Solutions:**

#### 1. Wrong Broadcast Address

- Go to Settings → Art-Net Configuration
- Check broadcast address matches your network
- Example: 192.168.1.255 for 192.168.1.x network

#### 2. Wired Connection Issue

```bash
# Check ethernet is connected
ip link show eth0
# Should show "state UP"

# Check IP address
ip addr show eth0
```

#### 3. Art-Net Disabled

- Check .env file: `ARTNET_ENABLED=true`
- Restart service after changing

## Deployment Issues

### Type Check Fails

**Symptoms:**
- Deployment script fails at type check
- "error TS" messages

**Solution:**
```bash
# Fix type errors locally first
cd lacylights-go  # or other repo
npm run type-check

# Fix errors shown
# Then retry deployment
```

### Rsync Errors

**Symptoms:**
- "rsync error" during deployment
- Permission denied

**Solutions:**

#### 1. SSH Issues

```bash
# Test SSH connection
ssh pi@lacylights.local 'echo "Connection OK"'

# Setup SSH key if prompted for password
ssh-copy-id pi@lacylights.local
```

#### 2. Permission Issues on Pi

```bash
# Fix ownership
ssh pi@lacylights.local 'sudo chown -R lacylights:lacylights /opt/lacylights'

# Fix permissions
ssh pi@lacylights.local 'sudo chmod -R 755 /opt/lacylights'
```

### Build Fails on Pi

**Symptoms:**
- Deployment fails during remote build
- TypeScript or npm errors

**Solutions:**

#### 1. Out of Memory

```bash
# Increase Node memory
ssh pi@lacylights.local
export NODE_OPTIONS="--max-old-space-size=1024"
cd /opt/lacylights/backend
npm run build
```

#### 2. Missing node_modules

```bash
cd /opt/lacylights/backend
rm -rf node_modules package-lock.json
npm install --production
npm run build
```

## Import Issues

### Project Import Fails with Status Code 413

**Symptoms:**
- Importing a project shows "Failed to import project ... Received status code 413"
- `/var/log/nginx/lacylights-error.log` shows `client intended to send too large body`

**Cause:**
An import sends the whole project JSON in one request to `/graphql`. Pis set up
before nginx's `/graphql` block raised `client_max_body_size` use the nginx
default of 1 MB, so nginx rejects larger projects before the backend sees them.
Updating the frontend or backend does not change the nginx config.

**Solution:**
Run a platform update, which installs the current nginx config: choose
**lacylights-rpi** on the update page, or run this on the Pi:

```bash
sudo /opt/lacylights/scripts/update-repos.sh update lacylights-rpi
```

A Pi that has never had a platform update takes the first one from the update
page only: see
[Pis without the platform updater](UPDATING.md#pis-without-the-platform-updater).
A platform update keeps a file that was
[edited by hand](#nginx-config-was-edited-by-hand-and-was-not-updated).

**Alternative: edit the file by hand.** The file then counts as edited by hand:
later platform updates keep it, so it misses later nginx fixes.

Make sure `location /graphql` in `/etc/nginx/sites-available/lacylights` has these lines
(add any that are missing), then test and reload nginx:

```nginx
    location /graphql {
        client_max_body_size 100m;
        # ... existing proxy_pass and proxy_set_header lines ...
        proxy_connect_timeout 60s;
        proxy_send_timeout 120s;
        proxy_read_timeout 120s;
    }
```

```bash
ssh pi@lacylights.local
sudo nano /etc/nginx/sites-available/lacylights
sudo nginx -t && sudo systemctl reload nginx
```

Pis set up with an older `setup/06-nginx-setup.sh` may have no timeout lines in
`/graphql`, so nginx's 60s default applies. Without the 120s timeouts, a large import that
takes longer than a minute can fail with 504 while the backend still saves the project,
and importing again creates a duplicate.

If the Pi uses the captive-portal config (`/etc/nginx/sites-available/lacylights-captive`),
add `client_max_body_size 100m;` to its `location /graphql` block too.

Re-running `sudo ./setup/06-nginx-setup.sh` from an up-to-date `~/lacylights-setup`
installs the whole fixed config instead, but replaces any other local edits to that file.

## Getting More Help

### Collect Diagnostic Information

```bash
# Run all diagnostics
ssh pi@lacylights.local << 'EOF'
echo "=== System Info ==="
uname -a
cat /proc/device-tree/model

echo "=== Service Status ==="
sudo systemctl status lacylights --no-pager

echo "=== Recent Logs ==="
sudo journalctl -u lacylights -n 50 --no-pager

echo "=== Health Check ==="
~/lacylights-setup/utils/check-health.sh

echo "=== Network Status ==="
ip addr show
nmcli device status

echo "=== Disk Space ==="
df -h

echo "=== Memory ==="
free -h
EOF
```

### Where to Get Help

1. Review documentation in `docs/` directory
2. Run diagnostic scripts in `utils/` directory
3. Check GitHub issues
4. Open a new issue with diagnostic output
