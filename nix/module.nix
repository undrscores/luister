# `programs.luister.enable = true;` on NixOS: luister, and it opens your music.
# `luister` is this repository, as a flake input or from `builtins.fetchGit`.
luister:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.luister;
  types = [
    "audio/flac"
    "audio/mpeg"
    "audio/ogg"
    "audio/vnd.wave"
    "audio/wav"
    "audio/x-flac"
    "audio/x-vorbis+ogg"
    "audio/x-wav"
  ];
in
{
  options.programs.luister = {
    enable = lib.mkEnableOption "luister, a small music player for the terminal";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix {
        commit = luister.shortRev or luister.dirtyShortRev or null;
      };
      defaultText = lib.literalMD "luister from this repository, built with your nixpkgs";
      description = "The luister to use.";
    };

    defaultPlayer = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether music opens in luister, in a terminal. What is in your own {file}`~/.config/mimeapps.list` goes over it.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];
    xdg.mime.defaultApplications = lib.mkIf cfg.defaultPlayer (
      lib.genAttrs types (_: lib.mkDefault "luister.desktop")
    );
    # Opens the terminal for luister.desktop: xdg-open and most file managers cannot do that themselves, or not with foot.
    xdg.terminal-exec = {
      enable = lib.mkDefault true;
      settings.default = lib.mkDefault [ "foot.desktop" ]; # another one if it is not there
    };
  };
}
