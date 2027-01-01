# luister

A small music player, in the terminal or in a window (made for uwc + oblong).

    luister [file or folder]...             # in the terminal
    luister --window [file or folder]...    # in a window

Plays FLAC, MP3, WAV, Ogg Vorbis, Opus and M4A (AAC or ALAC). A file plays, and then the others in its folder; a folder plays all that is in it,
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
| `/` | search: type words of a title, artist, album or file name; `Enter` plays, Down Up choose, `Esc` goes back |
| `q`, `Esc` | quit |

In the window the mouse works too: click a song to play it, click or drag in the two bars, and turn the wheel over the
list or the volume. Opened from a menu or a file manager, luister is a window, and there is one: what you open while it
is there, plays in it.

Started without a file it goes back to where you were: the same songs, place, volume, shuffle and repeat (kept in
`~/.local/state/luister`). It waits until you let it play. The first time that is your folder for music (that of
xdg-user-dirs, or `~/Music`).

The cover is the picture in the file, or else `cover`, `folder`, `front` or `album` (.jpg, .png or .webp) in its folder.
Songs of the same sample rate follow each other without a gap. If your files have ReplayGain tags (`rsgain`, for
example, writes them), all play as loud: an album as a whole, or with shuffle each song by itself.

Other programs see what plays and can control it (MPRIS). For the bar of oblong, add `"media"` to the `right` line that is in your
`bar` already, and leave the rest of that line: what is not on it is not in the bar. For example:

```kdl
bar {
    right "media" "tray" "network" "volume"
}
```

## Colors

They are those of oblong. Put others in `~/.config/luister/config` (or `programs.luister.colors` on NixOS):

```
background = #000000
text = #d4d4d4
dim = #737373       # what matters less
accent = #d97757
line = #2b2b2b
```

## NixOS

In your `flake.nix`:

```nix
inputs = {
  # what you have there
  luister.url = "github:undrscores/luister";
  luister.inputs.oblong.follows = "oblong";
  luister.inputs.nixpkgs.follows = "nixpkgs";
};

outputs = { nixpkgs, luister, ... }: {   # luister next to what you have there
```

and in the `modules` of your system:

```nix
luister.nixosModules.default
{
  programs.luister.enable = true;        # installs it, and music opens in it
  # programs.luister.defaultPlayer = false;
  # programs.luister.colors.accent = "#d97757";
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
  open.prepend_rules = [ { url = "*.{flac,mp3,wav,ogg,oga,opus,m4a,m4b}"; use = [ "luister" "reveal" ]; } ];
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

Source: `src/main.zig` (event loop), `player.zig` (what plays, and what every order does), `audio.zig` (miniaudio),
`ff.c` (FFmpeg: tags, pictures, Opus and M4A), `playlist.zig` (folders, shuffle, repeat), `library.zig` (what is known of
each song), `search.zig`, `tags.zig` (title, artist, loudness), `cover.zig`, `state.zig` (what is remembered), `theme.zig` (colors), `ui.zig`
(terminal: screen and keys), `gui.zig` (window: what is in it, mouse and keys), `canvas.zig` (drawing, and letters with
fontconfig and FreeType), `wayland.zig` (from kijk), `mpris.zig` (D-Bus).
