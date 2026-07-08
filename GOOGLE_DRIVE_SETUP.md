# GridBackup: Google Drive Setup & Operations Guide

This guide covers configuring the **opt-in** Google Drive backup destination
via `rclone`. The gdrive profile is disabled by default — the installer only
enables its timer when you opt in through `.env`.

---

## 1. Opt In via Environment Configuration

Edit the protected environment file on the backup host:

```bash
sudo nano /etc/resticprofile/.env
```

**Required variables:**

```bash
ENABLE_GDRIVE="true"                    # Explicit opt-in for the 05:00 timer
GDRIVE_REMOTE="gdrive"                  # Must match the rclone remote name
GDRIVE_PATH="backups/my-server"         # Destination folder in your Drive
```

Setting a non-empty `GDRIVE_REMOTE` also counts as opting in, unless
`ENABLE_GDRIVE="false"` is set explicitly (an explicit false always wins).

`rclone` must be installed on the host — the installer checks for it when
gdrive is enabled.

---

## 2. Google Drive Authorization (Headless Setup)

Since a server usually has no browser, authorize the connection using your
local machine:

1. **Start config on the server:**
   ```bash
   sudo rclone config
   ```
   * `n) New remote` → Name: `gdrive` (must match `GDRIVE_REMOTE`)
   * Storage Type: `drive` (Google Drive)
   * `client_id` / `client_secret`: leave blank
   * Scope: `1` (Full access)
   * `Use auto config?`: **`n`**

2. **Authorize locally:**
   * The server prints a command like `rclone authorize "drive" "..."`.
   * Run that command on **your local computer**.
   * Follow the browser prompts to log in.
   * Copy the resulting JSON token from your local terminal.

3. **Finish on the server:**
   * Paste the token back into the server prompt.
   * Confirm with `y) Yes this is OK`, then `q) Quit config`.

4. **Verify connectivity:**
   ```bash
   sudo rclone lsd gdrive:
   ```

> [!IMPORTANT]
> Run `rclone config` as **root**: the backup service runs as root and reads
> `/root/.config/rclone/rclone.conf`.

---

## 3. Activate the Schedule

Re-run the installer so it picks up the opt-in and enables the timer:

```bash
sudo ./install.sh
```

Then initialise the repository (first time only) and smoke-test:

```bash
resticprofile --config /etc/resticprofile/profiles.yaml --name gdrive init
systemctl start resticprofile-backup@gdrive.service
journalctl -u resticprofile-backup@gdrive.service -f
```

The gdrive backup runs daily at **05:00**, serialised behind the local (02:00)
and cloud (04:00) runs via the shared host-wide lock.

---

## 4. Deactivating

Set `ENABLE_GDRIVE="false"` in `/etc/resticprofile/.env` and re-run
`sudo ./install.sh` — the timer is disabled automatically. Existing gdrive
snapshots remain in your Drive and stay restorable.
