# luister

A small music player for the terminal (made for uwc + oblong).

    luister <file or folder>...

Plays FLAC, MP3, WAV and Ogg Vorbis. A file plays, and then the others in its folder; a folder plays all that is in it,
and in the folders in that. With more than one, it plays only those.

| Key | Does |
|---|---|
| `Space` | play / pause |
| `h` `l`, Left Right | 5 seconds back / forward |
| `j` `k`, Down Up | next / previous track |
| `+` `-` | volume |
| `m` | mute |
| `s` | shuffle |
| `r` | repeat: off, all, one |
| `q`, `Esc` | quit |

Other programs see what plays and can control it (MPRIS). For the bar of oblong, add `media` to it:

```kdl
bar { right "media" "volume"; }   // and what else you have there
```

## NixOS

In your `flake.nix`:

```nix
inputs.luister.url = "github:undrscores/luister";
inputs.luister.inputs.oblong.follows = "oblong";
inputs.luister.inputs.nixpkgs.follows = "nixpkgs";
```

and in the `modules` of your system, with `luister` as an argument of `outputs`:

```nix
luister.nixosModules.default
{
  programs.luister.enable = true;        # installs it, and music opens in it
  # programs.luister.defaultPlayer = false;
}
```

Then `nixos-rebuild switch`. `nix flake update luister` gets a newer one. To only try it:

```bash
nix run github:undrscores/luister -- ~/Music
```

luister needs Zig 0.17, which nixpkgs has in unstable and 26.11.

For yazi, with Home Manager:

```nix
programs.yazi.settings = {
  opener.luister = [ { run = "luister %s"; block = true; desc = "Play in luister"; } ];
  open.prepend_rules = [ { url = "*.{flac,mp3,wav,ogg,oga}"; use = [ "luister" "reveal" ]; } ];
};
```

Entries in `~/.config/mimeapps.list` go over the module. Elsewhere than on NixOS, `data/luister.desktop` needs
`xdg-terminal-exec`.

## Licence

MIT. `vendor/` has [miniaudio](https://miniaud.io) 0.11.26 and [stb_vorbis](https://github.com/nothings/stb), which are
public domain.

## Working on it

    nix develop -c zig build
    nix develop -c zig build test
    nix build
    nix build .#checks.x86_64-linux.session -L    # a virtual NixOS machine

Source: `src/main.zig` (event loop), `player.zig` (the state, and what every order does), `audio.zig` (miniaudio),
`playlist.zig` (folders, shuffle, repeat), `tags.zig` (title and artist), `ui.zig` (screen and keys), `mpris.zig` (D-Bus).
