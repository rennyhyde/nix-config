{ config, pkgs, lib, ... }:
let
  cfg = config.services.pcktnz-web;
  caddyCfg = config.services.caddy-server;
in {
  # pcktnz-web: personal site (Rust / Leptos SSR + wasm hydration on Axum).
  #
  # This is a DEV deployment: the binary is built by hand on lovefield from a
  # git checkout (not by Nix), and this module only runs it and puts it behind
  # Caddy. It is a feedback preview, not the production site: expose it either
  # internalOnly (LAN/VPN-only) or with basicAuth (public, shared password).
  # Never expose it with neither — chat and the email signup have no rate
  # limiting yet, so an open instance is a spam target. With basicAuth, also
  # add its hostname to services.cloudflare-dyndns.domains so WAN can resolve it.
  #
  # One-time setup on lovefield (full runbook: lovefield readme.md, "pcktnz-web"):
  #   git clone https://git.audioboss.win/galac/pcktnz-web <srcDir>   # as galac
  #   cd <srcDir> && git lfs pull
  #   nix develop -c cargo leptos build --release
  #   sudo systemctl restart pcktnz-web
  # Later updates: ./deploy/lovefield.sh from inside the checkout.
  #
  # The unit is skipped (not failed) while <srcDir>/target/release/server is
  # missing, so a rebuild of lovefield before the first site build is harmless.
  #
  # Usage in a machine's configuration.nix:
  #   services.pcktnz-web.enable = true;
  #   services.caddy-server.expose = [
  #     { domain = "pocketnoise.net"; subdomain = null; port = config.services.pcktnz-web.port; internalOnly = true; }
  #     # or, public:  basicAuth = { user = "preview"; hash = "$2a$14$..."; };
  #   ];

  options.services.pcktnz-web = {
    enable = lib.mkEnableOption "pcktnz-web dev server (built by hand from a git checkout)";

    port = lib.mkOption {
      type        = lib.types.port;
      default     = 3100;
      description = "Loopback port the site listens on. 3000 is taken by AdGuard Home's web UI.";
    };

    srcDir = lib.mkOption {
      type        = lib.types.path;
      default     = "/srv/pcktnz-web";
      description = ''
        Git checkout of pcktnz-web. Owned by `owner` so the build can run as a
        normal user. The service reads target/release/server, target/site/,
        content/ from here.
      '';
    };

    siteUrl = lib.mkOption {
      type        = lib.types.str;
      default     = "https://pocketnoise.net";
      description = "Public base URL (no trailing slash), passed as SITE_URL; the RSS feed builds its links from it.";
    };

    owner = lib.mkOption {
      type        = lib.types.str;
      default     = "galac";
      description = "User that owns srcDir and runs the builds.";
    };

    backup = {
      dir = lib.mkOption {
        type        = lib.types.nullOr lib.types.str;
        default     = null;
        example     = "/home/galac/backups/pcktnz-web";
        description = ''
          Where the daily site.db snapshots go (owned by `owner`, mode 0700),
          e.g. a Syncthing folder shared Send Only to another machine. Its
          parent must be on the same filesystem (snapshots are staged there
          and renamed in, so Syncthing never sees a half-written file).
          null disables the backup timer.
        '';
      };
      keepDays = lib.mkOption {
        type        = lib.types.ints.positive;
        default     = 14;
        description = "Snapshots older than this many days are deleted.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # Checkout dir, created once; the clone/pull and build happen as `owner`.
    # The backup dir's parent too, so tmpfiles doesn't create it root-owned.
    systemd.tmpfiles.rules = [
      "d ${cfg.srcDir} 0755 ${cfg.owner} users -"
    ] ++ lib.optionals (cfg.backup.dir != null) [
      "d ${dirOf cfg.backup.dir} 0700 ${cfg.owner} users -"
      "d ${cfg.backup.dir} 0700 ${cfg.owner} users -"
    ];

    # Daily consistent snapshot of the live db. The db is in WAL mode and
    # being written, so a plain file copy can be torn or miss recent writes;
    # sqlite3's .backup uses SQLite's online backup API instead. Runs as root
    # because the db sits under /var/lib/private (see the app's admin notes;
    # SQLite chowns any -wal/-shm it creates back to the db's owner).
    # Run one now: sudo systemctl start pcktnz-web-backup
    systemd.services.pcktnz-web-backup = lib.mkIf (cfg.backup.dir != null) {
      description = "Snapshot pcktnz-web's site.db";
      path        = [ pkgs.sqlite pkgs.coreutils pkgs.findutils ];
      serviceConfig.Type = "oneshot";
      script = ''
        set -euo pipefail
        db=/var/lib/pcktnz-web/site.db
        [ -f "$db" ] || { echo "no $db yet, nothing to back up"; exit 0; }
        stage=$(mktemp -p ${lib.escapeShellArg (dirOf cfg.backup.dir)} .pcktnz-web-backup.XXXXXX)
        trap 'rm -f "$stage"' EXIT
        sqlite3 "$db" ".backup '$stage'"
        check=$(sqlite3 "$stage" 'PRAGMA integrity_check')
        [ "$check" = ok ] || { echo "snapshot failed integrity_check: $check" >&2; exit 1; }
        chown ${cfg.owner}:users "$stage"
        chmod 600 "$stage"
        mv "$stage" ${lib.escapeShellArg cfg.backup.dir}/site-$(date +%F).db
        find ${lib.escapeShellArg cfg.backup.dir} -maxdepth 1 -name 'site-*.db' -mtime +${toString cfg.backup.keepDays} -delete
      '';
    };
    systemd.timers.pcktnz-web-backup = lib.mkIf (cfg.backup.dir != null) {
      wantedBy    = [ "timers.target" ];
      timerConfig = {
        OnCalendar         = "*-*-* 04:00:00";
        Persistent         = true;   # catch up after downtime
        RandomizedDelaySec = "15m";
      };
    };

    # git-lfs: the content/ media is in LFS, and `git lfs pull` must work on
    # lovefield. (The build toolchain itself comes from the repo's flake, via
    # `nix develop` — nothing else needs installing system-wide.)
    environment.systemPackages = [ pkgs.git-lfs ];

    systemd.services.pcktnz-web = {
      description = "pcktnz-web dev server (Leptos SSR)";
      wantedBy    = [ "multi-user.target" ];
      after       = [ "network.target" ];
      # Don't crash-loop before the first `cargo leptos build --release`.
      unitConfig.ConditionPathExists = "${cfg.srcDir}/target/release/server";

      # ffmpeg/ffprobe: video sizes and the still frames used as video
      # thumbnails/posters (run on demand, results cached in media-cache).
      # The headless build skips the SDL/X/GUI libraries a server never needs.
      path = [ pkgs.ffmpeg-headless ];

      # No Cargo.toml metadata is read at runtime in a deployed binary, so the
      # leptos config comes from env vars (cargo-leptos sets the same ones
      # under `watch`). Everything the site writes (SQLite, resized images)
      # goes to the unit's StateDirectory; the checkout is read-only to it.
      environment = {
        LEPTOS_OUTPUT_NAME  = "site";
        LEPTOS_SITE_ROOT    = "${cfg.srcDir}/target/site";
        LEPTOS_SITE_PKG_DIR = "pkg";
        LEPTOS_SITE_ADDR    = "127.0.0.1:${toString cfg.port}";
        LEPTOS_ENV          = "PROD";
        CONTENT_DIR         = "${cfg.srcDir}/content/nodes";
        COURSEWORK_DIR      = "${cfg.srcDir}/content/coursework";
        DATABASE_URL        = "sqlite:///var/lib/pcktnz-web/site.db?mode=rwc";
        MEDIA_CACHE_DIR     = "/var/lib/pcktnz-web/media-cache";
        SITE_URL            = cfg.siteUrl;
        RUST_LOG            = "info";
      };

      serviceConfig = {
        Type             = "simple";
        ExecStart        = "${cfg.srcDir}/target/release/server";
        WorkingDirectory = cfg.srcDir;
        Restart          = "always";
        RestartSec       = "5s";
        DynamicUser      = true;
        StateDirectory   = "pcktnz-web";
        # Hardening: only the state dir is writable; the checkout is readable
        # through ProtectSystem=strict's read-only view of the filesystem.
        ProtectSystem    = "strict";
        ProtectHome      = true;
        PrivateTmp       = true;
        NoNewPrivileges  = true;

        # Resource caps: the site is public, and visitors can start image
        # renditions and ffmpeg runs (stills, web-copy encodes), so a flood
        # must not starve the rest of lovefield (Jellyfin, Immich, …).
        # The weights make it yield to other services under contention; the
        # quota is a hard ceiling. Rust's available_parallelism() reads the
        # cgroup quota, so media.rs sizes its rendition/encode pools to it.
        CPUWeight        = 50;          # default 100
        # Sized for lovefield (12 threads, 23 GiB; the site peaked at ~700 MB).
        CPUQuota         = "400%";      # at most four threads' worth
        IOWeight         = 50;
        MemoryHigh       = "2G";        # throttle and reclaim above this
        MemoryMax        = "3G";        # OOM-kill (then Restart=always) above this
        TasksMax         = 1024;        # tokio's blocking pool alone may reach 512

        # Further sandboxing (check with `systemd-analyze security pcktnz-web`).
        # It only serves HTTP and runs ffmpeg on local files.
        CapabilityBoundingSet   = "";
        PrivateDevices          = true;
        ProtectProc             = "invisible";
        ProtectClock            = true;
        ProtectHostname         = true;
        ProtectKernelTunables   = true;
        ProtectKernelModules    = true;
        ProtectKernelLogs       = true;
        ProtectControlGroups    = true;
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
        RestrictNamespaces      = true;
        RestrictRealtime        = true;
        RestrictSUIDSGID        = true;
        LockPersonality         = true;
        SystemCallArchitectures = "native";
        SystemCallFilter        = [ "@system-service" "~@privileged" ];
        UMask                   = "0077";
      };
    };

    # The Caddy vhost itself comes from services.caddy-server.expose in the
    # machine config (so internalOnly gating stays in one place); nothing to
    # add here. This assertion just catches enabling the site with no proxy.
    assertions = [{
      assertion = caddyCfg.enable;
      message   = "services.pcktnz-web is only reachable through services.caddy-server; enable it and add an expose entry.";
    }];
  };
}
