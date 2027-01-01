// What FFmpeg does for luister: see ff.c.
#include <stddef.h>
#include <stdint.h>

typedef struct {
    // Or null. Whatever bytes are in the file.
    char *title, *artist, *album, *track_gain, *album_gain, *track_peak, *album_peak, *r128_track, *r128_album;
    double seconds; // 0 if it does not say
    uint8_t *picture; // a .jpg or .png, as it is in the file
    size_t picture_len;
} luister_facts;

// What a file says about itself. `picture`: that too. Returns 0 if it cannot be read.
int luister_read(const char *path, int picture, luister_facts *out);
void luister_free(luister_facts *facts);

// The pixels (0x00RRGGBB) of a picture, at most `box` wide and high; null if it is none. For free().
uint32_t *luister_picture(const uint8_t *data, size_t len, int box, int *w, int *h);
// In another size. Returns 0 if that cannot be.
int luister_scale(const uint32_t *from, int w, int h, uint32_t *to, int to_w, int to_h);
