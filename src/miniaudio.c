// The one place where the code of miniaudio is compiled. With stb_vorbis's declarations before it, it plays .ogg too.
#define STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

#define LUISTER_ONLY_SOUND
#define MINIAUDIO_IMPLEMENTATION
#include "c.h"

#undef STB_VORBIS_HEADER_ONLY
#include "stb_vorbis.c"

// ALSA writes about everything that does not work, in the middle of the screen. luister says itself what is wrong.
#include <alsa/asoundlib.h>

static void quiet(int prio, int interface, const char *file, int line, const char *function, int errcode,
                  const char *fmt, va_list arg) {}

void luister_quiet_alsa(void) { snd_lib_log_set_handler(quiet); }
