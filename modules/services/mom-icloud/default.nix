{ pkgs, ... }:
# Pull Mom's iCloud Photos onto lovefield with icloudpd and import them into her Immich
# account. Run by hand (it needs a 2FA code from her every couple of months):
#   sudo mom-icloud login | albums | download [icloudpd args] | import [--dry-run]
# Needs the dataset storage/mom-icloud mounted at /mnt/storage/mom-icloud, and
# /etc/mom-icloud.env (root:root, chmod 600) with APPLE_ID, MOM_API_KEY and, optionally,
# ADMIN_API_KEY (lets immich-go pause Immich's jobs while it uploads).
let
  # nixpkgs' icloudpd is too old for Apple's current sign-in, so use upstream's image.
  image = "docker.io/icloudpd/icloudpd:1.37.1";
  root = "/mnt/storage/mom-icloud";

  mom-icloud = pkgs.writeShellScriptBin "mom-icloud" ''
    set -euo pipefail
    [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
    ${pkgs.util-linux}/bin/mountpoint -q ${root} || { echo "${root} is not mounted" >&2; exit 1; }
    set -a; . /etc/mom-icloud.env; set +a
    install -d -m 700 ${root}/config
    install -d -m 750 ${root}/data ${root}/state

    # The password is asked for on the terminal and never saved. The signed-in
    # session (cookies) is saved in ${root}/config.
    icloudpd() {
      ${pkgs.podman}/bin/podman run --rm -it --name mom-icloud \
        -v ${root}/data:/data -v ${root}/config:/config \
        -e TZ=America/Chicago \
        ${image} icloudpd \
        --username "$APPLE_ID" --cookie-directory /config \
        --password-provider console --mfa-provider console "$@"
    }

    cmd="''${1:-}"
    [ $# -gt 0 ] && shift
    case "$cmd" in
      login)    icloudpd --auth-only "$@" ;;
      albums)   icloudpd --list-albums "$@" ;;
      download) icloudpd --directory /data \
                  --size original --size adjusted \
                  --live-photo-mov-filename-policy original \
                  --xmp-sidecar "$@" ;;
      import)   IMMICH_GO=${pkgs.immich-go}/bin/immich-go \
                  ${pkgs.python3}/bin/python3 -I -u ${./import.py} ${root} "$@" ;;
      *)        echo "usage: mom-icloud login|albums|download|import" >&2; exit 1 ;;
    esac
  '';
in
{
  environment.systemPackages = [ mom-icloud pkgs.tmux ];
}
