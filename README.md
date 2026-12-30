> [!IMPORTANT]
> Only the latest versions of UniFi OS, the Network Application and the U5G Max firmware will be supported.
> Ubiquiti occasionally changes things, and I neither can nor want to have to deal with a multitude of different ways of functioning (such as the transition from MongoDB to PostgreSQL).
>
> I actively use `u5gmax-bandfixer` myself, so if any issues arise after an update, I have a strong personal interest in fixing them quickly.
<p align="center"><img src="assets/menu.gif" alt="u5gmax-bandfixer interactive menu" width="600"></p>
<p align="center">
  <img src="assets/n28_lock.png" alt="4G/LTE with 5G n28" width="400"><br>
  <sub><b>4G/LTE with 5G n28 (even though n1 is available, U5G stays stuck on n28)</b></sub>
</p>
<p align="center">
  <img src="assets/n1_lock.png" alt="4G/LTE with 5G n1" width="400"><br>
  <sub><b>4G/LTE, U5G forced to 5G n1</b></sub>
</p>

# u5gmax-bandfixer

**Persistent 4G-LTE/5G band enforcement for the UniFi U5G-Max modem, managed automatically from your UCG/UDM.**  
Works natively with UniFi Network (**PostgreSQL**).

> Based on [u5gmax-bandfix](https://github.com/royrijpma/u5gmax-bandfix) by [royrijpma](https://github.com/royrijpma) ([MIT](LICENSE)).

## Why This Exists

On many 5G networks, long-range bands (e.g. **`n28`**) penetrates walls better than higher-capacity mid-band frequencies, so the U5G-Max often locks onto long-range bands and stays stuck there — even when faster 5G bands (e.g. **`n78`**, **`n1`**) are available. Depending on your location, full 4G/LTE carrier aggregation (combining multiple bands) can also deliver significantly more bandwidth than staying stuck on a slower low-band 5G frequency.

Manual `uiwwand-ctl` changes don't stick because:
- **No UniFi UI support:** UniFi Network does not expose cellular band locking.
- **Silent controller resets:** Provisioning/reconfiguration resets radio preferences back to all bands.
- **Ephemeral modem storage (`tmpfs`):** Every modem reboot wipes SSH keys, host keys, and manual band settings.

`u5gmax-bandfixer` runs persistently from `/data/u5gmax-bandfixer/` on your UCG/UDM and enforces your allowed band list. By **disabling** unwanted, slower, or carrier-restricted frequency bands, you can keep the modem compliant with ISP requirements or force it onto faster frequencies **(provided that the bands are available on the cell tower and the signal strength is sufficient)**. It also checks compliance and self-heals SSH keys and band configurations automatically.

<details>
<summary><b>4G/5G DSS Shutdown → 5G migration (in applicable regions)</b></summary>

<br>

If your carrier shuts down 4G/5G DSS on a frequency and migrates it to a dedicated 5G band (e.g., 4G/LTE `B1` → 5G `n1`, as with Deutsche Telekom), that 4G/LTE band is no longer available at migrated sites. If your U5G-Max previously aggregated that 4G/LTE band while stuck on a low-band 5G frequency like `n28` for example, it could lose an entire frequency band — and because it stays stucked, it cannot use the migrated 5G band either, resulting in a noticeable drop in bandwidth. Excluding this low-band 5G frequency with this tool lets the modem switch to the migrated 5G band (provided it is received with sufficient signal strength at your location).

</details>

### Fixed Wireless Access (FWA)

Many **Fixed Wireless Access (FWA)** providers enforce strict technical requirements for customer equipment, specifying precisely which frequency bands must stay active and which must remain permanently disabled. Keeping a U5G-Max compliant with these ISP specifications requires persistent band control.

---

## Installation

### Requirements
- **UCG/UDM** with root SSH access
- **UniFi U5G-Max** (`UMBBE*`) adopted in UniFi Network
- **Device SSH enabled** in UniFi Network: **Settings → Updates → Application "Network" → Device Updates → Device SSH Authentication**

### One-Line Install

SSH into your UCG/UDM as `root` and run:

```bash
curl -fsSL https://raw.githubusercontent.com/ManuelDrescher/u5gmax-bandfixer/main/install.sh | bash
```


<details>
<summary><b>What <code>install.sh</code> does</b></summary>

1. Verifies connectivity to the local UniFi Network PostgreSQL database.
2. Launches the **Interactive Band Builder** to select your 4G/LTE and 5G NR bands.
3. Installs `sshpass` via `apt-get` if missing.
4. Reads Device SSH credentials and the adopted U5G-Max IP from the local UniFi database.
5. Generates a dedicated `ed25519` key pair, scans the modem host key, and installs the public key on the U5G-Max (`/etc/dropbear/authorized_keys` and `~/.ssh/authorized_keys`).
6. Reads the active SIM ICCID and writes `/data/u5gmax-bandfixer/config` (`chmod 600`).
7. Downloads (verified via `curl -fsSL` + `bash -n`) and installs all scripts to `/data/u5gmax-bandfixer/` and the CLI to `/usr/local/sbin/u5gmax-bandfixer`.
8. Installs `/etc/cron.d/u5gmax-bandfixer` (`@reboot` + `*/2`) and runs the initial band fix immediately.

</details>

> [!NOTE]
> After the initial installation and first application of your band settings, the UniFi OS (Web-UI) may be briefly unresponsive for a few seconds. It also takes a moment for the U5G-Max to switch over to the selected bands. **Don`t worry!**

---

## Usage & Interactive Band Builder

Open the live status dashboard & interactive menu (shown at the top of this page):

```bash
u5gmax-bandfixer
```

Or invoke any action directly via CLI:

| Command | Menu | Description |
| :--- | :--- | :--- |
| `u5gmax-bandfixer` | **Menu** | Open the interactive dashboard (live serving band, signal quality, active 4G/LTE & 5G NSA/SA serving cell with 10 s auto-refresh, DB & cron status). |
| `u5gmax-bandfixer check` | `1)` | Run `band-fix.sh` immediately to check and enforce configured bands. |
| `u5gmax-bandfixer status` | `2)` | Query live radio mode and 4G/LTE / 5G SA / 5G NSA compliance, with option to fix immediately. |
| `u5gmax-bandfixer bands` | `3)` | Launch the **Interactive Band Builder** (toggle preset bands `B1/B3/B7/B8/B20/B28/B32`, `n1/n3/n7/n8/n20/n28/n78`, create custom `B`/`n` bands, pure 4G/LTE-only, or separate 5G SA/NSA lists). |
| `u5gmax-bandfixer logs` | `4)` | Show the last 50 lines of `band-fix.log` with live `tail -f` option. |
| `u5gmax-bandfixer reinstall-key` | `5)` | Refresh UniFi SSH credentials from DB, rescan host key, and reinstall the public key. |
| `u5gmax-bandfixer diag` | `6)` | Run diagnostics (bands, database, modem model/IP, Device SSH state, `config` mode, SSH test). |
| `u5gmax-bandfixer update` | `7)` | Download verified updates (available updates are highlighted directly in the menu). |
| `u5gmax-bandfixer uninstall` | `8)` | Confirm and completely remove `u5gmax-bandfixer`. |

### How Band Selection Works

The **Interactive Band Builder** works as an **allowlist** — the U5G-Max will only connect to bands that are enabled (`[✓]`).

- **Disable unwanted or restricted bands:** To make the U5G-Max switch to a faster band (e.g. `n1` or `n78`) or meet a Fixed Wireless Access (FWA) provider's band requirements, you must **explicitly disable (uncheck) the band(s) you want excluded** in the Interactive Band Builder.
- **Manual bands & 4G-only mode:** Toggle any preset or custom band by number (`1–7`, `8+`), press `+` (or type `B<num>` / `n<num>` directly) to add custom bands, press `x` in the 5G step for pure 4G/LTE-only mode, or press `s` on the review screen to configure separate 5G SA and 5G NSA lists.

> [!TIP]
> **Choosing the right bands:** Check which bands your local tower actually provides first (e.g. via [CellMapper](https://www.cellmapper.net/)). Some trial and error may be needed — for example, if your tower only provides `n28` and `n1` on 5G (no `n78`), explicitly disabling the unavailable `n78` band via the **Interactive Band Builder** in addition to `n28` can still help the U5G-Max negotiate better carrier aggregation. Note that I am not a senior cellular engineer and have no insight into the modem's internal logic when bands are changed manually.

---

## Features & Recovery Timings

<details>
<summary><b>Details</b></summary>

- **2-minute enforcement (`band-fix.sh`):** Checks live SIM ICCID & `get-radio-pref` every 2 minutes (`*/2`), applies `set-radio-pref` only on mismatch, and verifies the commit.
- **3G/WCDMA fallback recovery:** Detects when the modem gets stuck on `WCDMA`, forces the configured radio mode (`5gnr,lte` or `lte`), and polls up to 60 s for reregistration.
- **Automatic SSH self-healing:** Detects wiped `tmpfs` keys, changed modem IPs, or rotated UniFi SSH credentials, re-verifies the IP against the local UniFi DB, and reinstalls the key automatically.
- **Cron-safe & lightweight:** Kernel `flock` locks, hard `SIGKILL` timeouts, RAM-backed ephemeral scratch files (`/run/u5gmax-bandfixer`), and 512 KB log rotation.
- **Live serving cell & 10 s auto-refresh:** The interactive dashboard shows the active serving cell for 4G/LTE (`eNB`/ECI, `PCI`, `TAC`), 5G NSA (LTE anchor + `NR-PCI` & `ARFCN`), and 5G SA (`NCI`, `NR-PCI`, `TAC`, `ARFCN`), refreshing automatically every 10 seconds (or immediately via `r`).

</details>

How quickly bands are re-applied once the hardware is back online. **Please keep in mind that the U5G-Max modem itself takes ~2–5 minutes to fully boot and initialize before SSH becomes reachable**:

| Scenario | Time Until Re-Applied | How It Works |
| :--- | :--- | :--- |
| **Gateway reboot only** *(modem stays online)* | **~5–15 seconds** | `on-boot.sh` uses the cached IP immediately and runs `band-fix.sh` without waiting for the UniFi DB. |
| **Gateway + modem reboot** *(e.g. power outage)* | **~15–45 seconds** *(after modem & DB boot)* | `on-boot.sh` polls port 22 every 10 s (up to 10 min) and retries `band-fix.sh` every 15 s until ready. |
| **Manual / unplanned modem reboot** *(UI, crash, power cycle)* | **~10 s to max. 2 min** *(avg. ~1 min after boot)* | Next `*/2` cron tick self-heals the wiped SSH key, re-applies bands, and verifies. |
| **Silent controller reset / Network app update** | **~5 s to max. 2 min** *(avg. ~1 min)* | App updates leave cron & `sshpass` intact; next `*/2` tick restores bands automatically. |
| **U5G-Max modem firmware update** | **~10 s to max. 2 min** *(avg. ~1 min after boot)* | **Fully automatic.** Next `*/2` tick self-heals the wiped SSH key and restores bands. |
| **3G / WCDMA fallback** | **+10 to max. 60 seconds** | Forces configured radio mode and polls every 10 s until LTE/5G reregisters, then verifies bands. |
| **⚠️ UniFi OS firmware upgrade (UCG/UDM)** *(full rootfs upgrade)* | **One-time command** | Full OS upgrades wipe `/etc/cron.d/`, `/usr/local/sbin/`, and `sshpass`, while `/data/` stays intact (see below). |

> [!IMPORTANT]
> **After a full UniFi OS firmware upgrade** *(not needed for UniFi Network app or U5G-Max firmware updates)*, you **must** run this command **once** to restore **full functionality** (cron, CLI, and `sshpass`) from `/data/`:
> ```bash
> bash /data/u5gmax-bandfixer/on-boot.sh
> ```
> A full UniFi OS firmware upgrade largely wipes the flash storage, leaving nothing behind to trigger an automatic self-heal. While various community tools exist to work around this, it is essentially a cat-and-mouse game.

---

## Security, Troubleshooting & Uninstall

<details>
<summary><b>Security & Hardening</b></summary>

- **Key-based SSH:** Dedicated `ed25519` key (`chmod 600`) with `IdentitiesOnly=yes`, `StrictHostKeyChecking=yes`, and a local `known_hosts` file.
- **Protected config:** Atomic `mktemp` writes inside a `chmod 700` directory, single-quoted values, `chmod 600` (root-only). ICCID is cached separately in `iccid_cache.txt`.
- **Verified self-healing:** Re-verifies the target IP against the local UniFi DB before ever sending the controller SSH password via `sshpass` (read from a `chmod 600` temp file, never passed as CLI args).
- **Strict validation & verified downloads:** IPs, usernames, bands, and ICCIDs are strictly validated; logs strip control characters; remote scripts require `curl -fsSL` and pass `bash -n` before replacing local files.
- **Read-only local DB access:** Queries PostgreSQL over the local Unix socket (`/run/postgresql`) as the `postgres` user with strict connect/statement timeouts (10 s / 15 s) and `SELECT`-only statements — the UniFi database is never modified.
- **Local operation:** Background enforcement is 100% local. Outbound traffic only occurs during remote installation, manual `u5gmax-bandfixer update`, a single GitHub `HEAD` release check when opening the interactive menu, or installing missing `sshpass` via `apt-get`.
- **Flash-friendly RAM storage:** Temporary runtime I/O stays in RAM (`/run/u5gmax-bandfixer`, `tmpfs`, `chmod 700`) — `/data/` is only written for persistent config, keys, and rotated logs.

</details>

<details>
<summary><b>Troubleshooting</b></summary>

1. Run diagnostics: `u5gmax-bandfixer diag`
2. Check logs: `u5gmax-bandfixer logs` (or `tail -n 100 /data/u5gmax-bandfixer/band-fix.log`)
3. **Common issues:**
   - *Device SSH disabled:* Enable it under **Settings → Updates → Application "Network" → Device Updates → Device SSH Authentication** and ensure a username & password are set.
   - *Modem unreachable right after reboot:* The U5G-Max takes ~2–5 minutes to boot and initialize its SIM/radio daemon; wait and run `u5gmax-bandfixer check`.
   - *Non-default PostgreSQL port:* Set `PG_PORT` in `/data/u5gmax-bandfixer/config` (default: `5434`).

</details>

### Uninstall

Run `u5gmax-bandfixer uninstall` (or `bash /data/u5gmax-bandfixer/uninstall.sh`) to remove the SSH key from the U5G-Max (best-effort), cron job, CLI binary, `/run/u5gmax-bandfixer`, and `/data/u5gmax-bandfixer/`.  
*(Active modem band settings remain in effect until the next modem reboot.)*

---

## License & Disclaimer

* Licensed under the [MIT License](LICENSE). Based on [u5gmax-bandfix](https://github.com/royrijpma/u5gmax-bandfix) by royrijpma.
* Not affiliated with Ubiquiti Inc. or any mobile carrier. Use at your own risk.
