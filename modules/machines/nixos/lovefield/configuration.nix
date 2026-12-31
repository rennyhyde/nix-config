{ config, pkgs, lib, ... }:
let
  # See the Immich block: only run Immich once storage/immich is mounted.
  immichNeedsDataset = {
    after    = [ "zfs-mount.service" ];
    requires = [ "zfs-mount.service" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/storage/immich";
  };

  # EC register 0x98 (offset 152) controls cooler boost on MSI GF63 EC 16R3EMS1.101.
  # 0x80 = max fans (cooler boost), 0x02 = firmware auto curve.
  fanControlScript = pkgs.writeShellScript "msi-fan-control" ''
    EC=/sys/kernel/debug/ec/ec0/io
    BOOST_THRESH=65000
    AUTO_THRESH=55000

    set_boost() { printf '\x80' | ${pkgs.coreutils}/bin/dd of="$EC" bs=1 seek=152 count=1 2>/dev/null; }
    set_auto()  { printf '\x02' | ${pkgs.coreutils}/bin/dd of="$EC" bs=1 seek=152 count=1 2>/dev/null; }

    # Locate the coretemp hwmon directory (temp1_input = Package id 0)
    coretemp=""
    for hwmon in /sys/class/hwmon/hwmon*; do
      if [ "$(cat "$hwmon/name" 2>/dev/null)" = "coretemp" ]; then
        coretemp="$hwmon"
        break
      fi
    done

    mode=auto
    while true; do
      temp=$(cat "$coretemp/temp1_input" 2>/dev/null || echo 50000)

      if [ "$temp" -ge "$BOOST_THRESH" ] && [ "$mode" != "boost" ]; then
        set_boost
        mode=boost
      elif [ "$temp" -le "$AUTO_THRESH" ] && [ "$mode" != "auto" ]; then
        set_auto
        mode=auto
      fi

      ${pkgs.coreutils}/bin/sleep 5
    done
  '';

  # Tiny JSON API for the ZFS pool's free space, queried by the Homepage
  # dashboard's Storage tile (customapi widget). Needed because Homepage's
  # built-in resources widget can't resolve a ZFS pool to a block device and
  # always reports "Drive not found" for it (root's plain ext4 partition
  # works fine via the resources widget already) — see the comment on
  # services.homepage-dashboard below for the root disk fix and upstream bug.
  storageStatusScript = pkgs.writeText "storage-status.py" ''
    import http.server, json, subprocess

    def zfs_bytes(dataset):
        used, avail = subprocess.check_output(
            ["${pkgs.zfs}/bin/zfs", "list", "-Hp", "-o", "used,available", dataset],
            text=True,
        ).split()
        return int(used), int(avail)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            used, avail = zfs_bytes("storage")
            body = json.dumps({"used": used, "avail": avail}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    http.server.HTTPServer(("127.0.0.1", 8099), Handler).serve_forever()
  '';
in
{
  imports = [
    ./hardware-configuration.nix
    ./storage.nix                     # ZFS RAIDZ1 pool on the USB DAS
    ../../../services/wireguard       # defines options.services.wireguard-server
    ../../../services/cloudflare-ddns
    ../../../services/caddy           # defines options.services.caddy-server
    ../../../services/hello-world     # Caddy smoke test — remove once real services are up
    ../../../services/syncthing
    ../../../services/wireguard-netns # isolated netns for the Proton VPN tunnel
    ../../../services/qbittorrent-vpn # qBittorrent, confined to that netns
    ../../../services/projectsend     # large-file sharing for external partners
    ../../../services/filebrowser-quantum # web file manager + share links (files.audioboss.win)
    ../../../services/pcktnz-web      # personal site (public, behind Cloudflare's proxy)
    ../../../services/mom-icloud      # manual iCloud -> Immich import for Mom
  ];

  networking.hostName = "lovefield";
  networking.networkmanager.enable = true;
  # TODO: Try setting static IP here

  time.timeZone = "America/Chicago";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS        = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT    = "en_US.UTF-8";
    LC_MONETARY       = "en_US.UTF-8";
    LC_NAME           = "en_US.UTF-8";
    LC_NUMERIC        = "en_US.UTF-8";
    LC_PAPER          = "en_US.UTF-8";
    LC_TELEPHONE      = "en_US.UTF-8";
    LC_TIME           = "en_US.UTF-8";
  };

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelParams = [ "consoleblank=60" ];  # Turn screen off after 60s of inactivity

  # Override _common: password auth required (server is shared)
  services.openssh.openFirewall = true;
  services.openssh.settings.PasswordAuthentication = lib.mkForce true;

  # Laptop-as-server: never sleep, never suspend on lid close
  services.logind.settings.Login.HandleLidSwitch = "ignore";
  services.logind.settings.Login.HandleLidSwitchExternalPower = "ignore";

  # Fan control (MSI GF63) — EC firmware 16R3EMS1.101 unsupported by both
  # in-kernel and BeardOverflow msi-ec. Using ec_sys for direct EC register access.
  # fanControlScript (defined above) monitors CPU Package temp and writes to EC offset 152.
  environment.systemPackages = with pkgs; [
    lm_sensors
    xxd
    gawk
    openssl
    dig
    cloudflared
    config.services.forgejo.package  # same binary forgejo.service runs, for admin CLI use
  ];
  boot.kernelModules = [ "ec_sys" ];
  boot.extraModprobeConfig = "options ec_sys write_support=1";

  systemd.services.msi-fan-control = {
    description = "MSI GF63 temperature-based fan control via EC register";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" "sys-kernel-debug.mount" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = fanControlScript;
      Restart = "always";
      RestartSec = "5s";
    };
  };

  # Battery charge thresholds (MSI GF63)
  services.tlp = {
    enable = true;
    settings = {
      START_CHARGE_THRESH_BAT0 = 40;
      STOP_CHARGE_THRESH_BAT0  = 80;
    };
  };

  services.wireguard-server = {
    enable        = true;
    endpoint      = "vpn.audioboss.win";
    lanInterface  = "enp3s0";
    vpnSubnet     = "10.134.0";
    clients       = [
      # Add client names here and rebuild — keys + QR code appear in
      # /etc/wireguard/clients/<name>/ on the server.
      "renny-zflip-6"
      "renny-xps"
      "renny-macbook"
      "mir-tinyphone"
      "mir-bigphone"
      "mir-macbook"
      "mir-imac"
      "gonk"
    ];
  };

  # Proton VPN: isolated network namespace whose only route out is the Proton
  # WireGuard tunnel. qBittorrent runs confined to this namespace (below) so its
  # torrent traffic can never leak onto the home WAN, even if the tunnel drops.
  #
  # One-time manual setup (see readme.md for the full runbook):
  #   1. Generate a WireGuard config for a P2P server from the Proton dashboard.
  #   2. Save it, WITHOUT the [Interface] Address/DNS lines, to /etc/proton-vpn/qbittorrent.conf
  #      (root:root, chmod 600) — this module wants a raw `wg setconf` config, not a wg-quick one.
  #   3. Set `address` below to the Address from that same downloaded config (e.g. "10.2.0.2/32").
  services.wireguard-netns = {
    enable     = true;
    namespace  = "protonvpn";
    configFile = "/etc/proton-vpn/qbittorrent.conf";
    address    = "10.2.0.2/32"; # placeholder — replace with the Address from Proton's config
    dns        = "10.2.0.1";    # Proton's in-tunnel DNS; see readme.md if this differs per-server
  };

  services.qbittorrent-vpn.enable = true;

  services.hello-world.enable = true;

  # pcktnz-web dev server: built by hand from /srv/pcktnz-web (see the module
  # header and readme.md). Served at pocketnoise.net (a zone in a separate
  # Cloudflare account, hence its own token — see caddy-server.extraDomains and
  # cloudflare-dyndns-zones). Public, behind Cloudflare's proxy: WAN visitors
  # come through Cloudflare, LAN/VPN clients connect directly (see the
  # caddy-server expose entry). Chat and signup are rate-limited in the app.
  services.pcktnz-web = {
    enable  = true;
    siteUrl = "https://pocketnoise.net";
    # Daily site.db snapshots. Share this dir in galac's Syncthing as Send
    # Only, with staggered versioning on the receiving machine.
    backup.dir = "/home/galac/backups/pcktnz-web";
  };

  services.syncthing-users = {
    enable    = true;
    instances = [
      { user = "galac"; guiPort = 8384; }  # will eventually migrate to a different server
      { user = "mir";   guiPort = 8385; }
    ];
  };

  services.cloudflare-dyndns.domains = [
    "audioboss.win"
    "vpn.audioboss.win"
    "hello.audioboss.win"
    # sync-galac and sync-mir intentionally omitted — VPN-only services don't need
    # DDNS updates since VPN clients resolve *.audioboss.win via AdGuard Home (local IP)
    # and WAN clients get 403 from Caddy regardless of what Cloudflare returns.
    "music.audioboss.win"
    "media.audioboss.win"
    "photos.audioboss.win"  # Immich: public so family (Mom) can use it without a VPN; guarded by Immich logins
    "git.audioboss.win"
    "paper.audioboss.win"
    "lovefield.audioboss.win"
    "share.audioboss.win"
    "files.audioboss.win"   # FileBrowser Quantum
    "pcktnz.audioboss.win"  # old pcktnz-web address, now just redirects to pocketnoise.net
  ];

  # pocketnoise.net lives in a different Cloudflare account than audioboss.win,
  # so it needs its own token (and its own DDNS unit, cloudflare-dyndns-pocketnoise).
  # Same token is used by Caddy for the pocketnoise.net wildcard cert.
  # Proxied (orange cloud): this zone has no WireGuard record, and Caddy only
  # lets Cloudflare in for the apex (see its expose entry, cloudflare = true).
  services.cloudflare-dyndns-zones.pocketnoise = {
    apiTokenFile = "/etc/cloudflare/pocketnoise-api-token";
    proxied      = true;
    domains = [
      "pocketnoise.net"      # pcktnz-web
      "www.pocketnoise.net"  # redirects to the apex
    ];
  };

  # AdGuard Home — network-wide DNS resolver with ad blocking.
  # Listens on all interfaces: LAN clients (10.0.0.5:53) and VPN clients (10.134.0.1:53).
  # Returns 10.0.0.5 for *.audioboss.win so both LAN and VPN bypass hairpin NAT.
  # WAN clients use Cloudflare and are unaffected.
  services.adguardhome = {
    enable          = true;
    openFirewall    = true;    # opens port 3000 for the web UI
    mutableSettings = false;  # Allow other users (mir) to change settings via web portal
    settings = {
      users = [
        {
          name     = "admin";
          password = "$2y$05$lhXu9hiy2j1YxpUzYlc5pu42FZ1xLUGwj0kExIhc70ow1sTeAl6YO";
          # pw generated with:
          # htpasswd -nbB admin 'your-chosen-password' | cut -d: -f2
        }
      ];
      dns = {
        # Explicit addresses, not 0.0.0.0 — binding all interfaces claims port 53
        # on every podman bridge gateway too (e.g. 10.89.0.1 for the "immich" network),
        # which stops aardvark-dns (container name resolution) from starting.
        bind_hosts    = [ "10.0.0.5" "10.134.0.1" "127.0.0.1"];
        port          = 53;
        upstream_dns  = [ "1.1.1.1" "1.0.0.1" ];
        bootstrap_dns = [ "1.1.1.1" "1.0.0.1" ];
      };
      # services.adguardhome.settings.filtering.rewrites
      # https://github.com/NixOS/nixpkgs/issues/379646#issuecomment-2638389264
      filtering = {
        rewrites = [
          # Resolve to the WireGuard VPN IP (10.134.0.1) rather than the LAN IP
          # (10.0.0.5) so VPN clients on networks that also use 10.0.0.x are not
          # intercepted by their local LAN route instead of the WireGuard tunnel.
          # LAN clients reach 10.134.0.1 via a static route on the home router
          # (10.134.0.0/24 → 10.0.0.5); Linux's weak host model accepts the
          # packets on enp3s0 even though 10.134.0.1 belongs to wg0.
          { domain = "audioboss.win"; answer = "10.134.0.1"; enabled = true;}
          { domain = "*.audioboss.win"; answer = "10.134.0.1"; enabled = true;}
          # Same for pocketnoise.net, so LAN/VPN clients reach pcktnz-web directly.
          { domain = "pocketnoise.net"; answer = "10.134.0.1"; enabled = true;}
          { domain = "*.pocketnoise.net"; answer = "10.134.0.1"; enabled = true;}
        ];
      };
      # Firefox (and some Chrome configs) default to DNS-over-HTTPS, which bypasses
      # this resolver entirely and breaks *.audioboss.win local rewrites (works in
      # Safari, breaks in Firefox/Chrome — see readme's Known Issues section).
      # Blocking Firefox's canary domain makes it detect a custom DNS setup and
      # auto-disable DoH on this network.
      user_rules = [
        "||use-application-dns.net^"
      ];
    };
  };

  # Port 53 for AdGuard Home DNS (TCP for large responses, UDP for standard queries).
  # 445 for Samba (SMB2+; NetBIOS/139/137/138 intentionally unused, see nmbd.enable = false above).
  # lovefield is behind router NAT so opening these globally is safe — nothing here is port-forwarded.
  networking.firewall.allowedTCPPorts = [ 53 445 ];
  networking.firewall.allowedUDPPorts = [ 53 ];

  services.jellyfin.enable = true;
  services.jellyfin.openFirewall = true;  # opens 8096 (HTTP) and 8920 (HTTPS)

  # jellyfin needs media group to read /mnt/storage/media files.
  # PrivateUsers=true in the upstream module creates a user namespace that remaps
  # supplementary groups to nobody, so disable it to let the group membership work.
  users.users.jellyfin.extraGroups = [ "media" ];
  systemd.services.jellyfin.serviceConfig.PrivateUsers = lib.mkForce false;

  services.navidrome = {
    enable = true;
    openFirewall = true;  # Port 4533
    # Required: navidrome runs chrooted (RootDirectory=/run/navidrome). Without this,
    # /mnt/storage/media/music isn't bind-mounted into the sandbox at all, so any
    # library path under it is "invalid" regardless of Unix permissions.
    settings.MusicFolder = "/mnt/storage/media/music";
  };

  # Second music tree (synced separately via syncthing) isn't covered by
  # services.navidrome.settings.MusicFolder above, which only bind-mounts a single
  # path into the chroot — bind this one in manually, same as the module does for
  # MusicFolder.
  systemd.services.navidrome.serviceConfig.BindReadOnlyPaths = [
    "/mnt/storage/syncthing/galac/music-library"
  ];

  # Samba — LAN/VPN-only private shares, one per user, each restricted to its
  # owner. Not proxied through Caddy (SMB isn't HTTP); kept internal by binding
  # only to the loopback/LAN/VPN interfaces below and by the router never
  # forwarding 445 (same reasoning as WireGuard's 51820 being the only
  # forwarded port before Forgejo needed 80/443 added).
  #
  # No "force user"/"force group" — smbd impersonates the authenticated unix
  # user for file ops, so ownership on disk just needs to match. Both galac and
  # mir are isNormalUser accounts with no personal group (primary group is the
  # shared "users" group), so group ownership is "users", not the username:
  #   sudo chown galac:users /mnt/storage/samba/galac && chmod 700 /mnt/storage/samba/galac
  #   sudo chown mir:users   /mnt/storage/samba/mir   && chmod 700 /mnt/storage/samba/mir
  services.samba = {
    enable       = true;
    nmbd.enable    = false;  # legacy NetBIOS browsing — not needed by modern macOS/Windows
    winbindd.enable = false; # no AD/domain integration
    settings = {
      global = {
        "server string"       = "lovefield";
        "netbios name"        = "lovefield";
        "security"            = "user";
        "min protocol"        = "SMB2";
        "map to guest"        = "never";
        # wg0 given as IP/CIDR rather than by name: it's a POINTOPOINT/NOARP
        # pseudo-interface with no broadcast address, which Samba's by-name
        # interface auto-detection silently fails to bind to (no error logged,
        # it's just absent from `ss -tlnp`). Explicit IP/CIDR bypasses that
        # detection and tells smbd exactly what to bind.
        "interfaces"          = "lo enp3s0 10.134.0.1/24";
        "bind interfaces only" = true;
      };
      galac = {
        path             = "/mnt/storage/samba/galac";
        browseable       = "yes";
        "read only"      = "no";
        "valid users"    = "galac";
        "create mask"    = "0600";
        "directory mask" = "0700";
      };
      mir = {
        path             = "/mnt/storage/samba/mir";
        browseable       = "yes";
        "read only"      = "no";
        "valid users"    = "mir";
        "create mask"    = "0600";
        "directory mask" = "0700";
      };
      media = {
        path             = "/mnt/storage/media";
        browseable       = "yes";
        "read only"      = "no";
        "valid users"    = "galac, mir";
        "create mask"    = "0664";
        "directory mask" = "2775";
        "force group"    = "media";
      };
    };
  };

  # smbd binds explicitly to "lo enp3s0 wg0" with "bind interfaces only" above, but
  # NixOS doesn't order the samba-smbd unit after wg-quick-wg0 by default. If wg0
  # doesn't exist yet when smbd starts (e.g. on boot), smbd silently skips binding
  # to it — no crash, just no listener on the tunnel IP — and never retries later,
  # breaking SMB access over WireGuard until smbd is restarted (confirmed via
  # `ss -tlnp | grep :445` showing no 10.134.0.1:445 entry).
  systemd.services.samba-smbd = {
    after = [ "wg-quick-wg0.service" ];
    wants = [ "wg-quick-wg0.service" ];
  };

  # mDNS/Bonjour so lovefield shows up under Finder > Network without typing an IP.
  services.avahi = {
    enable   = true;
    nssmdns4 = true;
    settings.publish = {
      disable-publishing               = false;
      disable-user-service-publishing  = false;
      publish-addresses                = true;
    };
    extraServiceFiles.smb = ''
      <?xml version="1.0" standalone='no'?><!--*-nxml-*-->
      <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
      <service-group>
        <name replace-wildcards="yes">%h</name>
        <service>
          <type>_smb._tcp</type>
          <port>445</port>
        </service>
      </service-group>
    '';
  };

  # Immich (self-hosted photo backup). Public at photos.audioboss.win, so family
  # members can use the web UI and phone app without WireGuard. Immich's own
  # logins are the only gate, so: strong unique passwords, no open registration
  # (accounts are created by the admin), and keep the pinned image reasonably current
  # for security fixes.
  # DB secret lives at /etc/immich/db.env (root:root, chmod 600) — placed manually via
  # rsync from the Mac, never committed to this repo. Must contain:
  #   DB_PASSWORD=<random>
  #   POSTGRES_PASSWORD=<same random value>
  # fail2ban: Immich is public and has no login rate limiting of its own. Bans an IP on
  # 80/443 after 5 failed logins in 10 min, for 1h, doubling for repeat offenders (max 1 week).
  # Caddy passes the real client IP through, and Immich logs it as
  #   "... WARN [Api:AuthService~xyz] Failed login attempt for user <email> from ip address <ip>"
  # The email is attacker-controlled, so the regex takes the IP only from the end of the
  # line (\S+ user, anchored with $). That stops anyone framing another IP by typing
  # "from ip address 1.2.3.4" into the email field.
  # LAN and VPN are never banned, so a typo at home can't lock anyone out.
  # NixOS also enables its default sshd jail with this.
  #   sudo fail2ban-client status immich          # current bans
  #   sudo fail2ban-client set immich unbanip <ip>
  services.fail2ban = {
    enable   = true;
    ignoreIP = [ "10.0.0.0/24" "10.134.0.0/24" ];
    bantime-increment = {
      enable  = true;
      maxtime = "1w";
    };
    jails.immich = {
      filter.Definition = {
        failregex    = ''Failed login attempt for user \S+ from ip address <ADDR>$'';
        ignoreregex  = "";
        journalmatch = "_SYSTEMD_UNIT=podman-immich-server.service";
      };
      settings = {
        backend  = "systemd";
        port     = "http,https";
        maxretry = 5;
        findtime = "10m";
        bantime  = "1h";
      };
    };
  };

  virtualisation.podman.enable = true;
  virtualisation.oci-containers.backend = "podman";

  systemd.services.init-immich-network = {
    description = "Create podman network for Immich containers";
    after       = [ "network.target" ];
    wantedBy    = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.podman}/bin/podman network exists immich || \
        ${pkgs.podman}/bin/podman network create immich
    '';
  };

  # storage/immich is its own ZFS dataset (snapshotted by sanoid, storage.nix). Don't
  # start Immich unless it's mounted, or it would write into the empty mountpoint
  # directory on the parent dataset. RequiresMountsFor wouldn't help: ZFS mounts come
  # from zfs-mount.service, not from systemd mount units.
  systemd.services.podman-immich-postgres = immichNeedsDataset;
  systemd.services.podman-immich-server   = immichNeedsDataset;

  systemd.tmpfiles.rules = [
    "d /mnt/storage/immich/upload 0755 root root -"
    "d /mnt/storage/immich/postgres 0700 999 999 -"  # immich-app/postgres image runs as uid 999
    # forgejo-runner state dir: made here, not via StateDirectory, because the
    # unit is skipped until config.yaml exists so StateDirectory would never run.
    "d /var/lib/forgejo-runner 0750 galac users -"
  ];

  virtualisation.oci-containers.containers = {
    immich-postgres = {
      image = "ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0";
      autoStart = true;
      environment = {
        POSTGRES_USER = "postgres";
        POSTGRES_DB   = "immich";
        POSTGRES_INITDB_ARGS = "--data-checksums";
      };
      environmentFiles = [ "/etc/immich/db.env" ];  # POSTGRES_PASSWORD
      volumes = [ "/mnt/storage/immich/postgres:/var/lib/postgresql/data" ];
      extraOptions = [ "--network=immich" "--shm-size=128mb" ];
    };

    immich-redis = {
      image = "docker.io/valkey/valkey:9";
      autoStart = true;
      extraOptions = [ "--network=immich" ];
    };

    immich-server = {
      image = "ghcr.io/immich-app/immich-server:v3.0.3";  # pin explicit version; check docs.immich.app/install/upgrading before bumping
      autoStart = true;
      environment = {
        DB_HOSTNAME    = "immich-postgres";
        DB_USERNAME    = "postgres";
        DB_DATABASE_NAME = "immich";
        REDIS_HOSTNAME = "immich-redis";
      };
      environmentFiles = [ "/etc/immich/db.env" ];  # DB_PASSWORD
      volumes = [
        "/mnt/storage/immich/upload:/data"
        "/etc/localtime:/etc/localtime:ro"
      ];
      ports = [ "127.0.0.1:2283:2283" ];  # loopback only — Caddy is the only consumer
      extraOptions = [ "--network=immich" ];
      dependsOn = [ "immich-postgres" "immich-redis" ];
    };
  };

  # Forgejo (self-hosted git forge), bare-bones: sqlite3 db, no mailer,
  # CI only via the host-mode runner below (forgejo-runner-lovefield) — just
  # repos + LFS otherwise. Registration is closed since this
  # is reachable from the open internet; create accounts manually with
  #   sudo -u forgejo forgejo admin user create --username <name> --email <email> --password '<pw>' --admin
  # (drop --admin for non-admin accounts). Forgejo's own SSH server is
  # disabled to avoid fighting with the system OpenSSH on port 22 — clone
  # over HTTPS (https://git.audioboss.win/<user>/<repo>.git) for now.
  services.forgejo = {
    enable = true;
    lfs.enable = true;
    settings = {
      server = {
        DOMAIN     = "git.audioboss.win";
        ROOT_URL   = "https://git.audioboss.win/";
        HTTP_ADDR  = "127.0.0.1";  # Caddy is the only consumer, same pattern as Immich
        HTTP_PORT  = 1134;
        DISABLE_SSH = true;
      };
      service.DISABLE_REGISTRATION = true;
      mailer.ENABLED = false;
      actions.ENABLED = true;
    };
  };

  # Forgejo Actions runner, host mode (jobs run directly on lovefield, no
  # Docker). Used by pcktnz-web's .forgejo/workflows/deploy.yml, which runs
  # /srv/pcktnz-web/deploy/lovefield.sh. Written by hand rather than via
  # services.forgejo-runner because that module forces a DynamicUser, which
  # can't write the galac-owned checkout or use sudo.
  #
  # Runs as galac (owner of /srv/pcktnz-web), so any workflow on a repo this
  # runner is registered to executes as galac — register it only for repos you
  # trust. `forgejo-runner register` is deprecated; the connection (UUID +
  # token) is declared in /var/lib/forgejo-runner/config.yaml instead. That
  # file holds a secret so it stays out of the repo / Nix store. One-time:
  #   1. Forgejo web UI > repo (or user) Settings > Actions > Runners >
  #      Create new runner; copy the UUID and token it shows.
  #   2. As galac, create /var/lib/forgejo-runner/config.yaml (chmod 600):
  #        runner:
  #          labels: ["lovefield:host"]
  #        server:
  #          connections:
  #            default:
  #              url: https://git.audioboss.win/
  #              uuid: <uuid>
  #              token: <token>
  #   3. sudo systemctl restart forgejo-runner-lovefield
  systemd.services.forgejo-runner-lovefield = {
    description = "Forgejo Actions runner (host mode)";
    wantedBy    = [ "multi-user.target" ];
    wants       = [ "network-online.target" ];
    after       = [ "network-online.target" "forgejo.service" ];
    # Skipped (not failed) until config.yaml has been created (see above).
    unitConfig.ConditionPathExists = "/var/lib/forgejo-runner/config.yaml";
    # What deploy/lovefield.sh needs: git, git-lfs, nix, plus the basics.
    # systemctl comes from the system profile. /run/wrappers must come first:
    # the setuid sudo lives there, and the copy in the system profile is not
    # setuid ("must be owned by uid 0 and have the setuid bit set").
    path = with pkgs; [
      "/run/wrappers"
      bash coreutils gnused gawk curl nodejs gitMinimal git-lfs config.nix.package
      "/run/current-system/sw"
    ];
    environment.HOME = "/var/lib/forgejo-runner";
    serviceConfig = {
      User             = "galac";
      Group            = "users";
      WorkingDirectory = "/var/lib/forgejo-runner";
      ExecStart        = "${pkgs.forgejo-runner}/bin/forgejo-runner daemon --config /var/lib/forgejo-runner/config.yaml";
      Restart          = "on-failure";
      RestartSec       = 10;
    };
  };

  # Lets the runner's deploy job restart the site without a password.
  security.sudo.extraRules = [{
    users    = [ "galac" ];
    commands = [{
      command  = "/run/current-system/sw/bin/systemctl restart pcktnz-web";
      options  = [ "NOPASSWD" ];
    }];
  }];

  # ProjectSend (self-hosted large-file sharing for external partners).
  # Reachable at https://share.audioboss.win — deliberately public (not
  # internalOnly): the whole point is that people outside the VPN/LAN get a
  # download link by email, with an expiry date and a message attached.
  # Secrets (DB/mail passwords, first admin account) live at
  # /etc/projectsend/secrets.env, NOT in this repo — see the runbook comment
  # at the top of modules/services/projectsend/default.nix.
  services.projectsend = {
    enable  = true;
    appUrl  = "https://share.audioboss.win";
    dataDir = "/mnt/storage/projectsend";
    # SMTP is required for the "share by email" workflow (recipients get
    # their download link by mail) — pick a real provider/relay and fill
    # this in, plus MAIL_USERNAME/MAIL_PASSWORD in secrets.env, before
    # relying on it. Proton Mail needs its paid Bridge app for SMTP, so it
    # won't work here as-is.
    # mail = {
    #   host        = "smtp.example.com";
    #   fromAddress = "share@audioboss.win";
    # };
  };

  # FileBrowser Quantum — Drive-style web file manager at
  # https://files.audioboss.win. Public (users log in from anywhere, phones
  # included; outside people get share links with password/expiry). Files are
  # plain files under /mnt/storage/filebrowser/files, owned by the filebrowser
  # group so galac/mir can also manage them from the shell. Secrets live at
  # /etc/filebrowser/secrets.env — see modules/services/filebrowser-quantum.
  services.filebrowser-quantum = {
    enable        = true;
    externalUrl   = "https://files.audioboss.win";
    dataDir       = "/mnt/storage/filebrowser";
    adminUsername = "galac";
    title         = "lovefield files";
  };
  users.groups.filebrowser.members = [ "galac" "mir" ];

  # Homepage dashboard — landing page at lovefield.audioboss.win with links to
  # every service plus root/storage free space. VPN/LAN-only (see caddy expose
  # below): it surfaces disk stats and every internal service link, so it's
  # not something to leave reachable from the public internet.
  services.homepage-dashboard = {
    enable = true;
    # Caddy rewrites the Host header to 127.0.0.1:<port> for every proxied
    # service (see caddy-server module) — homepage's Next.js host check must
    # match what it actually sees, not the public lovefield.audioboss.win name.
    allowedHosts = "127.0.0.1:${toString config.services.homepage-dashboard.listenPort}";

    settings = {
      title = "lovefield";
    };

    widgets = [
      { resources = { label = "System"; cpu = true; memory = true; uptime = true; }; }
      # Root only — the resources widget can't resolve a ZFS pool to a block
      # device (see storageStatusScript above); the "ZFS Storage" tile below
      # covers /mnt/storage instead.
      { resources = { label = "Storage"; expanded = true; disk = [ "/" ]; }; }
    ];

    services = [
      {
        Media = [
          { Jellyfin  = { href = "https://media.audioboss.win";  description = "Movies & TV"; }; }
          { Navidrome = { href = "https://music.audioboss.win";  description = "Music streaming"; }; }
          { Immich    = { href = "https://photos.audioboss.win"; description = "Photo backup"; }; }
        ];
      }
      {
        Infrastructure = [
          { "AdGuard Home" = { href = "https://dns.audioboss.win";     description = "DNS / ad blocking"; }; }
          { Forgejo        = { href = "https://git.audioboss.win";     description = "Git hosting"; }; }
          { qBittorrent    = { href = "https://torrent.audioboss.win"; description = "Torrent client (VPN-confined)"; }; }
          {
            "ZFS Storage" = {
              href        = "#";
              description = "RAIDZ1 pool free space";
              widget = {
                type = "customapi";
                url  = "http://127.0.0.1:8099/";
                mappings = [
                  { field = "avail"; label = "Free"; format = "bytes"; }
                  { field = "used";  label = "Used"; format = "bytes"; }
                ];
              };
            };
          }
        ];
      }
      {
        Files = [
          { "Syncthing (galac)" = { href = "https://sync-galac.audioboss.win"; description = "File sync"; }; }
          { "Syncthing (mir)"   = { href = "https://sync-mir.audioboss.win";   description = "File sync"; }; }
          { Files               = { href = "https://files.audioboss.win";     description = "FileBrowser: upload & share links"; }; }
          { ProjectSend         = { href = "https://share.audioboss.win";     description = "Share files with partners"; }; }
        ];
      }
      {
        Dev = [
          { "pcktnz-web" = { href = "https://pocketnoise.net"; description = "Personal site (public, via Cloudflare)"; }; }
        ];
      }
    ];
  };

  # The nixpkgs module's default hardening (PrivateDevices + DevicePolicy=closed)
  # blocks the resources widget above from reading real disk devices, causing
  # "Drive not found for target: ..." for every mount (root included — not a
  # ZFS-specific issue): https://github.com/NixOS/nixpkgs/issues/500003
  # Loosen just device access; everything else in the module's hardening stays.
  systemd.services.homepage-dashboard.serviceConfig = {
    PrivateDevices = lib.mkForce false;
    DevicePolicy   = lib.mkForce "auto";
  };

  # Backs the "ZFS Storage" tile on the Homepage dashboard — see
  # storageStatusScript above. Loopback only; Homepage is the only consumer.
  systemd.services.storage-status = {
    description = "ZFS pool free-space API for the Homepage dashboard";
    wantedBy    = [ "multi-user.target" ];
    after       = [ "zfs-import.target" "network.target" ];
    serviceConfig = {
      Type       = "simple";
      ExecStart  = "${pkgs.python3}/bin/python3 ${storageStatusScript}";
      Restart    = "always";
      RestartSec = "5s";
    };
  };

  services.caddy-server = {
    enable    = true;
    domain    = "audioboss.win";
    email     = "outpost-admin@proton.me";
    vpnSubnet = "10.134.0.0/24";
    lanSubnet = "10.0.0.0/24";
    # Separate Cloudflare account from audioboss.win, so a separate token.
    extraDomains."pocketnoise.net".cloudflareTokenFile = "/etc/cloudflare/pocketnoise-api-token";
    expose = [
      { subdomain = "sync-galac"; port = 8384; internalOnly = true;}  # Syncthing (galac)
      { subdomain = "sync-mir";   port = 8385; internalOnly = true;}  # Syncthing (mir)
      { subdomain = "media";      port = 8096; }                   # Jellyfin (caddy sanity check)
      { subdomain = "dns";        port = 3000; internalOnly = true;}
      { subdomain = "photos";     port = 2283; }   # Immich (public — see the Immich block above)
      { subdomain = "music";      port = 4533; }   # Navidrome
      { subdomain = "torrent";    port = 8080; internalOnly = true;}  # qBittorrent (VPN-confined)
      # { subdomain = "docs";    port = 28981; }  # Paperless
      { subdomain = "git";       port = 1134; }   # Forgejo
      { subdomain = "lovefield"; port = config.services.homepage-dashboard.listenPort; internalOnly = true; }  # Homepage dashboard
      { subdomain = "share";     port = config.services.projectsend.port; }  # ProjectSend (public — see services.projectsend above)
      # FileBrowser Quantum (public). Needs the real Host header for its cookies/URLs.
      { subdomain = "files";     port = config.services.filebrowser-quantum.port; rewriteHost = false; }
      # pcktnz-web: public. Behind Cloudflare's proxy: WAN traffic must come through Cloudflare,
      # and the app sees the real visitor (see caddy-server's `cloudflare`).
      {
        domain     = "pocketnoise.net";
        subdomain  = null;  # apex
        port       = config.services.pcktnz-web.port;
        cloudflare = true;
      }
    ];
  };

  # Redirects onto the pcktnz-web apex: www, and the site's old audioboss.win
  # address (drop that one, and its cloudflare-dyndns entry, once nobody uses it).
  services.caddy.virtualHosts = {
    "www.pocketnoise.net" = {
      useACMEHost = "pocketnoise.net";
      extraConfig = "redir https://pocketnoise.net{uri} permanent";
    };
    "pcktnz.audioboss.win" = {
      useACMEHost = "audioboss.win";
      extraConfig = "redir https://pocketnoise.net{uri} permanent";
    };
  };

  # Declaring this (rather than the manual `groupadd media` from the storage
  # runbook) means a fresh install gets correct /mnt/storage/media group
  # ownership without a manual step. gid intentionally unset — matches
  # whatever the group already has from the manual setup on lovefield itself.
  users.groups.media = { };

  users.users.galac = {
    isNormalUser = true;
    description  = "galac";
    extraGroups  = [ "networkmanager" "wheel" "media" ];
    shell        = pkgs.zsh;
  };

  users.users.mir = {
    isNormalUser = true;
    description  = "mir";
    extraGroups  = [ "networkmanager" "wheel" "media" ];
    shell        = pkgs.zsh;
    # Password is locked until set manually: sudo passwd mir
  };

  system.stateVersion = "26.05";

  home-manager.users.galac.programs.zsh.shellAliases.rebuild =
    "cd /etc/nixos; sudo git pull; sudo nixos-rebuild switch --flake .#lovefield";

  home-manager.users.galac.programs.zsh.shellAliases.pn-admin =
    "sudo /srv/pcktnz-web/target/release/server admin";
}
