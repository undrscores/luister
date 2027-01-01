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
    "audio/mp4"
    "audio/mpeg"
    "audio/ogg"
    "audio/opus"
    "audio/vnd.wave"
    "audio/wav"
    "audio/x-flac"
    "audio/x-m4a"
    "audio/x-m4b"
    "audio/x-opus+ogg"
    "audio/x-vorbis+ogg"
    "audio/x-wav"
  ];
  colors = [
    "background"
    "text"
    "dim"
    "accent"
    "line"
  ];
  config' = lib.concatMapAttrsStringSep "" (name: color: "${name} = ${color}\n") (
    lib.filterAttrs (_: color: color != null) cfg.colors
  );
in
{
  options.programs.luister = {
    enable = lib.mkEnableOption "luister, a small music player, in the terminal or a window";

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
        Whether music opens in luister, in a window. What is in your own {file}`~/.config/mimeapps.list` goes over it.
      '';
    };

    colors = lib.genAttrs colors (
      name:
      lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "#?[0-9a-fA-F]{6}");
        default = null;
        example = "#d97757";
        description = ''
          The color `${name}`. Without, that of oblong. {file}`~/.config/luister/config` goes over it.
        '';
      }
    );
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];
    environment.etc."xdg/luister/config" = lib.mkIf (config' != "") { text = config'; };
    xdg.mime.defaultApplications = lib.mkIf cfg.defaultPlayer (
      lib.genAttrs types (_: lib.mkDefault "luister.desktop")
    );
  };
}
