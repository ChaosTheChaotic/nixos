#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <systemd/sd-bus.h>

#include <pipewire/pipewire.h>
#include <spa/debug/types.h>
#include <spa/param/video/format-utils.h>
#include <spa/param/video/type-info.h>
#include <spa/utils/result.h>
#if defined(__has_include)
#if __has_include(<spa/param/buffers.h>)
#include <spa/param/buffers.h>
#endif
#endif

#include "pam.h"

#ifndef SCR_BIN
#define SCR_BIN "scr"
#endif

#define PORTAL_NAME "org.freedesktop.portal.Desktop"
#define PORTAL_PATH "/org/freedesktop/portal/desktop"
#define REQ_PREFIX PORTAL_PATH "/request"
#define SES_PREFIX PORTAL_PATH "/session"

#define START_TIMEOUT_MS 10000
#define RESPAWN_DELAY_MS 500
#define QUICK_FAIL_WINDOW_MS 3000
#define MAX_QUICK_FAILS 5

#define MS_PER_SEC 1000u
#define NS_PER_MS 1000000u
#define NS_PER_SEC 1000000000L
#define SUP_INTERVAL_NS (500 * 1000000L)
#define TIMER_IMMEDIATE_NS 1

#define DEFAULT_FPS 30
#define MIN_FPS 1
#define MAX_FPS 120
#define MAX_FRAMERATE_NUM 1000

#define FF_TERM_POLL_ITERS 40
#define FF_TERM_POLL_US (50 * 1000)
#define FF_PIPE_BUF_SIZE (1 << 20)
#define RGBA_CHANNELS 4u

#define SMALL_BUF_LEN 32
#define PARAM_BUF_LEN 512
#define FORMAT_BUF_LEN 1024
#define PW_BUFS_MIN 2
#define PW_BUFS_DEF 8
#define PW_BUFS_MAX 16
#define PW_BLOCKS 1
#define PW_ENUM_FMT_COUNT 3
#define PW_FRAC_DENOM 1
#define PW_DATA_PLANE_IDX 0
#define PW_PARAM_COUNT 1
#define ENV_EXTRA_SLOTS 2
#define SCR_SIZE_PREFIX "SCR_SIZE="
#define SCR_SIZE_PREFIX_LEN (sizeof(SCR_SIZE_PREFIX) - 1)
#define INVALID_FD (-1)
#define INVALID_PID 0
#define STDIN_FILENO_VAL 0
#define STDOUT_FILENO_VAL 1
#define NO_ARRAY_ITEMS 0
#define ORIGIN_COORD 0
#define DECIMAL_BASE 10

enum { PORTAL_RESP_OK = 0, PORTAL_RESP_CANCELLED = 1, PORTAL_RESP_ERROR = 2 };

enum { PORTAL_SOURCE_MONITOR = 1u };

enum { PORTAL_CURSOR_HIDDEN = 1u, PORTAL_CURSOR_EMBEDDED = 2u };

enum { SCREENCAST_IFACE_VERSION = 5u, SESSION_IFACE_VERSION = 1u };

enum {
  BUS_RET_HANDLED = 1,
  BUS_RET_UNHANDLED = 0,
  BUS_CLIENT_ENABLED = 1,
  ENTER_CONTAINER_DONE = 0,
  EXIT_OK = 0,
  EXIT_ERR = 1
};

extern char **environ;

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...) {
  char ts[SMALL_BUF_LEN];
  time_t t = time(NULL);
  struct tm tm;
  localtime_r(&t, &tm);
  strftime(ts, sizeof ts, "%H:%M:%S", &tm);
  fprintf(stderr, "%s scr-portal: ", ts);
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
  fflush(stderr);
}

static uint64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * MS_PER_SEC + (uint64_t)ts.tv_nsec / NS_PER_MS;
}

struct app {
  // loop + bus
  struct pw_main_loop *ml;
  struct pw_loop *loop;
  sd_bus *bus;
  sd_bus_slot *name_slot;
  struct spa_source *bus_io, *frame_timer, *sup_timer, *sig_term, *sig_int;

  // pipewire
  struct pw_context *ctx;
  struct pw_core *core;
  struct spa_hook core_listener;
  bool core_ok;

  // session (one at a time)
  char *session_path;
  char *session_sender;
  char *start_req; // pending Start request, NULL when answered
  uint64_t start_deadline;
  bool selected;

  // capture
  int fps;
  pid_t ff_pid;
  int ff_fd;
  struct spa_source *ff_io;
  struct pam_reader pam;
  uint64_t ff_started;
  bool ff_ever_framed; // this session produced at least one frame
  int quick_fails;
  bool respawn;
  uint64_t respawn_at;
  char tty[SMALL_BUF_LEN]; // active VT when ffmpeg was spawned
  uint32_t pin_w, pin_h;

  // latest frame
  uint8_t *fr_data;
  size_t fr_cap;
  uint32_t fr_w, fr_h;
  bool fr_valid;

  // stream
  struct pw_stream *stream;
  struct spa_hook stream_listener;
  struct spa_video_info_raw vinfo;
  bool have_format;
  bool node_ready;
  bool streaming;
  bool stream_err;
  uint32_t node_id;
};

static struct app A;

// ":1.42" -> "1_42" as required by the Request/Session path scheme
static char *escape_sender(const char *s) {
  if (*s == ':')
    s++;
  char *r = strdup(s);
  if (!r)
    return NULL;
  for (char *p = r; *p; p++)
    if (*p == '.')
      *p = '_';
  return r;
}

// Walk a{sv}; pull out handle_token / session_handle_token and skip the rest
static int parse_options(sd_bus_message *m, char **handle_token,
                         char **session_token) {
  int r = sd_bus_message_enter_container(m, 'a', "{sv}");
  if (r < 0)
    return r;
  while ((r = sd_bus_message_enter_container(m, 'e', "sv")) >
         ENTER_CONTAINER_DONE) {
    const char *key;
    r = sd_bus_message_read(m, "s", &key);
    if (r < 0)
      return r;
    const char *val = NULL;
    char **dst = NULL;
    if (!strcmp(key, "handle_token"))
      dst = handle_token;
    else if (session_token && !strcmp(key, "session_handle_token"))
      dst = session_token;
    if (dst) {
      r = sd_bus_message_read(m, "v", "s", &val);
      if (r < 0)
        return r;
      free(*dst);
      *dst = strdup(val);
    } else {
      r = sd_bus_message_skip(m, "v");
      if (r < 0)
        return r;
    }
    r = sd_bus_message_exit_container(m);
    if (r < 0)
      return r;
  }
  if (r < 0)
    return r;
  return sd_bus_message_exit_container(m);
}

static char *make_path(const char *prefix, sd_bus_message *m,
                       const char *token) {
  char *snd = escape_sender(sd_bus_message_get_sender(m));
  char *out = NULL;
  static unsigned counter;
  char fallback[SMALL_BUF_LEN];
  if (!token || !*token) {
    snprintf(fallback, sizeof fallback, "scr%u", ++counter);
    token = fallback;
  }
  if (snd && asprintf(&out, "%s/%s/%s", prefix, snd, token) < 0)
    out = NULL;
  free(snd);
  return out;
}

static int resp_begin(const char *req, uint32_t code, sd_bus_message **out) {
  sd_bus_message *s = NULL;
  int r = sd_bus_message_new_signal(
      A.bus, &s, req, "org.freedesktop.portal.Request", "Response");
  if (r < 0)
    return r;
  if ((r = sd_bus_message_append(s, "u", code)) < 0 ||
      (r = sd_bus_message_open_container(s, 'a', "{sv}")) < 0) {
    sd_bus_message_unref(s);
    return r;
  }
  *out = s;
  return 0;
}

static int resp_end(sd_bus_message *s) {
  int r = sd_bus_message_close_container(s);
  if (r >= 0)
    r = sd_bus_send(A.bus, s, NULL);
  sd_bus_message_unref(s);
  sd_bus_flush(A.bus);
  return r;
}

static void respond_error(const char *req, uint32_t code) {
  sd_bus_message *s;
  if (resp_begin(req, code, &s) >= 0)
    resp_end(s);
}

static void respond_session(const char *req, const char *session_path) {
  sd_bus_message *s;
  if (resp_begin(req, PORTAL_RESP_OK, &s) < 0)
    return;
  // The real portal sends session_handle as a plain string.
  sd_bus_message_append(s, "{sv}", "session_handle", "s", session_path);
  resp_end(s);
}

static void respond_empty(const char *req) {
  respond_error(req, PORTAL_RESP_OK);
}

static void respond_streams(const char *req, uint32_t node, uint32_t w,
                            uint32_t h) {
  sd_bus_message *s;
  if (resp_begin(req, PORTAL_RESP_OK, &s) < 0)
    return;
  sd_bus_message_open_container(s, 'e', "sv");
  sd_bus_message_append(s, "s", "streams");
  sd_bus_message_open_container(s, 'v', "a(ua{sv})");
  sd_bus_message_open_container(s, 'a', "(ua{sv})");
  sd_bus_message_open_container(s, 'r', "ua{sv}");
  sd_bus_message_append(s, "u", node);
  sd_bus_message_open_container(s, 'a', "{sv}");
  sd_bus_message_append(s, "{sv}", "position", "(ii)", ORIGIN_COORD,
                        ORIGIN_COORD);
  sd_bus_message_append(s, "{sv}", "size", "(ii)", (int32_t)w, (int32_t)h);
  sd_bus_message_append(s, "{sv}", "source_type", "u",
                        PORTAL_SOURCE_MONITOR); // monitor
  sd_bus_message_close_container(s);            // a{sv}
  sd_bus_message_close_container(s);            // (ua{sv})
  sd_bus_message_close_container(s);            // a(...)
  sd_bus_message_close_container(s);            // v
  sd_bus_message_close_container(s);            // {sv}
  resp_end(s);
}

static void emit_session_closed(const char *session_path) {
  sd_bus_message *s = NULL;
  if (sd_bus_message_new_signal(A.bus, &s, session_path,
                                "org.freedesktop.portal.Session", "Closed") < 0)
    return;
  sd_bus_message_append(s, "a{sv}", NO_ARRAY_ITEMS);
  sd_bus_send(A.bus, s, NULL);
  sd_bus_message_unref(s);
  sd_bus_flush(A.bus);
}

static void read_tty(char *out, size_t n) {
  FILE *f = fopen("/sys/class/tty/tty0/active", "re");
  out[PAM_NUL_CHAR] = PAM_NUL_CHAR;
  if (f) {
    if (fgets(out, (int)n, f))
      out[strcspn(out, "\n")] = PAM_NUL_CHAR;
    fclose(f);
  }
}

static void ff_drop_io(void) {
  if (A.ff_io) {
    pw_loop_destroy_source(A.loop, A.ff_io);
    A.ff_io = NULL;
  }
  if (A.ff_fd >= 0) {
    close(A.ff_fd);
    A.ff_fd = INVALID_FD;
  }
}

// SIGTERM, wait up to 2s, then SIGKILL
static void ff_kill(void) {
  ff_drop_io();
  if (A.ff_pid > INVALID_PID) {
    kill(A.ff_pid, SIGTERM);
    for (int i = 0; i < FF_TERM_POLL_ITERS; i++) {
      int st;
      if (waitpid(A.ff_pid, &st, WNOHANG) == A.ff_pid)
        goto done;
      usleep(FF_TERM_POLL_US);
    }
    kill(A.ff_pid, SIGKILL);
    waitpid(A.ff_pid, NULL, 0);
  }
done:
  A.ff_pid = INVALID_PID;
  pam_reset(&A.pam);
}

static void on_ff_io(void *data, int fd, uint32_t mask);

static int ff_spawn(void) {
  int pfd[2];
  if (pipe2(pfd, O_CLOEXEC) < 0)
    return -errno;
  fcntl(pfd[0], F_SETFL, O_NONBLOCK);
  fcntl(pfd[0], F_SETPIPE_SZ, FF_PIPE_BUF_SIZE); // best effort

	// inherit env but pin out size once we know it
  size_t n = 0;
  while (environ[n])
    n++;
  char **envp = calloc(n + ENV_EXTRA_SLOTS, sizeof *envp);
  char *sz = NULL;
  if (!envp)
    goto oom;
  size_t k = 0;
  for (size_t i = 0; i < n; i++)
    if (strncmp(environ[i], SCR_SIZE_PREFIX, SCR_SIZE_PREFIX_LEN) != 0 ||
        !A.pin_w)
      envp[k++] = environ[i];
  if (A.pin_w) {
    if (asprintf(&sz, "SCR_SIZE=%ux%u", A.pin_w, A.pin_h) < 0)
      goto oom;
    envp[k++] = sz;
  }
  envp[k] = NULL;

  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, STDIN_FILENO_VAL, "/dev/null", O_RDONLY,
                                   0);
  posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO_VAL);

  char *argv[] = {"scr", "raw", NULL};
  pid_t pid;
  int e = posix_spawn(&pid, SCR_BIN, &fa, NULL, argv, envp);
  posix_spawn_file_actions_destroy(&fa);
  free(envp);
  free(sz);
  close(pfd[1]);
  if (e) {
    close(pfd[0]);
    return -e;
  }

  A.ff_pid = pid;
  A.ff_fd = pfd[0];
  A.ff_started = now_ms();
  read_tty(A.tty, sizeof A.tty);
  pam_reset(&A.pam);
  A.ff_io = pw_loop_add_io(A.loop, A.ff_fd, SPA_IO_IN | SPA_IO_HUP | SPA_IO_ERR,
                           false, on_ff_io, &A);
  logf_("spawned `scr raw` pid %d on %s%s", (int)pid,
        A.tty[PAM_NUL_CHAR] ? A.tty : "?", A.pin_w ? " (size pinned)" : "");
  return 0;
oom:
  free(envp);
  free(sz);
  close(pfd[0]);
  close(pfd[1]);
  return -ENOMEM;
}

static void stream_destroy(void) {
  if (A.stream) {
    spa_hook_remove(&A.stream_listener);
    pw_stream_destroy(A.stream);
    A.stream = NULL;
  }
  A.have_format = A.node_ready = A.streaming = A.stream_err = false;
  A.node_id = SPA_ID_INVALID;
}

static void timers_set(bool on) {
  struct timespec v = {0, on ? TIMER_IMMEDIATE_NS : 0};
  struct timespec fi = {0, on ? NS_PER_SEC / A.fps : 0};
  struct timespec si = {0, on ? SUP_INTERVAL_NS : 0};
  pw_loop_update_timer(A.loop, A.frame_timer, &v, &fi, false);
  pw_loop_update_timer(A.loop, A.sup_timer, &v, &si, false);
}

static void capture_stop(void) {
  timers_set(false);
  ff_kill();
  stream_destroy();
  A.fr_valid = false;
  A.pin_w = A.pin_h = 0;
  A.quick_fails = 0;
  A.respawn = false;
  A.ff_ever_framed = false;
}

static void session_close(bool notify) {
  if (!A.session_path)
    return;
  logf_("session %s closed", A.session_path);
  if (A.start_req) {
    respond_error(A.start_req, PORTAL_RESP_CANCELLED);
    free(A.start_req);
    A.start_req = NULL;
  }
  capture_stop();
  if (notify)
    emit_session_closed(A.session_path);
  free(A.session_path);
  free(A.session_sender);
  A.session_path = A.session_sender = NULL;
  A.selected = false;
}

// Start() failed or timed out, answer with "other error", drop the session
static void start_fail(const char *why) {
  logf_("Start failed: %s (see ffmpeg output above)", why);
  if (A.start_req) {
    respond_error(A.start_req, PORTAL_RESP_ERROR);
    free(A.start_req);
    A.start_req = NULL;
  }
  capture_stop();
}

static void start_finish_if_ready(void) {
  if (!A.start_req || !A.node_ready || !A.fr_valid)
    return;
  logf_("stream ready: node %u, %ux%u @ %d fps", A.node_id, A.fr_w, A.fr_h,
        A.fps);
  respond_streams(A.start_req, A.node_id, A.fr_w, A.fr_h);
  free(A.start_req);
  A.start_req = NULL;
}

static void on_stream_state(void *data, enum pw_stream_state old,
                            enum pw_stream_state state, const char *err) {
  (void)data;
  (void)old;
  logf_("pw stream: %s%s%s", pw_stream_state_as_string(state), err ? " - " : "",
        err ? err : "");
  switch (state) {
  case PW_STREAM_STATE_ERROR:
    A.stream_err = true; // handled by the supervisor; cant destroy from here
    break;
  case PW_STREAM_STATE_PAUSED:
    A.streaming = false;
    if (!A.node_ready) {
      uint32_t id = pw_stream_get_node_id(A.stream);
      if (id != SPA_ID_INVALID) {
        A.node_id = id;
        A.node_ready = true;
        start_finish_if_ready();
      }
    }
    break;
  case PW_STREAM_STATE_STREAMING:
    A.streaming = true;
    break;
  default:
    break;
  }
}

static void on_stream_param_changed(void *data, uint32_t id,
                                    const struct spa_pod *param) {
  (void)data;
  if (!param || id != SPA_PARAM_Format)
    return;
  if (spa_format_video_raw_parse(param, &A.vinfo) < 0)
    return;
  A.have_format = true;
  logf_("negotiated %s %ux%u",
        spa_debug_type_find_short_name(spa_type_video_format, A.vinfo.format),
        A.vinfo.size.width, A.vinfo.size.height);

  uint32_t stride = A.vinfo.size.width * RGBA_CHANNELS;
  uint32_t size = stride * A.vinfo.size.height;
  uint8_t buf[PARAM_BUF_LEN];
  struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
  const struct spa_pod *params[PW_PARAM_COUNT];
  params[PW_DATA_PLANE_IDX] = spa_pod_builder_add_object(
      &b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
      SPA_PARAM_BUFFERS_buffers,
      SPA_POD_CHOICE_RANGE_Int(PW_BUFS_DEF, PW_BUFS_MIN, PW_BUFS_MAX),
      SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(PW_BLOCKS), SPA_PARAM_BUFFERS_size,
      SPA_POD_Int(size), SPA_PARAM_BUFFERS_stride, SPA_POD_Int(stride),
      SPA_PARAM_BUFFERS_dataType,
      SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)));
  pw_stream_update_params(A.stream, params, PW_PARAM_COUNT);
}

static void on_stream_process(void *data) {
  (void)data;
  struct pw_buffer *pb = pw_stream_dequeue_buffer(A.stream);
  if (!pb)
    return;
  struct spa_buffer *sb = pb->buffer;
  struct spa_data *d = &sb->datas[PW_DATA_PLANE_IDX];
  uint32_t stride = A.vinfo.size.width * RGBA_CHANNELS;
  uint32_t size = stride * A.vinfo.size.height;

  if (d->data && d->chunk && A.fr_valid && A.fr_w == A.vinfo.size.width &&
      A.fr_h == A.vinfo.size.height && d->maxsize >= size) {
    memcpy(d->data, A.fr_data, size);
    d->chunk->offset = 0;
    d->chunk->stride = (int32_t)stride;
    d->chunk->size = size;
    d->chunk->flags = SPA_CHUNK_FLAG_NONE;
  } else if (d->chunk) {
    d->chunk->offset = 0;
    d->chunk->size = 0;
    d->chunk->flags = SPA_CHUNK_FLAG_CORRUPTED;
  }
  pw_stream_queue_buffer(A.stream, pb);
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_stream_state,
    .param_changed = on_stream_param_changed,
    .process = on_stream_process,
};

static void on_core_error(void *data, uint32_t id, int seq, int res,
                          const char *message) {
  (void)data;
  (void)seq;
  logf_("pipewire core error id=%u: %s (%s)", id, message, spa_strerror(res));
  if (id == PW_ID_CORE && res == -EPIPE)
    pw_main_loop_quit(
        A.ml); // PipeWire went away, we get re-activated on next use
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .error = on_core_error,
};

static int ensure_core(void) {
  if (A.core)
    return 0;
  A.core = pw_context_connect(A.ctx, NULL, 0);
  if (!A.core)
    return -errno ? -errno : -ECONNREFUSED;
  pw_core_add_listener(A.core, &A.core_listener, &core_events, &A);
  return 0;
}

static int stream_create(uint32_t w, uint32_t h) {
  int r = ensure_core();
  if (r < 0)
    return r;

  struct pw_properties *props = pw_properties_new(
      PW_KEY_NODE_NAME, "scr-portal", PW_KEY_NODE_DESCRIPTION,
      "Console screen (scr-portal)", PW_KEY_MEDIA_CLASS, "Video/Source",
      PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
      PW_KEY_MEDIA_ROLE, "Screen", NULL);
  A.stream = pw_stream_new(A.core, "scr-portal", props);
  if (!A.stream)
    return -errno ? -errno : -ENOMEM;
  pw_stream_add_listener(A.stream, &A.stream_listener, &stream_events, &A);

  uint8_t buf[FORMAT_BUF_LEN];
  struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
  const struct spa_pod *params[PW_PARAM_COUNT];
  params[PW_DATA_PLANE_IDX] = spa_pod_builder_add_object(
      &b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat, SPA_FORMAT_mediaType,
      SPA_POD_Id(SPA_MEDIA_TYPE_video), SPA_FORMAT_mediaSubtype,
      SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw), SPA_FORMAT_VIDEO_format,
      SPA_POD_CHOICE_ENUM_Id(PW_ENUM_FMT_COUNT, SPA_VIDEO_FORMAT_RGBA,
                             SPA_VIDEO_FORMAT_RGBA, SPA_VIDEO_FORMAT_RGBx),
      SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(w, h)),
      SPA_FORMAT_VIDEO_framerate,
      SPA_POD_CHOICE_RANGE_Fraction(
          &SPA_FRACTION((uint32_t)A.fps, PW_FRAC_DENOM),
          &SPA_FRACTION(0, PW_FRAC_DENOM),
          &SPA_FRACTION(MAX_FRAMERATE_NUM, PW_FRAC_DENOM)));

  r = pw_stream_connect(A.stream, PW_DIRECTION_OUTPUT, PW_ID_ANY,
                        PW_STREAM_FLAG_DRIVER | PW_STREAM_FLAG_MAP_BUFFERS,
                        params, PW_PARAM_COUNT);
  if (r < 0) {
    stream_destroy();
    return r;
  }
  return 0;
}

static void frame_store(uint32_t w, uint32_t h, const uint8_t *px) {
  size_t n = (size_t)w * h * RGBA_CHANNELS;
  if (n > A.fr_cap) {
    uint8_t *nb = realloc(A.fr_data, n);
    if (!nb)
      return;
    A.fr_data = nb;
    A.fr_cap = n;
  }
  memcpy(A.fr_data, px, n);
  A.fr_w = w;
  A.fr_h = h;
  A.fr_valid = true;
}

static void on_frame(uint32_t w, uint32_t h, const uint8_t *px) {
  if (A.pin_w && (w != A.pin_w || h != A.pin_h))
    return; // size changed under us, the restart will re-pin
  frame_store(w, h, px);
  A.ff_ever_framed = true;
  A.quick_fails = 0;

  if (!A.pin_w) {
    A.pin_w = w;
    A.pin_h = h;
  }
  if (!A.stream && A.session_path && A.start_req) {
    int r = stream_create(w, h);
    if (r < 0)
      start_fail(spa_strerror(r));
  }
}

static void on_ff_io(void *data, int fd, uint32_t mask) {
  (void)data;
  (void)mask;
  for (;;) {
    ssize_t n = pam_read_fd(&A.pam, fd);
    if (n == -EAGAIN || n == -EINTR)
      break;
    if (n <= PAM_EOF) { // EOF or error, ffmpeg is gone
      ff_drop_io();
      int st = 0;
      if (A.ff_pid > INVALID_PID) {
        waitpid(A.ff_pid, &st, 0);
        logf_("`scr raw` exited (status %d) after %llu ms",
              WIFEXITED(st) ? WEXITSTATUS(st) : -WTERMSIG(st),
              (unsigned long long)(now_ms() - A.ff_started));
      }
      A.ff_pid = INVALID_PID;
      if (!A.session_path)
        return;
      if (A.start_req && !A.ff_ever_framed) {
        start_fail("capture produced no frames (is this a console with an "
                   "active scanout, "
                   "and are you in the screencap group?)");
        return;
      }
      if (now_ms() - A.ff_started < QUICK_FAIL_WINDOW_MS)
        A.quick_fails++;
      if (A.quick_fails >= MAX_QUICK_FAILS) {
        logf_("capture keeps failing; closing session");
        session_close(true);
        return;
      }
      A.respawn = true;
      A.respawn_at = now_ms() + RESPAWN_DELAY_MS;
      return;
    }
    for (;;) {
      uint32_t w, h;
      const uint8_t *px;
      int rc = pam_next(&A.pam, &w, &h, &px);
      if (rc == PAM_NEED_MORE)
        break;
      if (rc < 0) {
        logf_("garbled frame stream, restarting capture");
        ff_kill();
        A.respawn = true;
        A.respawn_at = now_ms() + RESPAWN_DELAY_MS;
        return;
      }
      on_frame(w, h, px);
      if (!A.session_path)
        return;
    }
  }
}

static void on_frame_timer(void *data, uint64_t exp) {
  (void)data;
  (void)exp;
  if (A.stream && A.streaming && A.fr_valid)
    pw_stream_trigger_process(A.stream);
}

// Every 500ms, follow VT switches, respawn ffmpeg, enforce Start timeout
static void on_sup_timer(void *data, uint64_t exp) {
  (void)data;
  (void)exp;
  if (!A.session_path)
    return;

  if (A.stream_err) {
    A.stream_err = false;
    if (A.start_req)
      start_fail("PipeWire stream error");
    else
      session_close(true);
    return;
  }

  if (A.start_req && now_ms() > A.start_deadline) {
    start_fail("timed out waiting for first frame / PipeWire node");
    return;
  }

  if (A.ff_pid > INVALID_PID) {
    char tty[SMALL_BUF_LEN];
    read_tty(tty, sizeof tty);
    if (strcmp(tty, A.tty) != 0) {
      logf_("VT %s -> %s, restarting capture", A.tty, tty);
      ff_kill(); // new scanout buffer/modifiers -> new ffmpeg
      A.respawn = true;
      A.respawn_at = now_ms();
    }
  }

  if (A.respawn && A.ff_pid == INVALID_PID && now_ms() >= A.respawn_at) {
    A.respawn = false;
    int r = ff_spawn();
    if (r < 0) {
      logf_("respawn failed: %s", spa_strerror(r));
      session_close(true);
    }
  }
}

static int m_create_session(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  char *htok = NULL, *stok = NULL;
  int r = parse_options(m, &htok, &stok);
  if (r < 0) {
    free(htok);
    free(stok);
    return r;
  }
  char *req = make_path(REQ_PREFIX, m, htok);
  char *ses = make_path(SES_PREFIX, m, stok);
  free(htok);
  free(stok);
  if (!req || !ses) {
    free(req);
    free(ses);
    return -ENOMEM;
  }

  if (A.session_path)
    session_close(true); // only one at a time, the old owner lost interest
  A.session_path = ses;
  A.session_sender = strdup(sd_bus_message_get_sender(m));
  A.selected = false;
  logf_("CreateSession from %s -> %s", A.session_sender, ses);

  r = sd_bus_reply_method_return(m, "o", req);
  if (r < 0) {
    free(req);
    return r;
  }
  respond_session(req, ses);
  free(req);
  (void)err;
  return BUS_RET_HANDLED;
}

static bool session_ok(const char *path) {
  return A.session_path && path && !strcmp(path, A.session_path);
}

static int m_select_sources(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  const char *ses;
  char *htok = NULL;
  int r = sd_bus_message_read(m, "o", &ses);
  if (r >= 0)
    r = parse_options(m, &htok, NULL);
  if (r < 0) {
    free(htok);
    return r;
  }
  if (!session_ok(ses)) {
    free(htok);
    return sd_bus_error_set(err, "org.freedesktop.portal.Error.NotFound",
                            "Invalid session");
  }
  char *req = make_path(REQ_PREFIX, m, htok);
  free(htok);
  if (!req)
    return -ENOMEM;
	// Always capture active scanout
	// Requested types/cursor/persist opts are accepted and ignored
  A.selected = true;
  r = sd_bus_reply_method_return(m, "o", req);
  if (r >= 0)
    respond_empty(req);
  free(req);
  return r < 0 ? r : BUS_RET_HANDLED;
}

static int m_start(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  const char *ses, *parent;
  char *htok = NULL;
  int r = sd_bus_message_read(m, "os", &ses, &parent);
  if (r >= 0)
    r = parse_options(m, &htok, NULL);
  if (r < 0) {
    free(htok);
    return r;
  }
  if (!session_ok(ses)) {
    free(htok);
    return sd_bus_error_set(err, "org.freedesktop.portal.Error.NotFound",
                            "Invalid session");
  }
  char *req = make_path(REQ_PREFIX, m, htok);
  free(htok);
  if (!req)
    return -ENOMEM;

  r = sd_bus_reply_method_return(m, "o", req);
  if (r < 0) {
    free(req);
    return r;
  }

  if (A.start_req || A.ff_pid > INVALID_PID || A.stream) {
    respond_error(req, PORTAL_RESP_ERROR); // already started
    free(req);
    return BUS_RET_HANDLED;
  }
  A.start_req = req; // answered later, from the first frame
  A.start_deadline = now_ms() + START_TIMEOUT_MS;
  A.pin_w = A.pin_h = 0;
  A.fr_valid = false;
  A.ff_ever_framed = false;
  A.quick_fails = 0;

  r = ff_spawn();
  if (r < 0) {
    start_fail(spa_strerror(r));
    return BUS_RET_HANDLED;
  }
  timers_set(true);
  return BUS_RET_HANDLED;
}

static int pw_remote_fd(void) {
  const char *dir = getenv("PIPEWIRE_RUNTIME_DIR");
  if (!dir)
    dir = getenv("XDG_RUNTIME_DIR");
  const char *name = getenv("PIPEWIRE_REMOTE");
  if (!name || !*name)
    name = "pipewire-0";

  struct sockaddr_un sa = {.sun_family = AF_UNIX};
  if (name[0] == '/')
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", name);
  else if (dir)
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s/%s", dir, name);
  else
    return -ENOENT;

  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0)
    return -errno;
  if (connect(fd, (struct sockaddr *)&sa, sizeof sa) < 0) {
    int e = errno;
    close(fd);
    return -e;
  }
  return fd;
}

static int m_open_remote(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  const char *ses;
  int r = sd_bus_message_read(m, "o", &ses);
  if (r < 0)
    return r;
  if (!session_ok(ses))
    return sd_bus_error_set(err, "org.freedesktop.portal.Error.NotFound",
                            "Invalid session");
  int fd = pw_remote_fd();
  if (fd < 0)
    return sd_bus_error_set_errnof(err, -fd, "cannot connect to PipeWire: %m");

  sd_bus_message *reply = NULL;
  r = sd_bus_message_new_method_return(m, &reply);
  if (r >= 0)
    r = sd_bus_message_append(reply, "h", fd); // sd-bus dups it
  close(fd);
  if (r >= 0)
    r = sd_bus_send(A.bus, reply, NULL);
  sd_bus_message_unref(reply);
  return r < 0 ? r : BUS_RET_HANDLED;
}

static int m_noop(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  (void)err;
  return sd_bus_reply_method_return(m, NULL) < 0 ? -EIO : BUS_RET_HANDLED;
}

static int m_session_close(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  (void)err;
  const char *path = sd_bus_message_get_path(m);
  int r = sd_bus_reply_method_return(m, NULL);
  if (session_ok(path))
    session_close(true);
  return r < 0 ? r : BUS_RET_HANDLED;
}

static int prop_screencast(sd_bus *b, const char *p, const char *i,
                           const char *prop, sd_bus_message *reply, void *ud,
                           sd_bus_error *e) {
  (void)b;
  (void)p;
  (void)i;
  (void)ud;
  (void)e;
  uint32_t v = 0;
  if (!strcmp(prop, "AvailableSourceTypes"))
    v = PORTAL_SOURCE_MONITOR; // monitor only
  else if (!strcmp(prop, "AvailableCursorModes"))
    v = PORTAL_CURSOR_HIDDEN |
        PORTAL_CURSOR_EMBEDDED; // Hidden|embedded we dont draw cursor if it exists
  else if (!strcmp(prop, "version"))
    v = SCREENCAST_IFACE_VERSION;
  return sd_bus_message_append(reply, "u", v);
}

static int prop_session_version(sd_bus *b, const char *p, const char *i,
                                const char *prop, sd_bus_message *reply,
                                void *ud, sd_bus_error *e) {
  (void)b;
  (void)p;
  (void)i;
  (void)prop;
  (void)ud;
  (void)e;
  return sd_bus_message_append(reply, "u", SESSION_IFACE_VERSION);
}

static const sd_bus_vtable screencast_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("CreateSession", "a{sv}", "o", m_create_session, 0),
    SD_BUS_METHOD("SelectSources", "oa{sv}", "o", m_select_sources, 0),
    SD_BUS_METHOD("Start", "osa{sv}", "o", m_start, 0),
    SD_BUS_METHOD("OpenPipeWireRemote", "oa{sv}", "h", m_open_remote, 0),
    SD_BUS_PROPERTY("AvailableSourceTypes", "u", prop_screencast, 0,
                    SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("AvailableCursorModes", "u", prop_screencast, 0,
                    SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("version", "u", prop_screencast, 0,
                    SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END};

static const sd_bus_vtable request_vtable[] = {
    SD_BUS_VTABLE_START(0), SD_BUS_METHOD("Close", "", "", m_noop, 0),
    SD_BUS_SIGNAL("Response", "ua{sv}", 0), SD_BUS_VTABLE_END};

static const sd_bus_vtable session_vtable[] = {
    SD_BUS_VTABLE_START(0), SD_BUS_METHOD("Close", "", "", m_session_close, 0),
    SD_BUS_SIGNAL("Closed", "a{sv}", 0),
    SD_BUS_PROPERTY("version", "u", prop_session_version, 0,
                    SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_VTABLE_END};

static int find_any(sd_bus *bus, const char *path, const char *iface, void *ud,
                    void **found, sd_bus_error *e) {
  (void)bus;
  (void)path;
  (void)iface;
  (void)e;
  *found = ud;
  return BUS_RET_HANDLED;
}

// Client vanished without calling Close (crash, kill), clean up
static int on_owner_changed(sd_bus_message *m, void *ud, sd_bus_error *err) {
  (void)ud;
  (void)err;
  const char *name, *oldo, *newo;
  if (sd_bus_message_read(m, "sss", &name, &oldo, &newo) < 0)
    return BUS_RET_UNHANDLED;
  if (A.session_sender && *newo == PAM_NUL_CHAR &&
      !strcmp(oldo, A.session_sender)) {
    logf_("client %s disappeared", oldo);
    session_close(false);
  }
  return BUS_RET_UNHANDLED;
}

static void on_bus_io(void *data, int fd, uint32_t mask) {
  (void)data;
  (void)fd;
  (void)mask;
  int r;
  do {
    r = sd_bus_process(A.bus, NULL);
  } while (r > ENTER_CONTAINER_DONE);
  if (r < 0) {
    logf_("bus connection lost (%s); exiting", spa_strerror(r));
    pw_main_loop_quit(A.ml);
  }
}

static void on_signal(void *data, int sig) {
  (void)data;
  logf_("signal %d, exiting", sig);
  pw_main_loop_quit(A.ml);
}

static int bus_connect(void) {
  /* An activated service is told which bus started it. Do NOT use
   * sd_bus_open_user(): the login environment may still carry the address of
   * the real session bus. */
	// Activated service is told which bus started it
	// sd_bus_open_user()'s login env may still have addr of actual session bus - NEVER use
  const char *addr = getenv("DBUS_STARTER_ADDRESS");
  if (!addr || !*addr)
    addr = getenv("DBUS_SESSION_BUS_ADDRESS");
  if (!addr || !*addr)
    return -ENOENT;

  int r = sd_bus_new(&A.bus);
  if (r < 0)
    return r;
  sd_bus_set_description(A.bus, "scr-portal");
  if ((r = sd_bus_set_address(A.bus, addr)) < 0 ||
      (r = sd_bus_set_bus_client(A.bus, BUS_CLIENT_ENABLED)) < 0 ||
      (r = sd_bus_start(A.bus)) < 0)
    return r;
  logf_("connected to bus %s", addr);
  return 0;
}

int main(int argc, char **argv) {
  signal(SIGPIPE, SIG_IGN);
  pw_init(&argc, &argv);

  const char *f = getenv("SCR_FPS");
  A.fps = f ? atoi(f) : DEFAULT_FPS;
  if (A.fps < MIN_FPS || A.fps > MAX_FPS)
    A.fps = DEFAULT_FPS;
  A.ff_fd = INVALID_FD;
  A.node_id = SPA_ID_INVALID;

  A.ml = pw_main_loop_new(NULL);
  A.loop = pw_main_loop_get_loop(A.ml);
  A.ctx = pw_context_new(A.loop, NULL, 0);
  if (!A.ml || !A.ctx) {
    logf_("cannot create pipewire loop/context");
    return EXIT_ERR;
  }

  int r = bus_connect();
  if (r < 0) {
    logf_("bus connect failed: %s", spa_strerror(r));
    return EXIT_ERR;
  }

  r = sd_bus_add_object_vtable(A.bus, NULL, PORTAL_PATH,
                               "org.freedesktop.portal.ScreenCast",
                               screencast_vtable, NULL);
  if (r < 0) {
    logf_("vtable registration failed: %s", spa_strerror(r));
    return EXIT_ERR;
  }
  sd_bus_add_fallback_vtable(A.bus, NULL, REQ_PREFIX,
                             "org.freedesktop.portal.Request", request_vtable,
                             find_any, NULL);
  sd_bus_add_fallback_vtable(A.bus, NULL, SES_PREFIX,
                             "org.freedesktop.portal.Session", session_vtable,
                             find_any, NULL);
  sd_bus_match_signal(A.bus, &A.name_slot, "org.freedesktop.DBus",
                      "/org/freedesktop/DBus", "org.freedesktop.DBus",
                      "NameOwnerChanged", on_owner_changed, NULL);

  r = sd_bus_request_name(A.bus, PORTAL_NAME, 0);
  if (r < 0) {
    logf_("cannot own %s: %s", PORTAL_NAME, spa_strerror(r));
    return EXIT_ERR;
  }

  A.bus_io =
      pw_loop_add_io(A.loop, sd_bus_get_fd(A.bus),
                     SPA_IO_IN | SPA_IO_HUP | SPA_IO_ERR, false, on_bus_io, &A);
  A.frame_timer = pw_loop_add_timer(A.loop, on_frame_timer, &A);
  A.sup_timer = pw_loop_add_timer(A.loop, on_sup_timer, &A);
  A.sig_term = pw_loop_add_signal(A.loop, SIGTERM, on_signal, &A);
  A.sig_int = pw_loop_add_signal(A.loop, SIGINT, on_signal, &A);
  on_bus_io(&A, INVALID_FD,
            0); // anything that arrived before we were listening

  logf_("ready (fps %d, capture via %s)", A.fps, SCR_BIN);
  pw_main_loop_run(A.ml);

  // teardown
  session_close(false);
  if (A.core) {
    spa_hook_remove(&A.core_listener);
    pw_core_disconnect(A.core);
  }
  pw_context_destroy(A.ctx);
  pw_main_loop_destroy(A.ml);
  sd_bus_flush_close_unref(A.bus);
  pw_deinit();
  pam_free(&A.pam);
  free(A.fr_data);
  return EXIT_OK;
}
