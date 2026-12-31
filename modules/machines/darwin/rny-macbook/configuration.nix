{ pkgs, ... }:
{
  environment.systemPath = [
  	"/opt/homebrew/bin"
  	"/opt/homebrew/sbin"
  	"/Users/galac/.local/bin"   # `uv tool install` binaries (osxphotos)
 	  "/Library/TeX/texbin"
  ];

  environment.loginItems = {
    enable = true;
    items = [
      "/Applications/LinearMouse.app"
      # "/Users/galac/Applications/Flux.app"
      "/Applications/ProtonVPN.app"
      "/Applications/Bitwarden.app"
    ];
  };

  ### Homebrew
  homebrew = {
    enable = true;
    onActivation.autoUpdate = true;
    onActivation.cleanup = "zap";     # remove anything not listed here
    onActivation.extraFlags = [ "--force" ];
    casks = [
      "firefox"
      "ghostty"
      "signal"
      "spotify"
      "libreoffice"
      "affinity"
      "reaper"
      "claude"
      "claude-code"
      "arduino-ide"
      "autodesk-fusion"
      "kicad"
      "vlc"
      "audacity"
      "discord"
      "google-chrome" # Just in case
      "yubico-authenticator"
      "protonvpn"
      "proton-drive"
      "proton-mail"
      "linearmouse"   # Fixes mouse scrolling direction and trackpad
      "bitwarden"
      "anytype"
      "figma"
      "rekordbox"
      "mixxx"
      "steam"
      "darktable"
      "obsidian"
      "zettlr"
      "zotero"
      "mactex"
      "petrichor"
      "soulseek"
      "rustdesk"
      "touchdesigner"
      "obs"
      "etcher"
      "syncthing-app"
      "freecad"
      "orbstack"      # Docker runtime; optional remote Immich ML server for lovefield (mom-photos-unification)
      #"jellyfin"
      # Not on homebrew or nix:
      #
      # Serato DJ Pro
    ];
    brews = [
      "wireguard-tools"
      "immich-go"
      "exiftool"      # inspecting photo/video metadata (mom-photos-unification)
      "uv"            # `uv tool install osxphotos`
      "rsync"         # GNU rsync (macOS ships openrsync); copying the photo libraries
      "ffmpeg"
      "yt-dlp"
      "git-lfs"
      "btop"
    ];
  };

  system.stateVersion = 5;

  users.users.galac = {
     home = "/Users/galac";
  };

  system.primaryUser = "galac";

  fonts.packages = with pkgs; [
    nerd-fonts._0xproto
    source-code-pro
  ];

  home-manager.users.galac.programs.zsh.shellAliases.rebuild =
    "sudo darwin-rebuild switch --flake /etc/nix-darwin#rny-macbook";
}
