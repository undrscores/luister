# Changes

## 0.1.0 (not released yet)

The first version: FLAC, MP3, WAV and Ogg Vorbis in the terminal or in a window, black for OLED monitors. Folders, shuffle, repeat,
title and artist, and control by other programs (MPRIS). A Nix package and a NixOS module.

### Known limits

- Not yet used with real speakers.
- There is a tiny gap between tracks, and one of about 0.15 seconds when the sample rate changes.
- No M4A, AAC or Opus.
- Opening a song while luister already plays starts a second one beside it.
- The window shows no emoji in color, and does not join letters (Arabic, for example) or write from right to left.
- The volume and what played are not remembered.
