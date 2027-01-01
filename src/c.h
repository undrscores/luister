// How miniaudio is built. The C code and the Zig code both read this file, because these options change the layout of
// miniaudio's structs: the two must agree.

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

#include <dbus/dbus.h>
