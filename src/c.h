// How miniaudio is built. The C code and the Zig code both read this file, because these options change the layout of
// miniaudio's structs: the two must agree.

#ifndef LUISTER_ONLY_SOUND
#define _GNU_SOURCE // for memfd_create
#endif

// Link to the sound libraries instead of searching for them at run time: NixOS has no standard place to find them in.
#define MA_NO_RUNTIME_LINKING

#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS
#define MA_ENABLE_PULSEAUDIO // PipeWire speaks this too
#define MA_ENABLE_ALSA

#define MA_NO_ENCODING
#define MA_NO_GENERATION

#include "miniaudio.h"

// In miniaudio.c.
void luister_quiet_alsa(void);

#include "ff.h"
// Plays what miniaudio cannot.
extern ma_decoding_backend_vtable luister_ffmpeg;

#include <dbus/dbus.h>

#ifndef LUISTER_ONLY_SOUND // The rest is only for the window.
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>
#include "xdg-activation-v1-client-protocol.h"
#include "cursor-shape-v1-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#endif
