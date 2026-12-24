

# Introduction

# Hardware
**Compute:** Lovefield runs on an MSI GF63 gaming laptop. It is always plugged in
**Storage:** 1TB internal SSD (root, ext4) + 4x2TB USB DAS drives in a ZFS RAIDZ1 pool named `storage` (~5.4TB usable, survives 1 drive failure), mounted per-service under `/mnt/storage/`. An older 1TB USB HDD is also attached but currently unmounted/unused.
**Network:** Connected directly to router via ethernet

# Owner's Guide
## Moving Lovefield
Lovefield will automatically boot up with no interaction from the user. However, if the static IP set on the router has changed, lovefield will fail to connect to the network. It doesn't matter what static IP, just as long as the IP is static. If you get a new router or reset your router, make sure to reserve a static IP for lovefield's MAC address.
Also, make sure to connect any storage drives to lovefield before booting up to ensure that the server does not freak out about missing data.

## Power Outage
Hopefully lovefield's built-in battery will allow it to shut down gracefully in the event of a power outage. TODO: Verify.

## Physical Maintenance
Every once and a while, check to make sure the heat levels on the keyboard and around the laptop are reasonable. If they aren't, it may indicate a fan failure, which is pretty serious.
Remove dust occasionally.

# Installation Runbook


# Configuration Notes
- Mir's wifi router:
	- User: `admin`
	- PW: `Stonehenge!`
- NixOS setup
	- User: `galac`
	- PW: `kn0ck0nw000d`
	- Swap, no hibernate
- Static IP config
	- `enp3s0` -> lovefield ethernet interface
	- `10.0.0.5` -> lovefield IP
	- Set on router side, not in nix config
		- TODO: Test setting it in nix config eventually
- Dynamic DNS (DDNS)
	- Needed so that wireguard knows what endpoint to send encrypted traffic to, since ISP changes public IP leasing from time to time
    - `audioboss.win` DNS records hosted on cloudflare, updated via ddclient and a Cloudflare API token

# Services
## Storage (ZFS RAIDZ1)
The `storage` pool spans the 4 drives on the USB DAS in a RAIDZ1 vdev (~5.4TB usable, tolerates 1 drive failure). Datasets are mounted per-service under `/mnt/storage/`. `boot.zfs.extraPools` and `networking.hostId` in `storage.nix` handle auto-import/mount at boot; the pool and datasets themselves are created manually since they need real `/dev/disk/by-id` paths.

### Bay → drive mapping
The USB DAS uses a JMicron bridge that doesn't pass through each drive's real serial over USB — its `by-id` name only identifies a **bay** (via the trailing SCSI target `-0:N`), not a specific physical disk. If a drive is ever pulled for replacement, use this table to know which physical WD drive was in which bay:

| bay/dev | by-id | WD serial |
|---|---|---|
| sda | `usb-JMicron_Generic_DISK00_0123456789ABCDEF-0:0` | WD-WCC4M0626885 |
| sdb | `usb-JMicron_Generic_DISK01_0123456789ABCDEF-0:1` | WD-WCC4M0594521 |
| sdc | `usb-JMicron_Generic_DISK02_0123456789ABCDEF-0:2` | WD-WCC4M0579554 |
| sdd | `usb-JMicron_Generic_DISK03_0123456789ABCDEF-0:3` | WD-WCC4M0594460 |

### Creating the pool (one-time)
1. Identify the 4 new drives: `lsblk -o NAME,SIZE,MODEL,SERIAL` and `ls -la /dev/disk/by-id/ | grep -i usb`. Confirm exactly 4 devices at ~1.8TiB, distinct from the internal SSD and the old 1TB HDD. (Already done above — see the bay/serial table.)
2. Wipe them (destructive — double check the disk IDs first):
   ```
   sudo wipefs -a /dev/disk/by-id/usb-JMicron_Generic_DISK00_0123456789ABCDEF-0:0
   sudo wipefs -a /dev/disk/by-id/usb-JMicron_Generic_DISK01_0123456789ABCDEF-0:1
   sudo wipefs -a /dev/disk/by-id/usb-JMicron_Generic_DISK02_0123456789ABCDEF-0:2
   sudo wipefs -a /dev/disk/by-id/usb-JMicron_Generic_DISK03_0123456789ABCDEF-0:3
   ```
3. Create the pool:
   ```
   sudo zpool create -o ashift=12 -O mountpoint=none storage raidz1 \
     /dev/disk/by-id/usb-JMicron_Generic_DISK00_0123456789ABCDEF-0:0 \
     /dev/disk/by-id/usb-JMicron_Generic_DISK01_0123456789ABCDEF-0:1 \
     /dev/disk/by-id/usb-JMicron_Generic_DISK02_0123456789ABCDEF-0:2 \
     /dev/disk/by-id/usb-JMicron_Generic_DISK03_0123456789ABCDEF-0:3
   ```
4. Create per-service datasets:
   ```
   sudo zfs create -o mountpoint=/mnt/storage/syncthing/galac storage/syncthing-galac
   sudo zfs create -o mountpoint=/mnt/storage/syncthing/mir   storage/syncthing-mir
   sudo zfs create -o mountpoint=/mnt/storage/immich          storage/immich
   sudo zfs create -o mountpoint=/mnt/storage/media           storage/media
   sudo zfs create -o mountpoint=/mnt/storage/paperless       storage/paperless
   sudo zfs create -o mountpoint=/mnt/storage/navidrome       storage/navidrome
   sudo zfs create -o mountpoint=/mnt/storage/projectsend     storage/projectsend
   sudo zfs create -o mountpoint=/mnt/storage/filebrowser     storage/filebrowser
   sudo chown galac:users /mnt/storage/syncthing/galac
   sudo chown mir:users   /mnt/storage/syncthing/mir

   sudo mkdir -p /mnt/storage/media/{movies,tv,downloads}
   sudo groupadd media
   sudo usermod -aG media galac
   sudo usermod -aG media mir
   sudo chown -R root:media /mnt/storage/media
   sudo chmod -R 2775 /mnt/storage/media   # setgid so new files/dirs inherit the `media` group
   ```
   `storage/media` is a **shared** dataset, not per-service: Jellyfin, qBittorrent, and any future download automation all read/write the same `movies/`, `tv/`, `downloads/` tree. This matters because ZFS datasets are separate filesystems even within one pool — hardlinks (how those download tools do an instant, no-copy move from `downloads/` into the library) don't work *across* datasets, only within one. Keeping them all under `storage/media` is what makes that work. `galac`/`mir` are both in the `media` group (declared in `configuration.nix`) for shell-level access to this tree — though `chmod 2775` already makes it world-readable, so this mostly matters for write access.

   Samba does **not** use this shared dataset — it has its own private, per-user directories instead (not group-shared):
   ```
   sudo mkdir -p /mnt/storage/samba/{galac,mir}
   sudo chown galac:users /mnt/storage/samba/galac && sudo chmod 700 /mnt/storage/samba/galac
   sudo chown mir:users   /mnt/storage/samba/mir   && sudo chmod 700 /mnt/storage/samba/mir
   ```
   (`galac`/`mir` are `isNormalUser` accounts with no personal group — primary group is the shared `users` group, not a same-named one — hence `chown <user>:users`, not `<user>:<user>`.) See the Samba section below for the share config itself.

   Paperless/Navidrome datasets stay root-owned until those services' NixOS modules exist and their real service-user UIDs are known. Immich's subpaths are chowned automatically by `systemd.tmpfiles.rules` — see the Immich section below. Add more datasets any time with `zfs create`.
5. Point each user's Syncthing folders (via its web GUI, not Nix) at `/mnt/storage/syncthing/<user>/...`.

### Common Commands
```zsh
sudo zpool status storage   # pool + drive health
sudo zfs list                # datasets and mountpoints
df -h /mnt/storage/*
```

### Simulating a drive failure (optional, to verify the "1 drive failure" guarantee)
```zsh
sudo zpool offline storage <disk-by-id>   # pool goes DEGRADED, stays online
sudo zpool online storage <disk-by-id>    # resilvers back to healthy
```

## Wireguard
Wireguard is the VPN protocol that allows users to access lovefield, the local network, and local-only services.

### Router Static Route
AdGuard resolves `*.audioboss.win` to `10.134.0.1` (lovefield's WireGuard IP) so VPN clients always route through the tunnel regardless of what subnet their current network uses. LAN clients also get this IP from DNS, so the router needs a static route to forward that traffic to lovefield:

```
Destination: 10.134.0.0
Subnet mask: 255.255.255.0  (i.e. /24)
Gateway:     10.0.0.5       (lovefield's LAN IP)
Metric:      1              (default)
```

Without this, LAN clients that don't have a WireGuard connection will fail to resolve any `*.audioboss.win` service.

### Router Port Forward
1. Login to your router's admin page
2. Forward port 51820 to lovefield:
```
Protocol: UDP
External port: 51820
Internal IP: lovefield's static LAN IP
Internal port: 51820
```

**Also forward 80/tcp and 443/tcp** to the same internal IP — required for any Caddy-exposed service (Forgejo, Jellyfin, Navidrome, ...) that isn't `internalOnly` to be reachable from the WAN at all. This was missed on the initial setup (only 51820 was forwarded, since WireGuard was set up first); if a *new* router or reset ever wipes the port-forward table, both entries need to be re-added, not just WireGuard's. Symptom if 80/443 aren't forwarded: pages hang forever on "Performing a TLS handshake" from off-LAN/VPN networks, while working fine on LAN — see Known Issues for the full diagnostic flow.

### Provisioning a New Client
1. Add the client name to `lovefield/configuration.nix`. No spaces.
2. Rebuild on Lovefield. Connections (probably) won't be dropped.
3. If joining from a device that can scan QR codes:
`sudo cat etc/wireguard/clients/${CLIENT-NAME}/qr.txt`
Otherwise, copy the configuration file (`etc/wireguard/clients/${CLIENT-NAME}`) and import it into wireguard directly.

### Getting Connected
#### QR Code (WG app on Mobile Phone or Tablet)
1. Run `sudo cat /etc/wireguard/clients/${CLIENT-NAME}/qr.txt`
2. If the QR code looks weird and jumbled, zoom out in your terminal
3. Open the Wireguard app > Plus to add client > Scan from QR code
4. Scan the QR code
5. Activate the VPN tunnel by sliding the switch ON.
6. When you're finished, close the tunnel by sliding the switch OFF.

#### Config File (WG app on any platform)
1. Copy the config from lovefield to your device. On Linux, it would look like:
```zsh
mkdir -p /etc/wireguard/	# Create the wireguard configuration dir. if it doesn't already exist
scp ${USERNAME}@10.0.0.5:/etc/wireguard/clients/${CLIENT-NAME}/client.conf /etc/wireguard/lovefield.conf	# Copy the config over from lovefield
```
2. In the WG app, select "Import from file or archive" and import the config file
3. Activate the VPN tunnel by sliding the switch ON.
4. When you're finished, close the tunnel by sliding the switch OFF.

#### Config File (Command Line)
The WireGuard app for MacOS is gated behind the Mac App Store, which I don't want to sign into. Luckily you can do all this without a gui, in the command line.
1. Make sure `wireguard-tools` are installed. See: https://www.wireguard.com/install/
2. Copy your config file over to your device. On linux it would look like:
```zsh
mkdir -p /etc/wireguard/	# Create the wireguard configuration dir. if it doesn't already exist
scp ${USERNAME}@10.0.0.5:/etc/wireguard/clients/${CLIENT-NAME}/client.conf /etc/wireguard/lovefield.conf	# Copy the config over from lovefield
```
3. Activate tunnel with `wg-quick up lovefield`
4. Close the tunnel with `wg-quick down lovefield`


### Common Commands
```zsh
# Check connected clients (on lovefield)
sudo wg show
```




## Dynamic DNS
DNS records for `audioboss.win` are updated automatically by `ddclient` to point to lovefield. DNS records are hosted on cloudflare, and updated using a cloudflare API key.

### First Time Setup
API key is NOT included in the nix config. Here is the runbook to set up DDNS on a fresh machine:

#### Generate Cloudflare API key
1. Go to `Dashboard > My Profile > API Tokens > Create Token`
2. Select `DNS -> Edit` and `Zone -> Read`
3. Copy and save the token, you will not be able to get it back after this
4. On lovefield, add the API key:
```
sudo mkdir -p /etc/cloudflare
echo "PASTE_YOUR_TOKEN_HERE" | sudo tee /etc/cloudflare/api-token
sudo chmod 600 /etc/cloudflare/api-token
```

## Adguard Home
Adguard Home serves two purposes: It blocks ads and trackers on the local network by being set as the primary DNS server for all LAN requests, and it contains specific DNS rewrites which point audioboss.win services to lovefield instead of back to the router, which triggers the hairpin NAT issue.

### Setup
#### Nix Config
1. Set a password hash using `htpasswd -nbB admin 'your-chosen-password' | cut -d: -f2` for the admin account. Otherwise there will not be an admin account
2. Add DNS rewrites for local services

**Important:** `mutableSettings = false` — AdGuard's config (`/var/lib/AdGuardHome/AdGuardHome.yaml`) is fully Nix-managed and gets overwritten on every `nixos-rebuild switch`. Any changes made through the AdGuard web UI (new rewrites, filter rules, DHCP settings, etc.) will be **silently reverted** on the next rebuild unless they're also added to `services.adguardhome.settings` in `configuration.nix`. Make changes in the Nix config, not the UI, if they need to persist.

## Caddy (reverse proxy)
Custom module (`services.caddy-server`, `modules/services/caddy/`) fronting every HTTP(S) service. Wildcard TLS cert (`audioboss.win` + `*.audioboss.win`) via Cloudflare DNS-01 challenge (`security.acme`, same Cloudflare API token used for DDNS) — no port 80/443 exposure needed just for cert renewal. Each entry in `services.caddy-server.expose` creates `<subdomain>.audioboss.win → localhost:<port>`.

### `internalOnly` — restricting a route to LAN/VPN
Set `internalOnly = true` on an expose entry to reject everything except lovefield's LAN (`10.0.0.0/24`) and VPN (`10.134.0.0/24`) subnets with a 403 — used for anything with sensitive access (Syncthing GUIs, AdGuard admin, qBittorrent WebUI). Anything *without* `internalOnly` is fully public once DNS resolves it — see the two gotchas below and in Known Issues.

Two things that have to *both* be true for a public (non-`internalOnly`) subdomain to actually work from the WAN, neither of which fails loudly if missed:
1. **The subdomain must be in `services.cloudflare-dyndns.domains`** — the `expose` list alone only tells Caddy to accept the vhost; it does *not* create the public DNS record. Forgetting this gives a silent `NXDOMAIN`/"server not found" on WAN (worked once for `media.audioboss.win` — see Known Issues).
2. **Router must forward 80/tcp and 443/tcp to lovefield** — see the Wireguard section's port-forward note above.

### Setup
```
sudo sh -c 'echo YOUR_CF_TOKEN > /etc/cloudflare/api-token'
```
(Same Cloudflare token used for DDNS — needs `Zone:DNS:Edit` + `Zone:Read`.)

On every rebuild, the module's activation script makes each zone's token file `acme:acme`, mode `0600`, no matter how it was created. The cert is ordered by lego running as the `acme` user, so a root-only token (`chmod 600` as root) fails with `open …: permission denied` and Caddy silently keeps serving a self-signed placeholder cert (Firefox then refuses the site outright because of HSTS).

### Checking the cert
Each cert has two units, and only one of them talks to Let's Encrypt:
- `acme-<domain>` ("Ensure certificate") only creates a self-signed placeholder so Caddy can start. It always succeeds, so it says nothing about the real cert.
- `acme-order-renew-<domain>` runs lego and gets the real cert. Check this one:
  ```bash
  systemctl status acme-order-renew-audioboss.win
  journalctl -u acme-order-renew-audioboss.win -n 60 --no-pager
  sudo systemctl restart acme-order-renew-audioboss.win   # retry after fixing the cause
  ```
To see which cert Caddy is serving: `curl -vI https://audioboss.win 2>&1 | grep -i issuer`. If the issuer is `minica`, it's the placeholder.

## Immich
Self-hosted photo backup, running as podman containers via `virtualisation.oci-containers` (upstream's official images — nixpkgs' `immich` package trails releases, so it isn't used). Reachable at `https://photos.audioboss.win` from **anywhere**, so family members (e.g. Mom) can use the web UI and the Immich phone app without WireGuard. It's in both `services.caddy-server.expose` (without `internalOnly`) and `services.cloudflare-dyndns.domains`, and audioboss.win records are DNS-only, not Cloudflare-proxied, so Cloudflare's 100 MB request limit doesn't break large video uploads. Immich's logins are the only gate: accounts are created by the admin (no self-registration), so use strong unique passwords and don't let the pinned version fall far behind security releases. Since Immich doesn't rate-limit logins, a fail2ban jail (`immich`, in `configuration.nix`) bans an IP on 80/443 after 5 failed logins in 10 minutes. Bans start at 1 hour and grow for repeat offenders, up to 1 week. LAN and VPN subnets are never banned. Check bans with `sudo fail2ban-client status immich` and lift one with `sudo fail2ban-client set immich unbanip <ip>`.

### Snapshots
`storage/immich` (uploads + Postgres data) is snapshotted by sanoid (`storage.nix`): hourly ×24, daily ×30, monthly ×6. Snapshots are atomic across the whole dataset, so Postgres sees a crash-consistent state, and Immich's own nightly DB dumps (`/mnt/storage/immich/upload/backups`) are inside them too. Snapshots protect against deletion and mistakes, **not** against losing the pool. Recovering a single file: `ls /mnt/storage/immich/.zfs/snapshot/<snap>/upload/...`. List them with `zfs list -t snapshot storage/immich`. This needs `storage/immich` to be a real dataset (step 4 of the storage setup). Originally it was just a folder inside `storage`, so it was moved into its own dataset in Dec 2026. The Immich units have `ConditionPathIsMountPoint = /mnt/storage/immich` (and run after `zfs-mount.service`), so they won't start against an unmounted dataset.

### First Time Setup
The DB password is NOT included in the nix config (this repo is public). Runbook to set it up on a fresh machine:

1. On your Mac, create a local file (not in this repo) containing:
   ```
   DB_PASSWORD=<random password, letters/numbers only>
   POSTGRES_PASSWORD=<same value>
   ```
2. Copy it to lovefield and lock it down. `--chmod=600` requires GNU rsync (macOS's built-in rsync doesn't support the bare-octal form, use `Fu=rw,Fgo=` instead); `-t` on ssh forces a TTY so the sudo password prompt works:
   ```zsh
   rsync -av --chmod=Fu=rw,Fgo= ./immich-db.env galac@10.0.0.5:/tmp/immich-db.env
   ssh -t galac@10.0.0.5 'sudo install -o root -g root -m 600 /tmp/immich-db.env /etc/immich/db.env && rm /tmp/immich-db.env'
   ```
3. Rebuild. `systemctl status podman-immich-postgres podman-immich-redis podman-immich-server` should all show `active (running)`. Without `/etc/immich/db.env` in place, the containers fail to start with a clear "no such file" error.
4. Visit `https://photos.audioboss.win` over the VPN and complete Immich's first-run admin account setup.

### Storage
Uploads live at `/mnt/storage/immich/upload`; Postgres data at `/mnt/storage/immich/postgres` (uid 999, matching the `ghcr.io/immich-app/postgres` image's postgres user). Both directories are created automatically via `systemd.tmpfiles.rules` in `configuration.nix`.

### Upgrading
The `immich-server`/`immich-postgres` image tags are pinned explicitly in `configuration.nix` (not `:release`) for controlled upgrades. Check https://docs.immich.app/install/upgrading before bumping — occasionally a version requires a specific upgrade path or manual step.

### Machine Learning (intentionally not deployed)
The `immich-machine-learning` container (smart search, face recognition, OCR) is not deployed — CPU-only inference isn't worth the thermal load on this hardware (see the fan-control hack above). `podman-immich-server` logs will show repeated `Machine learning request ... failed for all URLs` / `Machine learning server became unhealthy (http://immich-machine-learning:3003)` warnings — this is expected and harmless, Immich just falls back to not having those features. Can be added later (matching container shape as the other three) with zero data migration if the hardware situation changes.

## Forgejo
Self-hosted git forge (`services.forgejo`, built-in nixpkgs module — configured directly in `configuration.nix`, no custom wrapper). Bare-bones on purpose: sqlite3 database (no separate DB service), no mailer, Actions enabled with a single host-mode runner (`forgejo-runner-lovefield`, see pcktnz-web below) — otherwise just repos and Git LFS. Reachable at `https://git.audioboss.win` from anywhere (public, not `internalOnly` — see the Caddy section above for what that requires).

- **Registration is closed** (`service.DISABLE_REGISTRATION = true`) since it's reachable from the open internet.
- **Forgejo's own SSH server is disabled** (`server.DISABLE_SSH = true`) to avoid fighting the system OpenSSH on port 22 — clone over HTTPS: `https://git.audioboss.win/<user>/<repo>.git`.
- The `forgejo` CLI binary (matching whatever version `services.forgejo.package` pins) is in `environment.systemPackages`, so it's directly on `$PATH` — no need to hunt the `/nix/store` path the systemd service uses.

### First-time admin account
```zsh
sudo -u forgejo forgejo admin user create --username <name> --email <email> --password '<pw>' --admin
```
`admin` itself is a **reserved username** in Forgejo (collides with URL routes) and will be rejected — pick an actual name instead.

## ProjectSend
Self-hosted large-file sharing for external partners (`services.projectsend`, custom module — `modules/services/projectsend/`), running as three podman containers via `virtualisation.oci-containers` (upstream's official image, same reasoning as Immich: nixpkgs doesn't package it). Workflow it's meant for: log in, create a folder, upload files, share the folder with a handful of email addresses, set a download expiry, attach a message.

Reachable at `https://share.audioboss.win` from **anywhere** — deliberately public, not `internalOnly`, since the recipients are outside partners with no VPN access. It's in both `services.caddy-server.expose` and `services.cloudflare-dyndns.domains` (see the Caddy section above for why both are required for a public subdomain to actually work from the WAN).

### First Time Setup
Secrets are NOT included in the nix config (this repo is public). Runbook to set them up on a fresh machine:

1. On your Mac, create a local file (not in this repo) containing:
   ```
   DB_PASSWORD=<random password, letters/numbers only>
   MYSQL_PASSWORD=<same value as DB_PASSWORD>
   MYSQL_ROOT_PASSWORD=<a different random password>
   ADMIN_EMAIL=<first admin account email>
   ADMIN_PASSWORD=<first admin account password>
   ```
   `DB_PASSWORD` and `MYSQL_PASSWORD` must be identical — they're the same credential read by two different containers (the app container and the MySQL container) under the names their respective images expect.
2. Copy it to lovefield and lock it down (same pattern as Immich's `db.env` — GNU rsync's `--chmod` needed for the bare-octal form, `-t` on ssh forces a TTY for the sudo prompt):
   ```zsh
   rsync -av --chmod=Fu=rw,Fgo= ./projectsend-secrets.env galac@10.0.0.5:/tmp/projectsend-secrets.env
   ssh -t galac@10.0.0.5 'sudo mkdir -p /etc/projectsend && sudo install -o root -g root -m 600 /tmp/projectsend-secrets.env /etc/projectsend/secrets.env && rm /tmp/projectsend-secrets.env'
   ```
3. Rebuild. `systemctl status podman-projectsend-db podman-projectsend-redis podman-projectsend-app` should all show `active (running)`. Without `/etc/projectsend/secrets.env` in place, the containers fail to start with a clear "no such file" error.
4. Visit `https://share.audioboss.win` and log in with `ADMIN_EMAIL`/`ADMIN_PASSWORD` from step 1.

### Email (required for the "share with these email addresses" workflow)
`services.projectsend.mail` is left unset in `configuration.nix` on purpose — Proton Mail (this domain's mail provider) doesn't do plain SMTP without its paid Bridge desktop app, so it can't be used directly from a headless server. Pick a real SMTP provider or relay, then:
1. Add `MAIL_USERNAME`/`MAIL_PASSWORD` to `/etc/projectsend/secrets.env` (step 1 above).
2. Set `services.projectsend.mail.host`/`fromAddress` in `configuration.nix` and rebuild.
Until this is done, folders can still be shared and downloaded via direct link, but recipients won't get an email — that link has to be sent some other way.

### Storage
Uploaded files live at `/mnt/storage/projectsend/storage`; MySQL data at `/mnt/storage/projectsend/mysql`. Both are created automatically via `systemd.tmpfiles.rules` inside the module, but the ZFS dataset itself (`storage/projectsend`) is manual — see the Storage section's per-service dataset list above.

### Upgrading
The `appImageTag`/`mysqlImageTag`/`redisImageTag` options are pinned explicitly (not `:latest`) for controlled upgrades. Check ProjectSend's `UPDATE.md` before bumping `appImageTag` — v2 is a from-scratch rewrite (Laravel-based) of the older PHP app, so major version jumps may need a real migration path, not just a tag bump.

## FileBrowser Quantum
Drive-style web file manager (`services.filebrowser-quantum`, custom module — `modules/services/filebrowser-quantum/`), one podman container from upstream's image. Users log in with a password (optional TOTP 2FA, set in Profile → Security) from any browser, phones included, and upload into the shared tree; outside people get share links with a password, expiry, download limit, or upload-only mode. Meant to replace ProjectSend.

Reachable at `https://files.audioboss.win` from **anywhere** (in both `caddy-server.expose` and `cloudflare-dyndns.domains`). Its expose entry sets `rewriteHost = false`: FileBrowser needs the real Host header, unlike Syncthing.

### First Time Setup
1. Create the dataset: `sudo zfs create -o mountpoint=/mnt/storage/filebrowser storage/filebrowser`
2. Create the secrets file (not in this repo):
   ```bash
   sudo mkdir -p /etc/filebrowser
   sudo tee /etc/filebrowser/secrets.env >/dev/null <<EOF
   FILEBROWSER_ADMIN_PASSWORD=<admin password, 10+ chars>
   FILEBROWSER_JWT_TOKEN_SECRET=$(openssl rand -base64 32)
   FILEBROWSER_TOTP_SECRET=$(openssl rand -base64 32)
   EOF
   sudo chmod 600 /etc/filebrowser/secrets.env
   ```
   `FILEBROWSER_ADMIN_PASSWORD` is re-applied on every container start, so changing it in the UI only lasts until the next restart. Remove the line after first login if you'd rather manage it in the UI. Never change `FILEBROWSER_TOTP_SECRET` once anyone has 2FA on: it locks them out.
3. `rebuild`, then `systemctl status podman-filebrowser-quantum`.
4. Log in at `https://files.audioboss.win` as `galac` and create an account for `mir` under Settings → Users. Everyone sees the whole tree by default (`defaultUserScope = "/"`); narrow a user's scope there if needed.

### Storage and permissions
Files live as plain files in `/mnt/storage/filebrowser/files`; the user db and thumbnail/archive cache in `/mnt/storage/filebrowser/state`. The container runs as the `filebrowser` system user (uid/gid 820), and `files/` is setgid with group-writable defaults, so `galac` and `mir` (members of the `filebrowser` group) can add, move, or delete files from the shell too. Files copied in from the shell should stay group-writable (`cp`/`rsync` into the tree, then `chmod -R g+rwX` if needed), or FileBrowser can't modify them. Bulk loads (for example the 400 GB set) are faster with `rsync` straight into `files/` than through the browser.

### Gotchas
- Downloading a folder as a zip is capped at 20 GB (`server.maxArchiveSize` default), and the archive is built in the cache first. For very large shares, recipients should download subfolders.
- The image tag is pinned to the `2.0-stable` line (`imageTag` option); bump it deliberately.

## pcktnz-web (dev site)
### pocketnoise.net (separate Cloudflare account)
`pocketnoise.net` is in a different Cloudflare account from `audioboss.win`, so it has its own API token at `/etc/cloudflare/pocketnoise-api-token`, used by both its DDNS unit (`cloudflare-dyndns-pocketnoise`, from `services.cloudflare-dyndns-zones`) and its wildcard cert (`services.caddy-server.extraDomains`). One-time setup, before rebuilding:
1. In the pocketnoise.net Cloudflare account: `My Profile > API Tokens > Create Token`, template "Edit zone DNS", Zone Resources: Include → Specific zone → `pocketnoise.net`.
2. In that zone's DNS tab, create `A` records for `pocketnoise.net` and `www` (any IP, DNS only / grey cloud) if they don't exist yet; DDNS fixes the IP within 5 minutes.
3. On lovefield:
   ```bash
   sudo sh -c 'echo PASTE_TOKEN > /etc/cloudflare/pocketnoise-api-token'
   rebuild
   systemctl status cloudflare-dyndns-pocketnoise acme-order-renew-pocketnoise.net   # both should have succeeded
   ```
   Check `acme-order-renew-pocketnoise.net`, not `acme-pocketnoise.net`. The latter only makes a self-signed placeholder and always succeeds (see Caddy → Checking the cert). If the token was missing at activation, rerun `rebuild` after adding it: the activation script writes `/etc/cloudflare/acme-env-pocketnoise.net` and makes the token acme-readable. Then run `sudo systemctl restart acme-order-renew-pocketnoise.net`.

Personal site (Rust: Leptos SSR + wasm hydration on Axum), run as a **dev deployment**: `services.pcktnz-web` (`modules/services/pcktnz-web/`) only runs a binary that is built by hand from a git checkout in `/srv/pcktnz-web`, and Caddy serves it at `https://pocketnoise.net` (`www.` and the old `pcktnz.audioboss.win` redirect there). It is **public, behind Cloudflare's proxy** (orange cloud): `cloudflare-dyndns-zones.pocketnoise` sets `proxied = true`, and the Caddy expose entry has `cloudflare = true`, so WAN requests must come from Cloudflare's ranges (anything else gets 403) and the app gets the visitor's address as the sole `X-Forwarded-For` entry. LAN/VPN clients resolve it to lovefield via AdGuard and connect directly. The app does its own rate limiting and moderation (admin TUI: `pn-admin`). Cloudflare dashboard settings it relies on: SSL mode Full (strict); Rocket Loader and Email Address Obfuscation off (both rewrite the HTML and break hydration); a cache rule making `/pkg/*` (URI path) eligible for cache with the origin's Cache-Control; a cache-bypass rule for video extensions; a rate-limiting rule on `/api/`. Listens on `127.0.0.1:3100` (3000 is AdGuard's web UI). Runs as a `DynamicUser`; SQLite db and the resized-image cache live in `/var/lib/pcktnz-web/`, the checkout is read-only to the service. `ffmpeg-headless` is on the unit's path (video sizes + thumbnail stills).

### First Time Setup
1. Rebuild lovefield (`rebuild`). This creates `/srv/pcktnz-web` (owned by galac) and the unit, which stays inactive until a binary exists — no failure in the meantime.
2. Clone and fetch the media (570 MB of Git LFS; clone over HTTPS, Forgejo's SSH is disabled):
   ```sh
   git clone https://git.audioboss.win/galac/pcktnz-web /srv/pcktnz-web
   cd /srv/pcktnz-web && git lfs install --local && git lfs pull
   ```
   Alternative if LFS over Forgejo is slow: `rsync -av content/ galac@10.0.0.5:/srv/pcktnz-web/content/` from the Mac.
3. Build (the repo's `flake.nix` supplies rustc + wasm target, cargo-leptos, dart-sass, wasm-bindgen-cli, binaryen — the downloaded copies cargo-leptos normally fetches don't run on NixOS). First build takes a while on this CPU:
   ```sh
   cd /srv/pcktnz-web && nix develop -c cargo leptos build --release
   sudo systemctl restart pcktnz-web
   ```
4. Visit `https://pocketnoise.net`. `journalctl -u pcktnz-web -f` for logs (any `SendWrapper`/panic line is an SSR bug, see the site's CLAUDE.md).

### Backups
`services.pcktnz-web.backup.dir` (`~/backups/pcktnz-web`) gets a daily `sqlite3 .backup` snapshot from the `pcktnz-web-backup` timer, integrity-checked and kept 14 days. That dir is shared from galac's Syncthing as Send Only (staggered versioning on the receiving machine). Take one now: `sudo systemctl start pcktnz-web-backup`. Restore: stop the service, copy a snapshot over `/var/lib/private/pcktnz-web/site.db` (delete any `site.db-wal`/`-shm` beside it), start the service.

### Checking Cloudflare
From the LAN, AdGuard skips Cloudflare; force it with a Cloudflare address:
```sh
IP=$(dig +short @1.1.1.1 pocketnoise.net | head -1)
WASM=$(curl -s --resolve "pocketnoise.net:443:$IP" https://pocketnoise.net/ | grep -oE '/pkg/site\.[^"]+\.wasm' | head -1)
curl -s -o /dev/null -D - --resolve "pocketnoise.net:443:$IP" "https://pocketnoise.net$WASM" | grep -i cf-cache-status   # HIT on a repeat
```

### Updating
`cd /srv/pcktnz-web && ./deploy/lovefield.sh` — pull, `git lfs pull`, release build, restart. `--no-pull` rebuilds local edits.

### Auto-deploy (Forgejo Actions)
The site repo's `.forgejo/workflows/deploy.yml` runs `deploy/lovefield.sh` on every push to `main`, on a runner labelled `lovefield`. The runner (`forgejo-runner-lovefield` in `configuration.nix`) runs as `galac` in host mode and is skipped until its connection is configured once:
```
# UI: repo/user Settings > Actions > Runners > Create new runner -> copy UUID + token
install -m 600 /dev/null /var/lib/forgejo-runner/config.yaml   # as galac
$EDITOR /var/lib/forgejo-runner/config.yaml
#   runner:
#     labels: ["lovefield:host"]
#   server:
#     connections:
#       default: { url: "https://git.audioboss.win/", uuid: "<uuid>", token: "<token>" }
sudo systemctl restart forgejo-runner-lovefield
```
(`forgejo-runner register` is deprecated and rejects the UI's token on Forgejo 15.) `galac` has passwordless sudo for exactly `systemctl restart pcktnz-web`. Logs: `journalctl -u forgejo-runner-lovefield -f`.

### Gotchas
- `wasm-bindgen-cli` in the repo's `flake.nix` must match `wasm-bindgen` in `Cargo.lock` exactly. If a `cargo update` bumps it and the build fails with a schema/version mismatch, change the `wasm-bindgen-cli_0_2_NNN` attribute in `flake.nix` (nixpkgs ships one package per version).
- The COURSEWORK installation only works if `content/coursework` was pulled (LFS) — otherwise it shows an empty manifest.
- The chat WebSocket goes through Cloudflare and Caddy as `wss://pocketnoise.net/ws`; no extra config needed. Cloudflare drops WebSockets idle for 100 s, so the server pings every 30 s.
- RSS links come from `SITE_URL`, which the module sets from `services.pcktnz-web.siteUrl` (default `https://pocketnoise.net`).

## Samba
LAN/VPN-only file shares (`services.samba`, built-in nixpkgs module), one private share per user — not group-shared like the storage runbook's `media` dataset. Not proxied through Caddy (SMB isn't HTTP; port 445 is opened directly in the firewall) and kept internal by binding only to `lo`/`enp3s0`/`wg0` (`bind interfaces only = yes`), on top of the router never forwarding 445. `nmbd` (legacy NetBIOS) and `winbindd` (AD/domain) are both disabled — SMB2+ only, which is all modern macOS/Windows need.

Directory setup and share config are in the Storage section above and `configuration.nix` respectively.

### First-time setup
```zsh
sudo smbpasswd -a galac   # Samba keeps its own password db, separate from the unix login password
sudo smbpasswd -a mir
```

### Connecting (e.g. from a Mac)
- Finder → **Go** → **Connect to Server...** (⌘K):
  - LAN: `smb://10.0.0.5/galac` (or `/mir`)
  - VPN: `smb://10.134.0.1/galac` (or `/mir`)
  - Or any `*.audioboss.win` subdomain, e.g. `smb://nas.audioboss.win/galac` — works automatically via AdGuard's wildcard rewrite for LAN/VPN clients, no Nix config needed since it's a DNS-level rewrite, not a Caddy route. Does **not** work from WAN (445 isn't forwarded, by design).
- Or look for `lovefield` under Finder's **Network** sidebar — published via Avahi/Bonjour (`services.avahi`, `_smb._tcp` service record).

## Proton VPN + qBittorrent
qBittorrent runs confined to an isolated network namespace (`protonvpn`) whose only route out is a Proton VPN WireGuard tunnel — this is a real kill switch, not just "usually tunneled": the namespace has no other interface or route, so if the tunnel drops, qBittorrent's traffic simply stops rather than falling back to the home WAN. Two modules implement this:
- `modules/services/wireguard-netns` — generic: creates the namespace and brings up a raw WireGuard interface inside it (interface name `pvpn0`, not `wg0` — that name is already taken in the root namespace by the WireGuard *server*, see Known Issues below).
- `modules/services/qbittorrent-vpn` — runs `qbittorrent-nox` joined to that namespace (`NetworkNamespacePath`), and bridges its WebUI back out to the host loopback via a `systemd-socket-proxyd` unit (mirrors the deluge pattern in Wolfgang's reference config) so Caddy — which lives in the normal namespace — can still reverse-proxy to it at `https://torrent.audioboss.win` (VPN/LAN-only).

Only qBittorrent's traffic goes through Proton this way. Everything else (Jellyfin, Navidrome, Samba, Immich, Forgejo, AdGuard, the WireGuard server's own control traffic) is untouched and keeps using the normal default route. Routing *remote WireGuard clients'* general web traffic through Proton too (so it's hidden from lovefield's home ISP, not just qBittorrent's torrent traffic) is a separate, not-yet-implemented piece — see Open Questions in `CLAUDE.md`.

### First Time Setup
1. Proton dashboard → Downloads → WireGuard configuration → pick a **P2P** server (P2P icon), enable **NAT-PMP (port forwarding)** if the plan tier supports it (Plus/Unlimited — improves torrent connectivity, not required for correctness).
2. The downloaded file is a `wg-quick` config; this module wants only the raw peer info, **without** the `Address`/`DNS` lines under `[Interface]`:
   ```
   sudo mkdir -p /etc/proton-vpn
   sudo tee /etc/proton-vpn/qbittorrent.conf <<'EOF'
   [Interface]
   PrivateKey = <from Proton's file>

   [Peer]
   PublicKey = <from Proton's file>
   Endpoint = <from Proton's file>
   AllowedIPs = 0.0.0.0/0
   EOF
   sudo chmod 600 /etc/proton-vpn/qbittorrent.conf
   ```
3. Set `services.wireguard-netns.address` in `configuration.nix` to the `Address = 10.x.x.x/32` line from Proton's original downloaded file, then rebuild.
4. First WebUI login: grab the auto-generated temporary password with `journalctl -u qbittorrent-nox | grep -i "temporary password"`, then change the username/password immediately under Options → Web UI — nothing in Nix manages `qBittorrent.conf`, so anything set there persists across rebuilds.
5. Options → Downloads → **Default Save Path** → `/mnt/storage/media/downloads/torrent`. No CLI flag sets this (qBittorrent's `--save-path` only applies to torrents passed positionally on the command line at startup), so it has to be set once here.

### Verifying the tunnel and kill switch (do this before torrenting anything)
```zsh
sudo ip netns exec protonvpn curl -s ifconfig.me                     # should be a Proton exit IP, never lovefield's home IP
sudo ip netns exec protonvpn ip link set pvpn0 down                  # simulate a dropped tunnel
sudo ip netns exec protonvpn curl -s --max-time 5 ifconfig.me        # must hang/fail — no fallback to the real WAN
sudo ip netns exec protonvpn ip link set pvpn0 up
sudo systemctl restart protonvpn                                     # re-establish cleanly
```
In the qBittorrent WebUI, cross-check a torrent's reported peer-facing IP against the Proton exit IP from the first command above.

### Sorting downloads into Jellyfin's library while still seeding
`/mnt/storage/media/{downloads,movies,tv,...}` are all in the same `storage/media` ZFS dataset (see Storage section above), so moving a finished download into the library is an instant rename, not a copy — qBittorrent keeps seeding from the new location with no interruption.
1. Options → Downloads → confirm Torrent Management Mode is **Automatic**.
2. Categories panel → add a category per library folder, e.g. `movies` → `/mnt/storage/media/movies`, `tv` → `/mnt/storage/media/tv`.
3. Assign a torrent's category (at add-time, or later via right-click → Category on an existing torrent) and qBittorrent relocates the files there automatically, then keeps seeding from the new path.
4. Any new subfolder added under `/mnt/storage/media/` for this (or anything else) needs the same ownership as its siblings or qBittorrent/Jellyfin will get permission-denied writing/reading it — see Known Issues.

### Checking for leaks
`qbt-leak-check` (installed system-wide by the `qbittorrent-vpn` module) automates the checks worth running periodically, not just once at setup — confirms qBittorrent's process is actually inside the `protonvpn` namespace, that the namespace has no interface besides the tunnel, that its public IP differs from the host's, and that the torrenting port isn't reachable outside the namespace. Fails loudly (non-zero exit, clear `FAIL:` line) the moment anything's wrong instead of requiring you to eyeball output:
```zsh
sudo qbt-leak-check
```
Worth running after any rebuild that touches these modules, after a tunnel reconnect, and occasionally just as a spot-check while torrenting.

### Common Commands
```zsh
sudo systemctl status protonvpn qbittorrent-nox qbittorrent-webui-proxy
sudo ip netns exec protonvpn wg show                  # tunnel handshake/traffic stats
sudo ip netns list
sudo qbt-leak-check                                    # full leak/kill-switch check, see above
```

# Known Issues

## `*.audioboss.win` breaks in Firefox/Chrome but works in Safari
**Symptom:** A local service (e.g. `photos.audioboss.win`) loads fine in Safari, but Chrome says the address is unreachable and Firefox returns a `500 Internal Server Error` — even on the LAN with no VPN.

**Cause:** Firefox ships with DNS-over-HTTPS (DoH) enabled by default, pointed at a public resolver (Cloudflare). Chrome's "Secure DNS" can behave similarly. Both bypass the network's actual DNS server entirely, so they never see AdGuard Home's `*.audioboss.win → 10.0.0.5` rewrite — instead they get whatever (if anything) the public `audioboss.win` Cloudflare zone has for that name, which is unrelated to lovefield and can respond in confusing, browser-specific ways. Safari respects the system/network DNS resolver and isn't affected.

**Fix:**
- **Firefox** auto-disables DoH on a network if a specific canary domain (`use-application-dns.net`) fails to resolve. AdGuard is configured (`services.adguardhome.settings.user_rules` in `configuration.nix`) to block that domain, which fixes this automatically for every device on the LAN/VPN — no per-device Firefox config needed.
- **Chrome** doesn't honor that canary and needs a manual per-device toggle: `chrome://settings/security` → **Use secure DNS** → set to "With your current service provider" (or off).

**Diagnosing DNS issues like this in general:** compare `dig <name>` (whatever the system resolver returns) against `dig <name> @10.0.0.5` (AdGuard directly). If they differ, something on the client is bypassing the network's DNS server (DoH, a VPN profile's DNS override, manually-set DNS servers, etc.) rather than lovefield being misconfigured.

## AdGuard Home and podman container networking fight over port 53
If AdGuard's `dns.bind_hosts` is set to `0.0.0.0` (bind all interfaces), it claims port 53 on *every* interface — including the gateway IP of any podman bridge network (e.g. `10.89.0.1`). This silently breaks `aardvark-dns`, podman's container-name DNS resolution (what lets `immich-server` find `immich-postgres` by name), with errors like `failed to bind udp listener on 10.89.0.1:53: Address already in use`.

Fixed by binding AdGuard to specific addresses instead of `0.0.0.0` (`services.adguardhome.settings.dns.bind_hosts` in `configuration.nix`). Worth remembering if a *future* podman/oci-container service mysteriously can't resolve its sibling containers by name — check `sudo journalctl -u podman-<name> | grep aardvark` for this exact symptom before assuming the container config is wrong.

## `wireguard-netns` interface name collides with the WireGuard server's `wg0`
**Symptom:** `protonvpn.service` (from `modules/services/wireguard-netns`) fails immediately with `RTNETLINK answers: File exists`.

**Cause:** The bring-up script creates its WireGuard link in the *root* namespace first, then moves it into the target namespace (`ip link set <if> netns protonvpn`) — that's just how `ip link` works, an interface can't be created directly inside another namespace. If it's named `wg0`, that collides with the WireGuard remote-access server's own `wg0` interface, which already lives in the root namespace.

**Fix:** `services.wireguard-netns.interfaceName` (default `pvpn0`) exists specifically to avoid this — any *other* future netns-confined service should pick its own distinct name too, not reuse `wg0` or `pvpn0`.

## Caddy `internalOnly` silently let everyone through (or blocked everyone, VPN included)
**Symptom:** An `internalOnly` service was reachable from the WAN despite the restriction, or — after trying to fix that — became unreachable even from the VPN/LAN it was supposed to allow.

**Cause:** Caddyfile directives are **not** executed in the order they're written — Caddy sorts them into its own fixed global directive order first, then builds the request chain from that. The original implementation emitted a bare `handle @vpn { ... }` followed by a bare `respond ... 403` as siblings at the top level. That's exactly the case where Caddy's reordering can put `respond` ahead of `handle`, so the 403 fired unconditionally regardless of whether the IP matcher matched.

**Fix:** wrap the whole thing in `route { }` (forces sequential evaluation of what's inside) and use Caddy's documented mutual-exclusion idiom of **two** `handle` blocks rather than `handle` + bare `respond`:
```
route {
  @internal remote_ip <subnets>
  handle @internal { <proxy> }
  handle { respond "Internal network required" 403 }
}
```
`modules/services/caddy/default.nix` now generates exactly this shape for any `internalOnly` entry. Worth remembering for any *other* future conditional Caddyfile logic added to that module — plain sibling directives without `route {}` are not safe to assume run in written order.

## A public Caddy subdomain resolves everywhere except the WAN
**Symptom:** `some-service.audioboss.win` works fine on LAN/VPN, but gives "server not found" (a DNS failure, not a Caddy 403 or a TLS error) when tested from an actual WAN network.

**Cause:** `services.caddy-server.expose` controls what Caddy will *serve* — it has nothing to do with whether a public DNS record exists for that subdomain. That's a separate list, `services.cloudflare-dyndns.domains` in `configuration.nix`. A subdomain present in `expose` but missing from that list has no public A record at all, so WAN resolvers correctly return nothing. This already happened once with `media.audioboss.win`.

**Fix:** every non-`internalOnly` expose entry needs a matching entry in `services.cloudflare-dyndns.domains`. `internalOnly` entries should generally be *omitted* from that list on purpose (see the comments already next to `sync-galac`/`sync-mir`/`photos` in `configuration.nix`) since they'd 403 from WAN anyway regardless of what DNS returns.

**Diagnosing:** compare `dig <name> @1.1.1.1 +short` (or your current network's actual resolver, which may differ — e.g. a VPN app forcing its own DNS server) against a known-working subdomain. If a working subdomain resolves and the broken one doesn't, check the DDNS list before suspecting Caddy or the router. If your device is on a commercial VPN (Proton, Mullvad, etc.) with its own DNS resolver, that resolver's negative-response cache is separate from your OS/browser cache and won't clear with a local flush — query it directly (`dig <name> @<vpn-dns-ip> +short`) to confirm, and give it time (or toggle the VPN's own ad/tracker-blocking feature, if any) rather than assuming lovefield is misconfigured.

## Full-tunnel WireGuard over cellular/hotspot: DNS and pings work, but pages hang and time out
**Symptom:** Connected to the WireGuard tunnel over a phone hotspot with `AllowedIPs = 0.0.0.0/0` (full-tunnel). `dig`/`nslookup` for any domain — including ones with no relation to lovefield, like `anthropic.com` — resolve correctly and instantly. `ping` to the VPN gateway (`10.134.0.1`) and to public IPs succeeds. But browsers hang and eventually fail with `ERR_CONNECTION_TIMED_OUT` (Chrome) on most sites, while a couple of things (e.g. a Google search) mysteriously keep working. Looks like a DNS problem at first — it isn't.

**Cause:** Path MTU blackhole. Small packets (DNS queries/responses, ICMP pings) get through fine regardless of MTU, so they falsely suggest the tunnel is healthy. But cellular/hotspot links plus the extra WireGuard encapsulation overhead often push the effective MTU below what either end assumes, and if the "packet too big, fragment" ICMP response is dropped anywhere along the path (very common on cellular carriers), TCP just hangs forever instead of resizing — which is exactly what a TLS ClientHello (typically 1300–1600+ bytes) runs into. Confirmed with a manual MTU probe from the client:
```zsh
ping -c 2 -D -s 1300 10.134.0.1   # succeeds
ping -c 2 -D -s 1400 10.134.0.1   # 100% loss — the blackhole boundary is between these
```

**Fix:** cap the WireGuard interface MTU below the blackhole boundary. `modules/services/wireguard/default.nix` now sets `mtu = 1280` on the server's `wg0` (1280 is the IPv6-minimum MTU — always safe) and bakes `MTU = 1280` into every auto-generated `client.conf`. Existing clients get it patched in automatically by a migration step in the same activation script (mirrors the existing DNS-migration pattern) the next time `lovefield` is rebuilt — no manual client-side edit needed after that, though `wg-quick down`/`up` (or a reboot/reconnect) is required to pick up the new value.

**Diagnosing tunnel issues like this in general:** don't trust `ping`/`dig` alone to rule out a routing/MTU problem — they only exercise small packets. Use `curl -v` to see exactly where a real request stalls (DNS resolved? TCP connected? hanging in the TLS handshake?), and bisect with `ping -D -s <size>` at decreasing sizes to find the actual blackhole boundary before assuming DNS or NAT is at fault.

## New subfolders under `/mnt/storage/media/` need explicit ownership
**Symptom:** A service (qBittorrent, Jellyfin, Samba, ...) gets a permission-denied error writing to or reading a newly created folder under `/mnt/storage/media/`, even though sibling folders like `movies`/`tv`/`downloads` work fine.

**Cause:** `chown -R root:media` + `chmod -R 2775` was applied once, at pool-creation time (see Storage section above). The setgid bit (`2`) makes *files and folders created inside an already-correct folder* inherit the `media` group, but a brand new top-level folder created directly under `/mnt/storage/media/` (e.g. `mkdir /mnt/storage/media/software`) doesn't retroactively get that treatment unless it was created *inside* a setgid folder — a bare `mkdir` at that level can land as `root:root` or whatever the creating user's default group is.

**Fix:** whenever adding a new folder directly under `/mnt/storage/media/`:
```zsh
sudo chown root:media /mnt/storage/media/<new-folder>
sudo chmod 2775 /mnt/storage/media/<new-folder>
```
