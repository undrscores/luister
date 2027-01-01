# luister

A small music player, in the terminal or in a window (made for uwc + oblong).

    luister <file or folder>...             # in the terminal
    luister --window [file or folder]...    # in a window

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

In the window the mouse works too: click a song to play it, click or drag in the two bars, and turn the wheel over the
list or the volume. Without a file it opens your folder for music (that of xdg-user-dirs, or `~/Music`), and waits.
Opened from a menu or a file manager, luister is a window.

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

Entries in `~/.config/mimeapps.list` go over the module.

## Licence

MIT. `vendor/` has [miniaudio](https://miniaud.io) 0.11.26 and [stb_vorbis](https://github.com/nothings/stb), which are
public domain.

## Working on it

    nix develop -c zig build
    nix develop -c zig build test
    nix build
    nix build .#checks.x86_64-linux.session -L    # a virtual NixOS machine

Source: `src/main.zig` (event loop), `player.zig` (the state, and what every order does), `audio.zig` (miniaudio),
`playlist.zig` (folders, shuffle, repeat), `tags.zig` (title and artist), `ui.zig` (terminal: screen and keys), `gui.zig` (window: what is in it,
mouse and keys), `canvas.zig` (drawing, and letters with fontconfig and FreeType), `wayland.zig` (from kijk),
`mpris.zig` (D-Bus).
