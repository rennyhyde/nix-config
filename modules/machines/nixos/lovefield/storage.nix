{ config, lib, pkgs, ... }:
{
  # RAIDZ1 pool "storage" across the 4x2TB USB DAS drives (~5.4TB usable,
  # survives 1 drive failure). Pool itself is created manually on lovefield
  # (needs real /dev/disk/by-id paths for the physical drives) — see
  # ~/Documents/code/lovefield/CLAUDE.md for the runbook. Root stays on ext4.
  boot.supportedFilesystems = [ "zfs" ];
  networking.hostId = "b011e6d7";

  boot.zfs.extraPools = [ "storage" ];
  boot.zfs.forceImportRoot = false;  # root is ext4, not ZFS — this setting doesn't apply

  services.zfs.autoScrub.enable = true;

  # Periodic ZFS snapshots (sanoid). Same pool, so this guards against deletion and
  # mistakes, not against losing the pool; see the Immich section of readme.md.
  # To cover another dataset, add it under `datasets` with a template.
  services.sanoid = {
    enable = true;
    templates.photos = {
      hourly    = 24;
      daily     = 30;
      monthly   = 6;
      autosnap  = true;
      autoprune = true;
    };
    datasets."storage/immich".useTemplate = [ "photos" ];
  };
}
