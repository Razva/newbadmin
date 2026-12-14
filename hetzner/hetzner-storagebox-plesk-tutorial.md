# Plesk backups on Hetzner Storage Box (SMB/CIFS)

A step-by-step guide to storing Plesk backups on a Hetzner Storage Box, fixing insecure backup permissions, and recovering automatically from a common SMB connection problem.

This setup keeps Plesk in control of the backups. You can continue to use Backup Manager to restore individual websites, subscriptions, databases, mail and files. You do not need Acronis or a paid Plesk backup extension. A Hetzner Storage Box subscription is still required.

## Table of contents

- [Before you start](#1-before-you-start)
- [Prepare the Storage Box](#2-prepare-the-storage-box)
- [Configure the Linux mount](#3-configure-the-linux-mount)
- [Configure Plesk backups](#4-configure-plesk-backups)
- [Fix a broken Storage Box connection](#5-fix-a-broken-storage-box-connection)
- [Install automatic recovery (watchdog)](#6-install-automatic-recovery-watchdog)
- [Manage the watchdog](#7-manage-the-watchdog)
- [Troubleshooting](#8-troubleshooting)
- [Limitations and backup monitoring](#9-limitations-and-backup-monitoring)
- [Final checklist](#10-final-checklist)
- [References](#references)

## 1. Before you start

You need:

- A Linux server running Plesk with systemd. The package installation examples use Debian or Ubuntu.
- Root access via SSH.
- A Hetzner Storage Box with enough free space and a user that can write files.
- Working DNS and access to TCP port 445 on the Storage Box.

This guide uses `/stbox` as the mount point. A mount point is a local directory that gives access to a remote filesystem. The watchdog in this guide expects this exact path.

Run the commands as `root`. Start from a local directory:

```bash
cd /
```

Install the required tools (Debian or Ubuntu):

```bash
apt update
apt install cifs-utils keyutils util-linux procps
```

Check the Plesk backup location before making changes:

```bash
awk '$1=="DUMP_D" || $1=="DUMP_TMP_D" {print}' /etc/psa/psa.conf
```

The default backup directory is usually `/var/lib/psa/dumps`. `DUMP_D` is the backup directory; `DUMP_TMP_D` is the directory for temporary backup files.

> [!IMPORTANT]
> This is a community tutorial, not an official Plesk or Hetzner integration. Use a supported OS and kernel. Test the configuration before using it in production. Do not change or disconnect an existing backup repository while a backup, restore or Plesk update is running. Keep an independent, verified backup before changing production storage.

## 2. Prepare the Storage Box

### 2.1. Enable SMB access

In the Hetzner Console, open your Storage Box settings and enable SMB support. If your server is outside the Hetzner network, check whether you need to enable external access as well.

Use a separate Storage Box subaccount for each server if possible. Give it write access to its own backup directory.

Hetzner uses different share names for main accounts and subaccounts:

| Account | Example hostname | Share name |
| --- | --- | --- |
| Main account | `uXXXXX.your-storagebox.de` | `backup` |
| Subaccount | `uXXXXX-sub1.your-storagebox.de` | `uXXXXX-sub1` |

Replace `uXXXXX` and `sub1` in the examples with your own account details. Always use the hostname, not a fixed IP address. Hetzner can change the IP address of a Storage Box.

### 2.2. Save your credentials

Create a private file for your Storage Box username and password:

```bash
umask 077
touch /root/.storagebox
chown root:root /root/.storagebox
chmod 600 /root/.storagebox
nano /root/.storagebox
```

Add these two lines. Replace the example username and password:

```ini
username=uXXXXX-sub1
password=YOUR_STORAGE_BOX_PASSWORD
```

For a main account, use `username=uXXXXX` instead.

Save the file. Do not publish this file or put the password in `/etc/fstab`. If the file already exists and works, keep it.

## 3. Configure the Linux mount

### 3.1. Create the mount point

For a new mount, run:

```bash
mkdir -p /stbox
ls -la /stbox
```

The directory should be empty. Mounting remote storage over an existing directory hides its local files until you unmount the storage. Do not delete unexpected files; they may be older backups. If `/stbox` is already mounted, do not create a second mount over it.

### 3.2. Edit `/etc/fstab`

The `/etc/fstab` file tells Linux which filesystems to mount and which options to use.

```bash
cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d-%H%M%S)"
nano /etc/fstab
```

Add **one** of the following lines. Each entry must stay on a single line. If you already have an entry for `/stbox`, edit it instead of adding a second one.

**For a Storage Box subaccount:**

```fstab
//uXXXXX-sub1.your-storagebox.de/uXXXXX-sub1 /stbox cifs credentials=/root/.storagebox,vers=3.1.1,file_mode=0600,dir_mode=0700,_netdev,nofail,x-systemd.automount,x-systemd.idle-timeout=30min,x-systemd.mount-timeout=60s 0 0
```

**For a main Storage Box account:**

```fstab
//uXXXXX.your-storagebox.de/backup /stbox cifs credentials=/root/.storagebox,vers=3.1.1,file_mode=0600,dir_mode=0700,_netdev,nofail,x-systemd.automount,x-systemd.idle-timeout=30min,x-systemd.mount-timeout=60s 0 0
```

What the options do:

| Option | Meaning |
| --- | --- |
| `credentials=/root/.storagebox` | Read the username and password from the private file. |
| `vers=3.1.1` | Use SMB 3.1.1. |
| `file_mode=0600` | Only the owner can read and write files. |
| `dir_mode=0700` | Only the owner can access directories. |
| `_netdev` | This filesystem requires a network connection. |
| `nofail` | Allow Linux to boot if the remote storage is unavailable. |
| `x-systemd.automount` | Connect when a program first accesses `/stbox`. |
| `x-systemd.idle-timeout=30min` | Try to disconnect after 30 minutes without use. |
| `x-systemd.mount-timeout=60s` | Set a timeout for the mount operation, not for every file operation. |

> [!NOTE]
> Hetzner recommends adding the `seal` option to encrypt SMB traffic. SMB 3.1.1 alone does not guarantee encryption. Add `seal,` to the comma-separated options and test the connection before use. The encrypted configuration has not been validated with this tutorial. See [Hetzner's SMB/CIFS guide](https://docs.hetzner.com/storage/storage-box/access/access-smb-cifs/).

### 3.3. Apply the configuration

```bash
findmnt --verify --verbose
systemctl daemon-reload
```

Fix any reported configuration errors before continuing.

For a **new mount**, run:

```bash
systemctl start stbox.automount && ls /stbox >/dev/null
```

For an **existing mount**, the new options do not apply until you unmount and mount it again. Follow [section 5.3](#53-remount-without-rebooting) during a maintenance window, or reboot the server during planned maintenance. You do not need a reboot for a normal remount.

Systemd creates two units from `/etc/fstab`: `stbox.automount` and `stbox.mount`. The first starts the mount when needed. The second manages the actual SMB connection. Do not edit the generated files in `/run/systemd/generator/`.

### 3.4. Check the mount and permissions

```bash
findmnt -rn -t cifs -o TARGET,OPTIONS |
  grep '^/stbox ' |
  tr ',' '\n' |
  grep -E '^addr=|^file_mode=|^dir_mode='

stat -c '%a %U:%G %n' /stbox
```

Expected output (the IP address will be different):

```text
addr=192.0.2.10
file_mode=0600
dir_mode=0700
700 root:root /stbox
```

All IP addresses in this guide are examples. Do not copy them into your configuration.

### 3.5. Test writing a file

Run this test before using the mount for backups. The test first checks that `/stbox` is a CIFS mount. It creates a unique temporary file, displays its permissions and removes it.

> Run the entire block below. The parentheses run the commands in a separate shell, so errors and temporary settings do not affect your current terminal session.

```bash
(
    set -e
    cd /
    ls /stbox >/dev/null
    findmnt -rn -t cifs -o TARGET | grep -Fxq /stbox
    TESTFILE=$(umask 077; mktemp /stbox/.plesk-write-test.XXXXXXXX)
    printf 'Storage Box write test\n' > "$TESTFILE"
    stat -c '%a %U:%G %n' "$TESTFILE"
    rm -- "$TESTFILE"
    echo 'STORAGE BOX WORKING'
)
```

The file should have mode `600` and the test should finish with `STORAGE BOX WORKING`. If it fails, do not start a backup. See [Troubleshooting](#8-troubleshooting).

## 4. Configure Plesk backups

### 4.1. Set the backup directory

If `DUMP_D` already points to `/stbox`, skip this step.

For a new or empty backup repository, back up the Plesk configuration and edit it:

```bash
cp -a /etc/psa/psa.conf "/etc/psa/psa.conf.bak.$(date +%Y%m%d-%H%M%S)"
nano /etc/psa/psa.conf
```

Find the existing `DUMP_D` line and change it to:

```text
DUMP_D /stbox
```

Leave `DUMP_TMP_D` unchanged unless you have a separate reason to move temporary files. Save and check the new path:

```bash
awk '$1=="DUMP_D" || $1=="DUMP_TMP_D" {print}' /etc/psa/psa.conf
systemctl restart sw-cp-server
```

The restart may briefly interrupt access to the Plesk control panel. Test a new backup and a restore before relying on this setup.

> [!WARNING]
> If the previous directory contains backups, do not simply change the path or delete the old files. Plan a migration using the [official Plesk instructions](https://support.plesk.com/hc/en-us/articles/12377967588887-How-to-change-the-location-for-Plesk-backup-files-on-a-Linux-server). Preserve the entire repository, including hidden files such as `.discovered`, and confirm that the old restore points are available before removing any copies. Moving an existing backup repository is outside the scope of this tutorial.

> Plesk's official procedure for a local backup directory specifies `psaadm:psaadm` ownership and mode `755`. The CIFS configuration in this guide exposes root-owned files with stricter modes to satisfy secure dump checks. Do not assume this is compatible with every Plesk version or user-facing backup feature. Check Backup Manager, backup creation and restoration on your installation. Do not loosen permissions or change ownership blindly if a feature fails.

Plesk now sees `/stbox` as its local backup repository, even though the files are stored remotely. Plesk's internal pre-upgrade database dumps may also use this path. If the mount fails, Plesk updates can fail too.

### 4.2. Avoid insecure database dumps

An example Plesk update error is:

```text
... is created with insecure permissions '777' (expected '600')
```

You may find advice to set `PLESK_ALLOW_INSECURE_DUMPS=1`. This disables a security check. It is not needed as a routine setting if the mount permissions pass Plesk's checks. Fix the file and directory modes in `/etc/fstab` instead, as shown above. A custom entry in `psa.conf` may also disappear after Plesk updates.

See the [Plesk support article about insecure backup permissions](https://support.plesk.com/hc/en-us/articles/12377010033943-Unable-to-upgrade-Plesk-backup-is-created-with-insecure-permissions).

### 4.3. Set the backup schedule

In Plesk, go to **Tools & Settings > Backup Manager > Schedule**.

Example schedule for daily restore points:

| Setting | Value |
| --- | --- |
| Run this backup task | Daily (choose a quiet time) |
| Use incremental backup | Enabled |
| Perform full backup | Weekly |
| Maximum number of full backup files to store | 2 |
| Back up | Configuration, mail, files and databases, as needed |
| Storage | Server storage (the repository is on `/stbox`) |

Check **Backup Manager > Settings** for a global full-backup limit as well.

Why keep two full backups? An incremental backup depends on earlier backups in its chain. If you keep only one full backup, Plesk can delete the previous chain when it creates a new full backup. Your restore history then starts again.

Keeping two weekly chains usually gives you 7–14 daily restore points after the schedule has built up, provided all backups succeed and manual backups do not affect rotation. It is not an exact seven-day retention policy. You need space for two full backups plus the incrementals. Plesk also backs up databases in full during incremental backups.

Manual full backups can affect Plesk's rotation rules. See [Global Backup Settings](https://docs.plesk.com/en/administrator-documentation/files/backups-and-restoration/global-backup-settings/). Never manually delete individual files from an incremental chain to save space.

## 5. Fix a broken Storage Box connection

### 5.1. Understand the problem

A Storage Box IP address can change. A CIFS client may keep using an old address. The mount can appear active even when files cannot be accessed. If the credentials and network connection are valid, a new mount may fix the problem.

Typical errors:

```text
ls: cannot open directory '.': Host is down
```

```text
ERROR while trying to backup MySQL database ('umask 077; touch /stbox/mysql.preupgrade....dump.gz' failed with 1)
```

The second error means Plesk could not create or update the dump file. It is not necessarily a database problem. `Host is down` also has other possible causes; check the connection before deciding.

### 5.2. Compare the mounted IP with DNS

Run:

```bash
cd /
HOST=$(awk '$2=="/stbox" && $3=="cifs" {split($1,a,"/"); print a[3]; exit}' /etc/fstab)
echo "Storage Box: $HOST"
getent ahostsv4 "$HOST"

findmnt -rn -t cifs -o TARGET,OPTIONS |
  grep '^/stbox ' | tr ',' '\n' | grep '^addr='
```

For example, DNS may return `192.0.2.20`, but the mounted address may be `192.0.2.10`. A difference suggests that the connection may be stale (using an old address).

Check whether the server can reach the SMB port:

```bash
if timeout 5 bash -c 'echo >/dev/tcp/$1/445' _ "$HOST"; then
    echo 'SMB REACHABLE'
else
    echo 'SMB UNREACHABLE'
fi
```

A reachable port does not prove that login or file access works. Check logs too:

```bash
systemctl status stbox.mount stbox.automount --no-pager
journalctl -k --since today --no-pager |
  grep -Ei 'CIFS|SMB|reconnect|host is down' | tail -50
```

`CIFS VFS: Send error in SessSetup = -13` means the SMB session was denied. Check credentials and access settings, but remember that the same error was also seen with a stale IP.

### 5.3. Remount without rebooting

Before disconnecting the mount, check Plesk for active backups, restores and updates. Leave `/stbox` in every SSH session that is using it.

```bash
cd /
ps -eo pid,stat,cmd | grep -Ei \
  '[b]ackupmng|[p]leskbackup|[p]leskrestore|[p]mmcli|[p]mm-ras|[p]lesk.*installer|[a]utoinstaller|[m]ysqldump|[m]ariadb-dump'
```

This is only a process check. It cannot find every possible task. If the watchdog is already installed, pause it for maintenance using section 7 and wait for any active check to finish.

When it is safe to disconnect, run:

```bash
systemctl stop stbox.automount stbox.mount &&
systemctl daemon-reload &&
systemctl start stbox.automount &&
ls /stbox >/dev/null
```

If a command fails, stop and investigate. Do not use forced or lazy unmounts (`umount -f` or `umount -l`). Restore the automount when safe if it was stopped. Repeat the IP, permission and write checks in sections 3.4 and 3.5. Do not allow backups until the remote mount is confirmed.

If the mount is busy, check:

```bash
journalctl -u stbox.mount -n 30 --no-pager
fuser -vm /stbox
```

Leave the mount in any shell that is using it and wait for tasks to finish. Do not kill backup processes to release the mount. `fuser` can itself be slow on an unavailable filesystem.

### 5.4. Why the idle timeout is not enough

Check the active configuration:

```bash
systemctl show stbox.automount -p TimeoutIdleUSec
systemctl show stbox.mount -p ActiveEnterTimestamp
```

The expected idle timeout is `30min`. Systemd only tries to unmount a filesystem after it becomes idle. Even with a correctly configured timeout, a mount may stay active for a long time and use an outdated IP address. The next section adds a watchdog to detect this problem.

## 6. Install automatic recovery (watchdog)

A watchdog is a small program that checks a system regularly and tries to fix a known problem.

This watchdog runs every five minutes. It reads the hostname from `/etc/fstab`, compares the mounted IPv4 address with DNS, and tries a normal remount if they differ. It skips recovery if it finds an active Plesk operation. It does not force-unmount a busy filesystem. It also leaves an intentionally stopped automount alone.

The watchdog has three files: a Bash script, a systemd service (runs the script once), and a systemd timer (runs the service regularly). They work with the existing mount units. No new entry is needed in `/etc/fstab`.

### 6.1. Create the script

Run as root, outside `/stbox`. Review the script before using it on a production server.

```bash
cd /
cat > /usr/local/sbin/stbox-watchdog.sh <<'EOF'
#!/bin/bash

set -euo pipefail

MOUNT="/stbox"
UNIT="stbox.mount"
AUTOMOUNT="stbox.automount"

# Prevent concurrent watchdog executions
exec 9>/run/stbox-watchdog.lock
flock -n 9 || exit 0

# Automatically identify the Storage Box hostname
HOST=$(awk '$2=="/stbox" && $3=="cifs" {
    split($1,a,"/"); print a[3]; exit
}' /etc/fstab)

if [ -z "$HOST" ]; then
    echo "ERROR: Storage Box hostname not found in fstab"
    exit 1
fi

# Respect an intentionally stopped automount
systemctl is-active --quiet "$AUTOMOUNT" || exit 0

# Identify the mounted CIFS IP without accessing remote storage
get_mounted_ip() {
    findmnt -rn -o TARGET,FSTYPE,OPTIONS |
        awk '$1=="/stbox" && $2=="cifs" {
            n=split($3,a,",")
            for(i=1;i<=n;i++)
                if(a[i] ~ /^addr=/) {
                    sub(/^addr=/,"",a[i])
                    print a[i]
                }
        }'
}

MOUNTED_IP=$(get_mounted_ip)

# Nothing to repair if the filesystem is not mounted
[ -n "$MOUNTED_IP" ] || exit 0

# This watchdog handles IPv4 mounts
case "$MOUNTED_IP" in
    *:*) exit 0 ;;
esac

# Resolve the current Storage Box IPv4 addresses
DNS_IPS=$(timeout 10 getent ahostsv4 "$HOST" |
    awk '{print $1}' | sort -u) || {
    echo "ERROR: DNS resolution failed for $HOST"
    exit 1
}

[ -n "$DNS_IPS" ] || exit 1

# No action required if the mounted IP is still valid
if grep -Fxq "$MOUNTED_IP" <<< "$DNS_IPS"; then
    exit 0
fi

echo "WARNING: Stale CIFS mount detected"
echo "Hostname: $HOST"
echo "Mounted IP: $MOUNTED_IP"
echo "DNS IPs: $DNS_IPS"

# Avoid interfering with active Plesk operations
if pgrep -f 'backupmng|pleskbackup|pleskrestore|pmmcli|pmm-ras|plesk.*installer|autoinstaller|mysqldump|mariadb-dump' >/dev/null; then
    echo "Plesk operation detected. Recovery postponed."
    exit 0
fi

# Stop the CIFS mount without forcing an unmount
if ! systemctl stop "$UNIT"; then
    echo "ERROR: Unable to unmount safely"
    exit 1
fi

# Ensure the automount remains active
if ! systemctl is-active --quiet "$AUTOMOUNT"; then
    echo "ERROR: Automount is no longer active"
    exit 1
fi

# Establish a fresh CIFS connection
if ! systemctl start "$UNIT"; then
    echo "ERROR: Unable to remount Storage Box"
    exit 1
fi

NEW_IP=$(get_mounted_ip)

# Verify the recovered connection
if grep -Fxq "$NEW_IP" <<< "$DNS_IPS"; then
    echo "SUCCESS: Storage Box remounted at $NEW_IP"
else
    echo "ERROR: Unexpected mounted IP: $NEW_IP"
    exit 1
fi
EOF
chmod 750 /usr/local/sbin/stbox-watchdog.sh
```

You can use the same script on servers with different Storage Box accounts, as long as each uses `/stbox` and the same automount setup. If you choose a different mount path, you must also change the unit names and every hard-coded `/stbox` reference in the script.

### 6.2. Create the systemd service

```bash
cat > /etc/systemd/system/stbox-watchdog.service <<'EOF'
[Unit]
Description=Hetzner Storage Box CIFS watchdog
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/stbox-watchdog.sh
TimeoutStartSec=180
EOF
```

### 6.3. Create the systemd timer

```bash
cat > /etc/systemd/system/stbox-watchdog.timer <<'EOF'
[Unit]
Description=Check Storage Box connection every 5 minutes

[Timer]
OnBootSec=2min
OnUnitInactiveSec=5min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
```

The timer runs the first check after boot and then about five minutes after the previous check finishes. It may run immediately when you enable it on a server that has already been running for some time.

### 6.4. Enable and test the watchdog

Make sure no backup, restore or update is running and all your shells are outside `/stbox`.

```bash
cd /
bash -n /usr/local/sbin/stbox-watchdog.sh &&
systemctl daemon-reload &&
systemctl enable --now stbox-watchdog.timer &&
systemctl start stbox-watchdog.service
```

The timer starts automatically after future reboots. You do not need to enable the service separately.

Check the result:

```bash
systemctl status stbox-watchdog.timer --no-pager
systemctl list-timers stbox-watchdog.timer
journalctl -u stbox-watchdog.service -n 30 --no-pager
```

The timer should be `active (waiting)`. The service normally finishes with `Succeeded` when there is no stale IP to repair. A successful exit may also mean the mount was absent, the check was skipped or recovery was postponed. It does not prove that file access works.

Example of a successful recovery (addresses and hostname are examples):

```text
WARNING: Stale CIFS mount detected
Hostname: uXXXXX-sub1.your-storagebox.de
Mounted IP: 192.0.2.10
DNS IPs: 192.0.2.20
SUCCESS: Storage Box remounted at 192.0.2.20
```

Systemd may also warn that `stbox.automount` can activate `stbox.mount` again. This is expected because the watchdog keeps the automount running.

After recovery, run the write test in section 3.5. Check the actual backup status in Plesk too.

## 7. Manage the watchdog

### 7.1. Useful commands

| Action | Command |
| --- | --- |
| Run a check now | `systemctl start stbox-watchdog.service` |
| Check the timer | `systemctl status stbox-watchdog.timer --no-pager` |
| Show the next run | `systemctl list-timers stbox-watchdog.timer` |
| Read recent logs | `journalctl -u stbox-watchdog.service -n 50 --no-pager` |
| Follow logs live | `journalctl -fu stbox-watchdog.service` |
| Pause scheduled checks | `systemctl stop stbox-watchdog.timer` |
| Resume scheduled checks | `systemctl start stbox-watchdog.timer` |
| Disable the timer permanently | `systemctl disable --now stbox-watchdog.timer` |
| Enable the timer again | `systemctl enable --now stbox-watchdog.timer` |

Stopping the timer does not stop a check that has already started. Wait for it to finish before working on the mount. Check `systemctl status stbox-watchdog.service`.

### 7.2. Remove the watchdog

This only removes the watchdog. It does not remove Plesk backups or the CIFS mount.

```bash
systemctl disable --now stbox-watchdog.timer
systemctl status stbox-watchdog.service --no-pager
```

Wait until the service is no longer running, then run:

```bash
rm /etc/systemd/system/stbox-watchdog.timer \
   /etc/systemd/system/stbox-watchdog.service \
   /usr/local/sbin/stbox-watchdog.sh
systemctl daemon-reload
```

## 8. Troubleshooting

| Problem | What to check |
| --- | --- |
| `Host is down` | DNS and mounted IP, SMB port 445, CIFS logs. |
| `Permission denied` or session setup error `-13` | Credentials, SMB support, subaccount access, stale connection. |
| Insecure dump permissions | `file_mode=0600`, `dir_mode=0700`, ownership and actual Plesk checks. |
| `No space left on device` | Storage Box quota and local temporary storage. |
| Watchdog cannot unmount | Shells inside `/stbox`, open files, running Plesk tasks. |
| Watchdog says `Succeeded`, but files are unavailable | Run the write test; the watchdog does not check all connection failures. |
| Backup Manager does not show old backups | Check `DUMP_D`, repository metadata and `.discovered`; do not delete files. |

Useful additional commands:

```bash
df -h /stbox
uname -r
mount.cifs -V
cat /proc/fs/cifs/DebugData
journalctl -u stbox.mount -n 50 --no-pager
```

These commands may be slow if the remote filesystem is not responding. Do not publish logs containing account details, internal hostnames or credentials.

If a fresh mount is needed to test the account without changing the existing mount, create a separate empty test directory:

```bash
mkdir -p /mnt/stbox-test
SOURCE=$(awk '$2=="/stbox" && $3=="cifs" {print $1; exit}' /etc/fstab)
mount -t cifs "$SOURCE" /mnt/stbox-test \
  -o credentials=/root/.storagebox,vers=3.1.1,file_mode=0600,dir_mode=0700
```

If you use `seal` in your production mount, include it in the test options. 

> Run the entire block below. The parentheses run the commands in a separate shell, so errors and temporary settings do not affect your current terminal session.

Only after the mount succeeds, run:

```bash
(
    set -e
    findmnt -rn -t cifs -o TARGET | grep -Fxq /mnt/stbox-test
    TESTFILE=$(umask 077; mktemp /mnt/stbox-test/.plesk-write-test.XXXXXXXX)
    printf 'Write test\n' > "$TESTFILE"
    rm -- "$TESTFILE"
    echo 'STORAGE BOX WORKING'
)
```

Clean up the temporary mount when you have finished:

```bash
cd /
umount /mnt/stbox-test
```

If a Plesk update previously failed at the pre-upgrade dump step, retry only after storage access is healthy and you have a verified backup. During a maintenance window, you can use `plesk installer update` to retry an available update.

## 9. Limitations and backup monitoring

The watchdog is a workaround for a specific problem. It is not a complete backup monitoring system.

- It checks IPv4 address changes. It skips IPv6 and unmounted connections. It does not detect failures when the IP stays the same, full storage, bad credentials or every network failure.
- A DNS change does not always mean a working connection is broken. The script uses an address mismatch as its recovery trigger.
- The process check reduces the chance of interrupting Plesk, but a new task can start after the check. A normal unmount can still fail if the mount is busy. Disable the timer for planned maintenance when necessary.
- If a remount fails and leaves the filesystem unmounted, the next watchdog run can skip it. The automount should try again when accessed. Check the logs if it does not work.
- The mount options control the Linux client's permissions. They do not replace Storage Box access controls or encryption. `nofail` allows boot without storage; if both mount and automount are stopped, `/stbox` may be a normal local directory. Check the actual mount before running backups.
- The idle timeout does not guarantee a fresh connection. Older CIFS clients may have problems handling IP address changes. Keep your kernel and OS supported and updated.

**Monitor backup success separately.** For example, use Zabbix to alert when no successful daily Plesk backup has completed in the last 26 hours. Also monitor available storage, and regularly test a restore. Do not use a file timestamp or watchdog exit code alone as proof that a backup succeeded.

### Tested behavior

The watchdog has been tested on Linux with Plesk. It detected a stale IPv4 address and successfully remounted the Storage Box. It also refused to unmount a busy filesystem when a shell was inside the mount directory. These tests do not cover every failure mode or Plesk version. The optional encrypted mount and setup of a new backup repository have not been validated end to end. Test backups and restores in your own environment before relying on this configuration.

## 10. Final checklist

- [ ] Storage Box account has SMB and write access.
- [ ] Credentials file is private (mode `600`).
- [ ] `/etc/fstab` uses the correct hostname, share and permissions.
- [ ] `/stbox` is mounted as CIFS, and the write test passes.
- [ ] Plesk uses the correct backup directory; old backups are preserved.
- [ ] Backup schedule and retention are configured for the available storage.
- [ ] Watchdog timer is enabled, active and free of unexpected errors.
- [ ] A new Plesk backup completes without an insecure-dump override.
- [ ] A test restore succeeds.
- [ ] Backup age and remaining storage space are monitored.

## References

- Hetzner: [Storage Box overview](https://docs.hetzner.com/storage/storage-box/general/) and [SMB/CIFS access](https://docs.hetzner.com/storage/storage-box/access/access-smb-cifs/).
- Plesk: [Change the backup directory](https://support.plesk.com/hc/en-us/articles/12377967588887-How-to-change-the-location-for-Plesk-backup-files-on-a-Linux-server), [local backup structure](https://support.plesk.com/hc/en-us/articles/12377966554135-Local-backup-structure-in-Plesk-for-Linux) and [insecure dump permissions](https://support.plesk.com/hc/en-us/articles/12377010033943-Unable-to-upgrade-Plesk-backup-is-created-with-insecure-permissions).
- Plesk: [Scheduling backups](https://docs.plesk.com/en-US/obsidian/administrator-guide/backing-up-and-restoration/scheduling-backups.59264/), [incremental backup](https://docs.plesk.com/en/administrator-documentation/files/backups-and-restoration/incremental-backup/) and [backup rotation](https://docs.plesk.com/en/administrator-documentation/files/backups-and-restoration/global-backup-settings/).
- systemd: [Mount units](https://www.freedesktop.org/software/systemd/man/latest/systemd.mount.html), [automount units](https://www.freedesktop.org/software/systemd/man/latest/systemd.automount.html) and [timers](https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html).
