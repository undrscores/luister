# Changes

## 0.1.0 (not released yet)

The first version: FLAC, MP3, WAV, Ogg Vorbis, Opus and M4A in the terminal or in a window, black for OLED monitors.

- Folders, shuffle, repeat, and search.
- Titles, artists, lengths and covers. No gap between songs, and all as loud (ReplayGain).
- One window: what is opened while it is there, plays in it. It remembers where you were.
- Colors in the config.
- Control by other programs (MPRIS). A Nix package and a NixOS module.

### Known limits

- Not yet used with real speakers.
- There is a gap of about 0.15 seconds between songs when the sample rate changes.
- No AAC without a container (.aac), and no WMA, APE or others.
- The window shows no emoji in color, and does not join letters (Arabic, for example) or write from right to left.
