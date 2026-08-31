# SSH Quota Guard

A tool for monitoring per-user data traffic for each SSH user individually on a Debian/Ubuntu server, and automatically blocking/deleting the account once the allowed limit is exceeded.

The tool now comes with a modern **web dashboard** (light/dark mode, port 8001, protected by username and password) alongside the older interactive terminal dashboard, which is still available. See the "Web Dashboard" section below.

## How It Works (Briefly)

- Relies on **iptables (mangle table) + owner module + CONNMARK** to tie each user's UID to both outbound and inbound traffic together (not just OUTPUT as in traditional tricks).
- A **cumulative** usage counter is stored in a text file per user, since your limit is monthly/yearly, not instantaneous.
- On exceeding the limit: a **grace period** begins (`GRACE_PERIOD_SECONDS`, 15 minutes by default) and is logged as a warning; only after it ends are sessions terminated immediately (`pkill`), followed by executing `BLOCK_ACTION` (delete or lock), and safely attempting to clean up the user's row from the SSH Plus panel's database file.
- **Automatic backup** (`AUTO_BACKUP`) of the `users.conf` file and the `data/` folder is taken before any sensitive operation (an actual block, or adding/editing/deleting/resetting a user), keeping only a limited number of the most recent backups.
- A **shared (global) lock** between `guard.sh`, `manage_user.sh`, and `setup_rules.sh` prevents any conflict if they run at the same moment.
- **Validation of every username** before it's used in any iptables/sed/grep command, to prevent a corrupted line in `users.conf` from breaking the tool.
- Everything is recorded in a detailed log file.

## Installation

```bash
sudo bash install.sh
```

This will:
1. Copy the tool to `/opt/ssh-quota-guard`
2. Activate iptables rules for any users already present in `conf/users.conf`
3. Add a cron job that runs every 5 minutes (`/etc/cron.d/ssh-quota-guard`)
4. Add an `@reboot` job to automatically re-activate the rules after any server restart

## Uninstalling

```bash
sudo bash uninstall.sh
```

It asks you to type `DELETE` to confirm (or pass `--yes`/`-y` to skip confirmation in automated scripts), then it will:
1. Stop and remove the web dashboard service (`ssh-quota-guard-web.service`).
2. Stop and remove the cron job first (so `guard.sh` doesn't run during removal).
3. Properly clean up the iptables rules for every monitored user in `users.conf` (individual chains before the main chains), with an additional check for any leftover `QUOTA_*` chains.
4. Delete the main chains (`QUOTA_OUT_MARK` / `QUOTA_IN_RESTORE`) and their jumps from `OUTPUT`/`INPUT`.
5. Take one final backup of `users.conf`, the data, the log, and the dashboard's login credentials into `/root/ssh-quota-guard-uninstall-backup-<timestamp>/`, **outside** the installation folder (it is not deleted automatically — remove it manually later if you want).
6. Delete the entire installation folder `/opt/ssh-quota-guard`.

**Important:** this script **does not delete any actual user account from the system**, and it does not undo any deletion `guard.sh` already performed (`userdel -r` is final). It only stops monitoring the currently tracked users and removes the tool's firewall rules, installation folder, and web dashboard.

## Updating an Existing Installation

If the tool is already installed and running on the server and you want to apply new updates (dashboard code, bin scripts) without losing any data:

```bash
sudo ./update.sh
```

This script is **safe on any currently running installation** and never touches: `users.conf`, the `data/` folder (cumulative usage), `logs/`, `backups/`, or the web dashboard's login credentials (`webui_auth.conf`). It only updates:
- the `bin/*.sh` and `bin/*.py` scripts
- the web dashboard files `web/*`
- the systemd service (and restarts it to apply the new server code, keeping the same previously configured port)
- it merges any new setting key added to `settings.conf` in the source, without deleting or overwriting your existing values

It also automatically takes an extra backup into `backups/pre_update_<timestamp>/` before making any change.

## Web Dashboard

After installation, a modern web dashboard (light/dark mode, responsive design) opens at:

```
http://<SERVER_IP>:8001
```

- During installation you're asked to set a username and password for accessing the dashboard (completely separate from the SSH accounts themselves).
- You can change these credentials later from within the dashboard itself (the "Settings" tab → "Change dashboard login credentials"), or from the terminal:
  ```bash
  sudo python3 /opt/ssh-quota-guard/bin/set_webui_creds.py <username> <password>
  ```
- The dashboard runs as a persistent `systemd` service (`ssh-quota-guard-web.service`) that automatically restarts when the server reboots:
  ```bash
  sudo systemctl status ssh-quota-guard-web    # status
  sudo systemctl restart ssh-quota-guard-web   # restart
  sudo journalctl -u ssh-quota-guard-web -f    # follow the service log
  ```
- Every administrative action in the dashboard (adding/editing/resetting/stopping a user, running a scan, syncing iptables) is actually carried out by calling the same original bash scripts (`manage_user.sh`, `guard.sh`, `setup_rules.sh`) — there is no duplicated or divergent logic between the dashboard and the command line.
- **Security note:** port 8001 is open on all interfaces by default. If the server is directly exposed to the internet, it's best to restrict access to it via the firewall (e.g. `ufw allow from <trusted_IP> to any port 8001`) or use a VPN/SSH tunnel to access it instead of opening it publicly.

## Daily Usage (After Installation)

### Interactive Dashboard (Easiest)

```bash
sudo /opt/ssh-quota-guard/bin/dashboard.sh
```

An interactive numbered menu right from the terminal, covering all the tool's operations (viewing users, a usage report, adding/editing/deleting/resetting a user, running a manual scan, syncing iptables rules, following the log, and even restoring a backup) without needing to memorize any command. You can just leave it open and navigate by number until you choose "exit".

### Adding a New User After Creating Them in the SSH Plus Panel

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh add ali 5000
```
(here `ali` is the username and `5000` means 5000 megabytes = ~5GB)

### Editing an Existing User's Limit

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh update ali 10000
```

### Stopping Monitoring for a User (Without Deleting Their System Account)

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh remove ali
```

### Resetting Usage on Subscription Renewal (Monthly/Yearly)

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh reset ali
```

**Important:** since the panel (SSH Plus) is what controls the account's expiration date, and you mentioned that your limit is on data only, regardless of duration — the tool **does not reset usage automatically**. You need to run the `reset` command manually (or hook it into your own subscription renewal script, if you have one) every time a user's subscription is renewed, otherwise their old usage will keep accumulating.

### Viewing a Specific User's Status

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh status ali
```

### Listing All Monitored Users

```bash
sudo /opt/ssh-quota-guard/bin/manage_user.sh list
```

### Visual Report with a Progress Bar for Each User

```bash
sudo /opt/ssh-quota-guard/bin/report.sh
```

### Following the Log Live

```bash
tail -f /opt/ssh-quota-guard/logs/guard.log
```

## Configuration Files

- `conf/users.conf` — a list of `username:limit_mb` (it's best not to edit this manually — use `manage_user.sh` or the web dashboard)
- `conf/webui_auth.conf` — the web dashboard's login credentials (username + a salted password hash; the password itself is never stored). Don't edit this manually — use `set_webui_creds.py` or the Settings tab inside the dashboard.
- `conf/settings.conf` — general settings, most importantly:
  - `BLOCK_ACTION="delete"` — permanent deletion (the default, per your request). Change it to `"lock"` if you'd rather just lock the account instead of permanently deleting it.
  - `CLEAN_PANEL_DB="yes"` and `PANEL_DB_FILE="/root/users.db"` — automatically clean up the user's row from the panel's database file after deletion.
  - `GRACE_PERIOD_SECONDS=900` — the delay (in seconds) between the moment the overage is detected and the actual block being executed. It gives you a window to manually raise the limit if the overage was unexpected, instead of an immediate, irreversible delete/lock. Set it to `0` to go back to the old behavior (immediate execution).
  - `AUTO_BACKUP="yes"` and `BACKUP_DIR` and `BACKUP_RETENTION_COUNT=20` — automatic backup of `users.conf` and the `data/` folder before any sensitive operation.
  - `MAX_LOCK_WAIT_SECONDS=30` — the maximum time `manage_user.sh`/`setup_rules.sh` will wait to acquire the shared lock before giving up.

## Very Important Notes Before Real-World Use

0. **Important note: running under cron vs. running manually.** The default cron environment on most Debian/Ubuntu systems runs commands with a very limited `PATH` variable (often just `/usr/bin:/bin`), while essential commands the tool depends on, like `userdel` and `usermod`, actually live in `/usr/sbin`. The tool solves this automatically by setting a full, explicit `PATH` inside `common.sh`, and checks that every required command (`userdel`, `usermod`, `passwd`, `pkill`, `iptables`, `flock`, `awk`) exists at the start of any script, immediately printing a clear `[FATAL]` message if one is missing — instead of a silent failure later that only shows up as different behavior between manual and automatic runs (like a session being cut without the account actually being deleted). Watch `logs/guard.log` after adding the cron job for the first time to make sure no `[FATAL]` message like this appears.

1. **Test first on a single trial user** with a very small limit (e.g. 5 megabytes) and watch the tool's full behavior (grace period + log warning + cutoff + deletion + iptables cleanup) before enabling it on real accounts, because `BLOCK_ACTION=delete` is a **final, irreversible action**, even with the grace period and backups in place.
   - During the grace period, `WARN` messages will appear in the log file showing that the user has exceeded their limit and how much time remains before actual execution. Watch these messages with `tail -f logs/guard.log` to understand the real execution timing.
   - The automatic backups (`backups/`) preserve the state of `users.conf` and usage before every sensitive operation, but they **cannot restore a user account that was deleted from the system itself** (`userdel -r` actually erases the user from Linux, regardless of the tool's own backups).
2. Deletion via `userdel -r` **completely wipes the user's home directory**. Make sure the panel isn't storing anything important there that you'll need later.
2.1. **Automatic cleanup of users.conf after an actual deletion.** When `BLOCK_ACTION=delete` executes successfully, the tool automatically removes the user's line from `conf/users.conf` after deletion (logged), so it doesn't stay registered in the monitoring list forever and produce a useless "not found on system, skipping" message every cycle. With `BLOCK_ACTION=lock`, however, the line intentionally stays in `users.conf`, because the account still exists on the system (just locked) and may be manually unlocked later.
3. I wasn't able to verify the exact internal format of your panel's `/root/users.db` file (v3.0.1), so the `clean_panel_db_entry` mechanism operates cautiously (automatic backup + matching the username as a whole word only). Manually check the first real run to make sure it deleted the correct line and didn't break the rest of the file. If you notice a problem, temporarily disable `CLEAN_PANEL_DB` and rely only on the system account deletion (which is usually enough to make the user disappear from the panel).
4. Make sure the new iptables rules don't conflict with any NAT/Redirect rules your panel uses for the Websocket port (check `iptables -t nat -L -n -v` before installing).
5. The tool's accuracy depends entirely on the traffic actually going through processes running directly under the user's own UID (a normal SSH tunnel). If the panel uses any intermediary/proxy that runs under a shared user privilege (like `nobody` or a unified service user) for all connections, the counting will not be fully accurate, because all traffic will be attributed to that intermediary's UID instead of the real user. I noticed `open.py` and `proxy.py` files inside `/etc/SSHPlus` on the server — it's worth checking whether these run under each user's own privilege separately or under a unified privilege, since this directly affects measurement accuracy.

---

> ⚠️ **Warning — Required Prerequisite:** this tool assumes an existing **SSH Plus** panel installation on the server. You **must install SSH Plus first**, before running `install.sh`. This tool does not create SSH accounts or manage subscriptions/expiration on its own — it only monitors and enforces data limits on top of accounts that already exist through SSH Plus.

---

<div align="center">

Built with 💛 by **Hadi Gold**
from **WORM SYSTEM**

</div>
