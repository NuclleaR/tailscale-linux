#include "log_capture.h"

#include <errno.h>
#include <fcntl.h>
#include <glib-unix.h>
#include <glib.h>
#include <glib/gstdio.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

namespace {

// Today and the days before it whose logs are kept.
constexpr int kKeepDays = 3;

struct Capture {
  int input;     // The read end of the pipe stdout and stderr now go to.
  int terminal;  // The original stderr, or -1.
  gchar* dir;
  gchar* day;  // "YYYY-MM-DD" of the open file.
  int file;    // -1 when none is open.
};

void write_all(int fd, const char* data, size_t length) {
  while (length > 0) {
    ssize_t written = write(fd, data, length);
    if (written < 0) {
      if (errno == EINTR) continue;
      return;
    }
    data += written;
    length -= written;
  }
}

// A log file name: "YYYY-MM-DD.log".
bool is_log_name(const char* name) {
  return strlen(name) == 14 && name[4] == '-' && name[7] == '-' &&
         g_str_has_suffix(name, ".log");
}

// Deletes the files of days before the last kKeepDays, today included.
void prune(const Capture* capture, GDateTime* now) {
  g_autoptr(GDateTime) oldest = g_date_time_add_days(now, -(kKeepDays - 1));
  g_autofree gchar* oldest_day = g_date_time_format(oldest, "%Y-%m-%d");
  g_autoptr(GDir) dir = g_dir_open(capture->dir, 0, nullptr);
  if (dir == nullptr) return;
  const gchar* name;
  while ((name = g_dir_read_name(dir)) != nullptr) {
    if (!is_log_name(name) || strncmp(name, oldest_day, 10) >= 0) continue;
    g_autofree gchar* path = g_build_filename(capture->dir, name, nullptr);
    g_unlink(path);
  }
}

// The file for the day of `now`. A new day opens a new file.
int file_for(Capture* capture, GDateTime* now) {
  g_autofree gchar* day = g_date_time_format(now, "%Y-%m-%d");
  if (capture->file >= 0 && g_strcmp0(day, capture->day) == 0) {
    return capture->file;
  }
  if (capture->file >= 0) close(capture->file);
  g_free(capture->day);
  capture->day = g_steal_pointer(&day);
  g_autofree gchar* name = g_strconcat(capture->day, ".log", nullptr);
  g_autofree gchar* path = g_build_filename(capture->dir, name, nullptr);
  capture->file =
      open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, S_IRUSR | S_IWUSR);
  prune(capture, now);
  return capture->file;
}

// Writes one line with the time in front, in a single write, so lines from
// two running copies of the app do not mix.
void write_line(Capture* capture, const char* line, size_t length) {
  g_autoptr(GDateTime) now = g_date_time_new_now_local();
  int file = file_for(capture, now);
  if (file < 0) return;
  // "HH:MM:SS.ffffff": keep the milliseconds.
  g_autofree gchar* time = g_date_time_format(now, "%H:%M:%S.%f");
  time[12] = '\0';
  g_autofree gchar* entry = g_strdup_printf("%s %.*s\n", time,
                                            static_cast<int>(length), line);
  write_all(file, entry, strlen(entry));
}

gpointer read_loop(gpointer data) {
  Capture* capture = static_cast<Capture*>(data);
  g_autoptr(GString) pending = g_string_new(nullptr);
  char buffer[4096];
  for (;;) {
    ssize_t count = read(capture->input, buffer, sizeof buffer);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) break;
    write_all(capture->terminal, buffer, count);
    g_string_append_len(pending, buffer, count);
    gsize consumed = 0;
    const char* newline;
    while ((newline = static_cast<const char*>(
                memchr(pending->str + consumed, '\n',
                       pending->len - consumed))) != nullptr) {
      const char* line = pending->str + consumed;
      write_line(capture, line, newline - line);
      consumed = newline - pending->str + 1;
    }
    g_string_erase(pending, 0, consumed);
  }
  if (pending->len > 0) write_line(capture, pending->str, pending->len);
  return nullptr;
}

}  // namespace

void log_capture_start() {
  g_autofree gchar* dir = g_build_filename(
      g_get_user_state_dir(), "tailscale_linux", "logs", nullptr);
  if (g_mkdir_with_parents(dir, 0700) != 0) return;
  int fds[2];
  if (!g_unix_open_pipe(fds, FD_CLOEXEC, nullptr)) return;

  // A closed terminal must not kill the app when the copy is written to it.
  signal(SIGPIPE, SIG_IGN);

  Capture* capture = g_new0(Capture, 1);
  capture->input = fds[0];
  capture->terminal = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 0);
  capture->dir = g_steal_pointer(&dir);
  capture->file = -1;

  fflush(stdout);
  fflush(stderr);
  dup2(fds[1], STDOUT_FILENO);
  dup2(fds[1], STDERR_FILENO);
  close(fds[1]);
  // stdout to a pipe is fully buffered: lines would arrive late or be lost.
  setvbuf(stdout, nullptr, _IOLBF, 0);

  // Runs until the process exits; nothing joins it.
  g_thread_unref(g_thread_new("log-capture", read_loop, capture));
}
