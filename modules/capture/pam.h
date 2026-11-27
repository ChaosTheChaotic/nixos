// Incremental reader for stream of PAM (p7) RGBA frames
// Every frame is:
// P7\nWIDTH w\nHEIGHT h\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n
// <w*h*4 bytes of RGBA>
// So frame size travels with it
#ifndef SCR_PAM_H
#define SCR_PAM_H

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define PAM_MAX_DIM 16384u
#define PAM_MAX_HDR 256u
#define PAM_MIN_FREE (256u * 1024u)
#define PAM_INIT_CAP (1u << 20)
#define PAM_GROW_FACTOR 2u
#define PAM_RGBA_CHANNELS 4u
#define PAM_STRTUL_BASE 10
#define PAM_MAGIC_LEN 3u
#define PAM_NUL_CHAR '\0'

enum {
  PAM_OK = 0,
  PAM_EOF = 0,
  PAM_NEED_MORE = 0,
  PAM_FRAME_READY = 1,
  PAM_NO_BYTES = 0,
  PAM_NO_CONSUME = 0
};

struct pam_reader {
  uint8_t *buf;
  size_t cap, off, len; // unread bytes are buf[off..len)
  bool have_hdr;
  uint32_t w, h;
  size_t hdr_len,
      need;       // header bytes, payload bytes of the frame in progres
  size_t consume; // completed frame handed out; dropped on next call
};

static inline void pam_free(struct pam_reader *r) {
  free(r->buf);
  memset(r, PAM_NO_BYTES, sizeof *r);
}

static inline void pam_reset(struct pam_reader *r) {
  r->off = r->len = PAM_NO_BYTES;
  r->have_hdr = false;
  r->consume = PAM_NO_CONSUME;
}

static inline void pam_apply_consume(struct pam_reader *r) {
  if (r->consume) {
    r->off += r->consume;
    r->consume = PAM_NO_CONSUME;
    r->have_hdr = false;
  }
}

// Make room for at least extra more bytes. Invalidates payload pointers
static inline int pam_reserve(struct pam_reader *r, size_t extra) {
  pam_apply_consume(r);
  if (r->off > PAM_NO_BYTES) {
    memmove(r->buf, r->buf + r->off, r->len - r->off);
    r->len -= r->off;
    r->off = PAM_NO_BYTES;
  }
  if (r->cap - r->len >= extra)
    return PAM_OK;
  size_t ncap = r->cap ? r->cap : PAM_INIT_CAP;
  while (ncap - r->len < extra)
    ncap *= PAM_GROW_FACTOR;
  uint8_t *nb = (uint8_t *)realloc(r->buf, ncap);
  if (!nb)
    return -ENOMEM;
  r->buf = nb;
  r->cap = ncap;
  return PAM_OK;
}

// Append bytes
static inline int pam_feed(struct pam_reader *r, const void *data, size_t n) {
  int e = pam_reserve(r, n);
  if (e < PAM_OK)
    return e;
  memcpy(r->buf + r->len, data, n);
  r->len += n;
  return PAM_OK;
}

// One read() from non blocking fd.
// Returns bytes read, o on EOF, -EGAIN when drained, other -errno on failure
static inline ssize_t pam_read_fd(struct pam_reader *r, int fd) {
  size_t want = PAM_MIN_FREE;
  if (r->have_hdr && r->hdr_len + r->need > r->len - r->off)
    want = r->hdr_len + r->need - (r->len - r->off); // rest of this frame
  if (want < PAM_MIN_FREE)
    want = PAM_MIN_FREE;
  int e = pam_reserve(r, want);
  if (e < PAM_OK)
    return e;
  ssize_t n = read(fd, r->buf + r->len, r->cap - r->len);
  if (n < PAM_EOF)
    return -errno;
  r->len += (size_t)n;
  return n;
}

static inline bool pam_hdr_field(const char *hdr, const char *key,
                                 uint32_t *out) {
  const char *p = strstr(hdr, key);
  if (!p)
    return false;
  p += strlen(key);
  char *end;
  unsigned long v = strtoul(p, &end, PAM_STRTUL_BASE);
  if (end == p)
    return false;
  *out = (uint32_t)v;
  return true;
}

// 1: a whole frame available (*payload valid until next pam_ call)
// 0: need more data
// <0: proto error (-EPROTO) caller should drop stream
static inline int pam_next(struct pam_reader *r, uint32_t *w, uint32_t *h,
                           const uint8_t **payload) {
  pam_apply_consume(r);

  if (!r->have_hdr) {
    size_t avail = r->len - r->off;
    if (avail == PAM_NO_BYTES || !r->buf)
      return PAM_NEED_MORE;
    size_t scan = avail < PAM_MAX_HDR ? avail : PAM_MAX_HDR;
    const uint8_t *base = r->buf + r->off;
    const char tag[] = "ENDHDR\n";
    const size_t tl = sizeof tag - 1;
    size_t pos = PAM_NO_BYTES;
    bool found = false;
    for (; pos + tl <= scan; pos++) {
      if (memcmp(base + pos, tag, tl) == PAM_OK) {
        found = true;
        break;
      }
    }
    if (!found)
      return avail >= PAM_MAX_HDR ? -EPROTO : PAM_NEED_MORE;
    size_t hdr_len = pos + tl;

    char hdr[PAM_MAX_HDR + 1];
    memcpy(hdr, base, hdr_len);
    hdr[hdr_len] = PAM_NUL_CHAR;
    uint32_t pw = 0, ph = 0, depth = 0;
    if (strncmp(hdr, "P7\n", PAM_MAGIC_LEN) != PAM_OK ||
        !pam_hdr_field(hdr, "WIDTH ", &pw) ||
        !pam_hdr_field(hdr, "HEIGHT ", &ph) ||
        !pam_hdr_field(hdr, "DEPTH ", &depth) || depth != PAM_RGBA_CHANNELS ||
        pw == 0 || ph == 0 || pw > PAM_MAX_DIM || ph > PAM_MAX_DIM)
      return -EPROTO;
    r->w = pw;
    r->h = ph;
    r->hdr_len = hdr_len;
    r->need = (size_t)pw * ph * PAM_RGBA_CHANNELS;
    r->have_hdr = true;
  }

  if (r->len - r->off < r->hdr_len + r->need)
    return PAM_NEED_MORE;

  *w = r->w;
  *h = r->h;
  *payload = r->buf + r->off + r->hdr_len;
  r->consume = r->hdr_len + r->need;
  return PAM_FRAME_READY;
}

#endif
