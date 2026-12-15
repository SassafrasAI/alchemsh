/* Job-control, native pipeline, raw-input, and signal helper for alchemsh.
 *
 * Erlang ports call setsid(), so a helper started as a port cannot own the
 * terminal. In --shell mode, this process stays in the user's session, launches
 * the BEAM as a child, and serves requests over a Unix domain socket:
 *
 *   opcode 1:  run foreground shell script (shell -c script)
 *   opcode 2:  run background shell script (shell -c script)
 *   opcode 3:  adopt existing job in foreground (fg)
 *   opcode 4:  adopt existing job in background (bg)
 *   opcode 5:  get current /dev/tty struct termios (no fork)
 *   opcode 6:  put /dev/tty into raw mode (no fork)
 *   opcode 7:  restore /dev/tty struct termios (no fork)
 *   opcode 8:  run foreground command directly via execve (no /bin/sh)
 *   opcode 9:  run background command directly via execve (no /bin/sh)
 *   opcode 10: get terminal window size via TIOCGWINSZ (no fork)
 *   opcode 11: raw tty input stream + live SIGWINCH events (no fork)
 *   opcode 12: watch SIGINT while Elixir code evaluates (no fork)
 *   opcode 13: run foreground native multi-stage pipeline with fd redirects
 *   opcode 14: run background native multi-stage pipeline with fd redirects
 */
#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__)
/* _POSIX_C_SOURCE hides BSD extensions such as SIGWINCH on macOS. */
#define _DARWIN_C_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define MAX_JOBS 256
#define MAX_STAGES 32
#define MAX_REDIRS 32

struct redir_spec {
  unsigned char kind;
  char *target;
};

struct stage_spec {
  char *exec_path;
  char **argv;
  struct redir_spec redirs[MAX_REDIRS];
  int redir_count;
  char **envp;
};

struct job {
  pid_t pid; /* process group leader */
  pid_t pids[MAX_STAGES];
  int stage_status[MAX_STAGES];
  int stage_count;
  int alive_count;
  int stopped_count;
  int conn;
  int fg;
  int stopped;
};

static pid_t shell_pgrp;
static int tty_fd = -1;
static int sigchld_pipe[2] = {-1, -1};
static int sigwinch_pipe[2] = {-1, -1};
static int sigint_pipe[2] = {-1, -1};
static struct job jobs[MAX_JOBS];
static int job_count = 0;

/* Active raw tty input stream (opcode 11) */
static int tty_stream_conn = -1;
static int tty_stream_saved = 0;
static struct termios tty_stream_orig;

/* Active SIGINT watcher for Elixir eval (opcode 12) */
static int int_watch_conn = -1;

static void set_cloexec(int fd) {
  if (fd >= 0) {
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
  }
}

static int make_signal_pipe(int fds[2]) {
  if (pipe(fds) < 0) {
    return -1;
  }

  set_cloexec(fds[0]);
  set_cloexec(fds[1]);
  (void)fcntl(fds[0], F_SETFL, O_NONBLOCK);
  (void)fcntl(fds[1], F_SETFL, O_NONBLOCK);
  return 0;
}

static void drain_pipe(int fd) {
  char buf[64];
  while (read(fd, buf, sizeof buf) > 0) {
  }
}

static void on_sigchld(int sig) {
  int saved = errno;
  char byte = 1;
  (void)sig;

  if (sigchld_pipe[1] >= 0) {
    ssize_t ignored = write(sigchld_pipe[1], &byte, 1);
    (void)ignored;
  }

  errno = saved;
}

static void on_sigwinch(int sig) {
  int saved = errno;
  char byte = 1;
  (void)sig;

  if (sigwinch_pipe[1] >= 0) {
    ssize_t ignored = write(sigwinch_pipe[1], &byte, 1);
    (void)ignored;
  }

  errno = saved;
}

static void on_sigint(int sig) {
  int saved = errno;
  char byte = 1;
  (void)sig;

  if (sigint_pipe[1] >= 0) {
    ssize_t ignored = write(sigint_pipe[1], &byte, 1);
    (void)ignored;
  }

  errno = saved;
}

static void restore_tty(void) {
  if (tty_fd >= 0 && shell_pgrp > 0) {
    signal(SIGTTOU, SIG_IGN);
    (void)tcsetpgrp(tty_fd, shell_pgrp);
  }
}

static void reset_child_signals(void) {
  signal(SIGINT, SIG_DFL);
  signal(SIGQUIT, SIG_DFL);
  signal(SIGTSTP, SIG_DFL);
  signal(SIGTTIN, SIG_DFL);
  signal(SIGTTOU, SIG_DFL);
  signal(SIGPIPE, SIG_DFL);
  signal(SIGHUP, SIG_DFL);
  signal(SIGCHLD, SIG_DFL);
  signal(SIGWINCH, SIG_DFL);
}

static void session_signals(void) {
  signal(SIGINT, SIG_IGN);
  signal(SIGQUIT, SIG_IGN);
  signal(SIGTSTP, SIG_IGN);
  signal(SIGTTIN, SIG_IGN);
  signal(SIGTTOU, SIG_IGN);
  signal(SIGPIPE, SIG_IGN);
}

static void enable_sigint_watch(void) {
  struct sigaction sa;
  drain_pipe(sigint_pipe[0]);
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_sigint;
  sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  (void)sigaction(SIGINT, &sa, NULL);
}

static void disable_sigint_watch(void) {
  signal(SIGINT, SIG_IGN);
  drain_pipe(sigint_pipe[0]);
}

static int exit_from_status(int status) {
  if (WIFEXITED(status)) {
    return WEXITSTATUS(status);
  }

  if (WIFSIGNALED(status)) {
    return 128 + WTERMSIG(status);
  }

  return 1;
}

static int write_full(int fd, const void *buf, size_t n) {
  const char *p = buf;

  while (n > 0) {
    ssize_t wrote = write(fd, p, n);

    if (wrote < 0) {
      if (errno == EINTR) {
        continue;
      }

      return -1;
    }

    p += wrote;
    n -= (size_t)wrote;
  }

  return 0;
}

static int read_full(int fd, void *buf, size_t n) {
  char *p = buf;

  while (n > 0) {
    ssize_t got = read(fd, p, n);

    if (got == 0) {
      return -1;
    }

    if (got < 0) {
      if (errno == EINTR) {
        continue;
      }

      return -1;
    }

    p += got;
    n -= (size_t)got;
  }

  return 0;
}

static int write_packet(int fd, const void *buf, uint32_t len) {
  uint32_t be_len = htonl(len);

  if (write_full(fd, &be_len, 4) < 0) {
    return -1;
  }

  if (len == 0) {
    return 0;
  }

  return write_full(fd, buf, len);
}

static int write_i32_packet(int fd, int32_t value) {
  uint32_t be = htonl((uint32_t)value);
  return write_packet(fd, &be, 4);
}

static int send_resize_event(int fd) {
  struct winsize ws;
  unsigned char pkt[9];
  uint32_t rows = 24;
  uint32_t cols = 80;
  uint32_t be_rows;
  uint32_t be_cols;

  if (tty_fd >= 0 && ioctl(tty_fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
    rows = (uint32_t)ws.ws_row;
    cols = (uint32_t)ws.ws_col;
  }

  be_rows = htonl(rows);
  be_cols = htonl(cols);
  pkt[0] = 2; /* resize event */
  memcpy(pkt + 1, &be_rows, 4);
  memcpy(pkt + 5, &be_cols, 4);
  return write_packet(fd, pkt, sizeof pkt);
}

static void stop_tty_stream(int send_ack) {
  if (tty_stream_saved && tty_fd >= 0) {
    (void)tcsetattr(tty_fd, TCSANOW, &tty_stream_orig);
    tty_stream_saved = 0;
  }

  if (tty_stream_conn >= 0) {
    if (send_ack) {
      unsigned char ack = 0;
      (void)write_packet(tty_stream_conn, &ack, 1);
    }

    close(tty_stream_conn);
    tty_stream_conn = -1;
  }
}

static void stop_int_watch(void) {
  disable_sigint_watch();

  if (int_watch_conn >= 0) {
    close(int_watch_conn);
    int_watch_conn = -1;
  }
}

static int read_u8(unsigned char **cursor, unsigned char *end, unsigned char *out) {
  if (*cursor + 1 > end) {
    return -1;
  }

  *out = **cursor;
  *cursor += 1;
  return 0;
}

static int read_u32(unsigned char **cursor, unsigned char *end, uint32_t *out) {
  uint32_t be;

  if (*cursor + 4 > end) {
    return -1;
  }

  memcpy(&be, *cursor, 4);
  *cursor += 4;
  *out = ntohl(be);
  return 0;
}

static int read_string(unsigned char **cursor, unsigned char *end, char **out, uint32_t *out_len) {
  uint32_t len;

  if (read_u32(cursor, end, &len) < 0 || (size_t)(end - *cursor) < (size_t)len) {
    return -1;
  }

  *out = malloc((size_t)len + 1);

  if (*out == NULL) {
    return -1;
  }

  memcpy(*out, *cursor, len);
  (*out)[len] = '\0';
  *cursor += len;

  if (out_len != NULL) {
    *out_len = len;
  }

  return 0;
}

static void free_strv(char **v) {
  size_t i;

  if (v == NULL) {
    return;
  }

  for (i = 0; v[i] != NULL; i++) {
    free(v[i]);
  }

  free(v);
}

static void free_stage(struct stage_spec *st) {
  int i;
  free(st->exec_path);
  free_strv(st->argv);
  free_strv(st->envp);
  for (i = 0; i < st->redir_count; i++) {
    free(st->redirs[i].target);
  }
}

static int find_job_index(pid_t pgid) {
  int i;

  for (i = 0; i < job_count; i++) {
    if (jobs[i].pid == pgid) {
      return i;
    }
  }

  return -1;
}

static int find_job_by_child(pid_t child, int *out_stage) {
  int i;
  int s;

  for (i = 0; i < job_count; i++) {
    for (s = 0; s < jobs[i].stage_count; s++) {
      if (jobs[i].pids[s] == child) {
        if (out_stage != NULL) {
          *out_stage = s;
        }
        return i;
      }
    }
  }

  return -1;
}

static void remove_job_index(int idx) {
  if (idx < 0 || idx >= job_count) {
    return;
  }

  jobs[idx] = jobs[job_count - 1];
  job_count--;
}

static int add_job_pids(pid_t pgid, const pid_t *pids, int stage_count, int conn, int fg) {
  int s;

  if (job_count >= MAX_JOBS || stage_count <= 0 || stage_count > MAX_STAGES) {
    return -1;
  }

  jobs[job_count].pid = pgid;
  jobs[job_count].stage_count = stage_count;
  jobs[job_count].alive_count = stage_count;
  jobs[job_count].stopped_count = 0;
  jobs[job_count].conn = conn;
  jobs[job_count].fg = fg;
  jobs[job_count].stopped = 0;

  for (s = 0; s < stage_count; s++) {
    jobs[job_count].pids[s] = pids[s];
    jobs[job_count].stage_status[s] = 0;
  }

  job_count++;
  return 0;
}

static int add_job(pid_t pid, int conn, int fg) {
  return add_job_pids(pid, &pid, 1, conn, fg);
}

static int apply_redirs(const struct redir_spec *redirs, int count) {
  int i;

  for (i = 0; i < count; i++) {
    int fd = -1;
    unsigned char k = redirs[i].kind;
    const char *target = redirs[i].target;

    switch (k) {
      case 1: /* < */
        fd = open(target, O_RDONLY);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDIN_FILENO);
        close(fd);
        break;

      case 2: /* > */
        fd = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDOUT_FILENO);
        close(fd);
        break;

      case 3: /* >> */
        fd = open(target, O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDOUT_FILENO);
        close(fd);
        break;

      case 4: /* 2> */
        fd = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDERR_FILENO);
        close(fd);
        break;

      case 5: /* 2>> */
        fd = open(target, O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDERR_FILENO);
        close(fd);
        break;

      case 6: /* &> */
        fd = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDOUT_FILENO);
        dup2(fd, STDERR_FILENO);
        close(fd);
        break;

      case 7: /* &>> */
        fd = open(target, O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd < 0) {
          fprintf(stderr, "alchemsh: %s: %s\n", target, strerror(errno));
          return -1;
        }
        dup2(fd, STDOUT_FILENO);
        dup2(fd, STDERR_FILENO);
        close(fd);
        break;

      case 8: /* 2>&1 */
        dup2(STDOUT_FILENO, STDERR_FILENO);
        break;

      case 9: /* >&2 */
        dup2(STDERR_FILENO, STDOUT_FILENO);
        break;

      default:
        break;
    }
  }

  return 0;
}

static pid_t spawn_async(const char *exec_path, char **argv, const char *cwd, char **envp, int fg) {
  pid_t pid = fork();

  if (pid < 0) {
    perror("alchemsh: fork");
    return -1;
  }

  if (pid == 0) {
    pid_t self = getpid();

    (void)setpgid(0, 0);
    signal(SIGTTOU, SIG_IGN);

    if (fg && tty_fd >= 0) {
      (void)tcsetpgrp(tty_fd, self);
    }

    reset_child_signals();

    if (cwd != NULL && cwd[0] != '\0' && chdir(cwd) < 0) {
      fprintf(stderr, "alchemsh: %s: %s\n", cwd, strerror(errno));
      _exit(1);
    }

    if (envp != NULL) {
      execve(exec_path, argv, envp);
    } else {
      execvp(exec_path, argv);
    }

    fprintf(stderr, "alchemsh: %s: %s\n", exec_path, strerror(errno));
    _exit(127);
  }

  if (setpgid(pid, pid) < 0 && errno != EACCES && errno != ESRCH) {
    /* Child may have already called setpgid. */
  }

  if (fg && tty_fd >= 0) {
    signal(SIGTTOU, SIG_IGN);
    (void)tcsetpgrp(tty_fd, pid);
  }

  return pid;
}

static int spawn_pipeline(const struct stage_spec *stages, int count, const char *cwd, int fg,
                          pid_t *out_pgid, pid_t *out_pids) {
  int pipes[MAX_STAGES][2];
  int i;
  pid_t pgid = 0;

  for (i = 0; i < count - 1; i++) {
    if (pipe(pipes[i]) < 0) {
      int j;
      perror("alchemsh: pipe");
      for (j = 0; j < i; j++) {
        close(pipes[j][0]);
        close(pipes[j][1]);
      }
      return -1;
    }
    set_cloexec(pipes[i][0]);
    set_cloexec(pipes[i][1]);
  }

  for (i = 0; i < count; i++) {
    pid_t pid = fork();

    if (pid < 0) {
      int j;
      perror("alchemsh: fork");
      for (j = i; j < count - 1; j++) {
        close(pipes[j][0]);
        close(pipes[j][1]);
      }
      if (i > 0) {
        close(pipes[i - 1][0]);
      }
      return -1;
    }

    if (pid == 0) {
      pid_t target_pgid = (pgid == 0) ? getpid() : pgid;
      int j;

      (void)setpgid(0, target_pgid);
      signal(SIGTTOU, SIG_IGN);

      if (fg && tty_fd >= 0) {
        (void)tcsetpgrp(tty_fd, target_pgid);
      }

      if (i > 0) {
        dup2(pipes[i - 1][0], STDIN_FILENO);
      }

      if (i < count - 1) {
        dup2(pipes[i][1], STDOUT_FILENO);
      }

      for (j = 0; j < count - 1; j++) {
        close(pipes[j][0]);
        close(pipes[j][1]);
      }

      reset_child_signals();

      if (cwd != NULL && cwd[0] != '\0' && chdir(cwd) < 0) {
        fprintf(stderr, "alchemsh: %s: %s\n", cwd, strerror(errno));
        _exit(1);
      }

      if (apply_redirs(stages[i].redirs, stages[i].redir_count) < 0) {
        _exit(1);
      }

      if (stages[i].envp != NULL) {
        execve(stages[i].exec_path, stages[i].argv, stages[i].envp);
      } else {
        execvp(stages[i].exec_path, stages[i].argv);
      }

      fprintf(stderr, "alchemsh: %s: %s\n", stages[i].exec_path, strerror(errno));
      _exit(127);
    }

    if (i == 0) {
      pgid = pid;
    }

    out_pids[i] = pid;

    if (setpgid(pid, pgid) < 0 && errno != EACCES && errno != ESRCH) {
      /* Child may have already called setpgid. */
    }

    if (fg && tty_fd >= 0 && i == 0) {
      signal(SIGTTOU, SIG_IGN);
      (void)tcsetpgrp(tty_fd, pgid);
    }

    if (i > 0) {
      close(pipes[i - 1][0]);
    }
    if (i < count - 1) {
      close(pipes[i][1]);
    }
  }

  *out_pgid = pgid;
  return 0;
}

static void apply_raw_modes(struct termios *modes) {
  modes->c_iflag &= ~(tcflag_t)(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
  modes->c_oflag |= (tcflag_t)(OPOST | ONLCR);
  modes->c_lflag &= ~(tcflag_t)(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
  modes->c_cflag |= (tcflag_t)CS8;
  modes->c_cc[VMIN] = 1;
  modes->c_cc[VTIME] = 0;
}

static void handle_termios(int conn, unsigned char opcode, const char *payload, uint32_t payload_len) {
  struct termios modes;

  if (tty_fd < 0 || tcgetattr(tty_fd, &modes) < 0) {
    (void)write_i32_packet(conn, 1);
    close(conn);
    return;
  }

  if (opcode == 5) {
    (void)write_packet(conn, &modes, (uint32_t)sizeof modes);
  } else if (opcode == 6) {
    apply_raw_modes(&modes);

    if (tcsetattr(tty_fd, TCSANOW, &modes) < 0) {
      (void)write_i32_packet(conn, 1);
    } else {
      (void)write_i32_packet(conn, 0);
    }
  } else if (opcode == 7 && payload_len == sizeof modes) {
    memcpy(&modes, payload, sizeof modes);

    if (tcsetattr(tty_fd, TCSANOW, &modes) < 0) {
      (void)write_i32_packet(conn, 1);
    } else {
      (void)write_i32_packet(conn, 0);
    }
  } else {
    (void)write_i32_packet(conn, 1);
  }

  close(conn);
}

static void handle_winsize(int conn) {
  struct winsize ws;
  uint32_t reply[2];

  if (tty_fd >= 0 && ioctl(tty_fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
    reply[0] = htonl((uint32_t)ws.ws_row);
    reply[1] = htonl((uint32_t)ws.ws_col);
  } else {
    reply[0] = htonl(24);
    reply[1] = htonl(80);
  }

  (void)write_packet(conn, reply, (uint32_t)sizeof reply);
  close(conn);
}

static void handle_tty_stream(int conn) {
  struct termios raw;

  if (tty_stream_conn >= 0) {
    stop_tty_stream(0);
  }

  if (tty_fd < 0 || tcgetattr(tty_fd, &tty_stream_orig) < 0) {
    unsigned char err = 255;
    (void)write_packet(conn, &err, 1);
    close(conn);
    return;
  }

  raw = tty_stream_orig;
  apply_raw_modes(&raw);

  if (tcsetattr(tty_fd, TCSANOW, &raw) < 0) {
    unsigned char err = 255;
    (void)write_packet(conn, &err, 1);
    close(conn);
    return;
  }

  tty_stream_saved = 1;
  tty_stream_conn = conn;
  drain_pipe(sigwinch_pipe[0]);

  if (send_resize_event(conn) < 0) {
    stop_tty_stream(0);
  }
}

static void handle_watch_interrupt(int conn) {
  if (int_watch_conn >= 0) {
    stop_int_watch();
  }

  int_watch_conn = conn;
  enable_sigint_watch();

  if (write_i32_packet(conn, 0) < 0) {
    stop_int_watch();
  }
}

static int parse_env(unsigned char **cursor, unsigned char *end, char ***out_envp) {
  uint32_t env_count;
  uint32_t i;
  char **envp;

  if (read_u32(cursor, end, &env_count) < 0) {
    return -1;
  }

  envp = calloc((size_t)env_count + 1, sizeof(char *));

  if (envp == NULL) {
    return -1;
  }

  for (i = 0; i < env_count; i++) {
    char *key = NULL;
    char *value = NULL;
    size_t key_len;
    size_t value_len;

    if (read_string(cursor, end, &key, NULL) < 0 || read_string(cursor, end, &value, NULL) < 0) {
      free(key);
      free(value);
      free_strv(envp);
      return -1;
    }

    key_len = strlen(key);
    value_len = strlen(value);
    envp[i] = malloc(key_len + value_len + 2);

    if (envp[i] == NULL) {
      free(key);
      free(value);
      free_strv(envp);
      return -1;
    }

    memcpy(envp[i], key, key_len);
    envp[i][key_len] = '=';
    memcpy(envp[i] + key_len + 1, value, value_len + 1);
    free(key);
    free(value);
  }

  *out_envp = envp;
  return 0;
}

static void handle_native_pipeline(int conn, int fg, unsigned char **cursor, unsigned char *end) {
  char *cwd = NULL;
  uint32_t stage_count = 0;
  struct stage_spec stages[MAX_STAGES];
  uint32_t s;
  pid_t pgid = 0;
  pid_t pids[MAX_STAGES];

  memset(stages, 0, sizeof stages);

  if (read_string(cursor, end, &cwd, NULL) < 0 ||
      read_u32(cursor, end, &stage_count) < 0 ||
      stage_count == 0 || stage_count > MAX_STAGES) {
    goto fail;
  }

  for (s = 0; s < stage_count; s++) {
    uint32_t argc_val = 0;
    uint32_t redir_count = 0;
    uint32_t i;

    if (read_string(cursor, end, &stages[s].exec_path, NULL) < 0 ||
        read_u32(cursor, end, &argc_val) < 0 || argc_val == 0 || argc_val > 65536) {
      goto fail;
    }

    stages[s].argv = calloc((size_t)argc_val + 1, sizeof(char *));
    if (stages[s].argv == NULL) {
      goto fail;
    }

    for (i = 0; i < argc_val; i++) {
      if (read_string(cursor, end, &stages[s].argv[i], NULL) < 0) {
        goto fail;
      }
    }

    if (read_u32(cursor, end, &redir_count) < 0 || redir_count > MAX_REDIRS) {
      goto fail;
    }

    stages[s].redir_count = (int)redir_count;

    for (i = 0; i < redir_count; i++) {
      if (read_u8(cursor, end, &stages[s].redirs[i].kind) < 0 ||
          read_string(cursor, end, &stages[s].redirs[i].target, NULL) < 0) {
        goto fail;
      }
    }

    if (parse_env(cursor, end, &stages[s].envp) < 0) {
      goto fail;
    }
  }

  if (spawn_pipeline(stages, (int)stage_count, cwd, fg, &pgid, pids) < 0) {
    (void)write_i32_packet(conn, -1);
    close(conn);
  } else if (add_job_pids(pgid, pids, (int)stage_count, conn, fg) < 0 ||
             write_i32_packet(conn, (int32_t)pgid) < 0) {
    close(conn);
  }

  goto cleanup;

fail:
  close(conn);

cleanup:
  for (s = 0; s < stage_count && s < MAX_STAGES; s++) {
    free_stage(&stages[s]);
  }
  free(cwd);
}

static void handle_connection(int conn) {
  struct timeval tv;
  uint32_t be_len;
  uint32_t len;
  unsigned char *body = NULL;
  unsigned char *cursor;
  unsigned char *end;
  unsigned char opcode;
  int32_t adopt_pid = 0;
  char *cwd = NULL;
  char *shell = NULL;
  char *script = NULL;
  uint32_t script_len = 0;
  char **envp = NULL;
  char **argv = NULL;

  set_cloexec(conn);
  tv.tv_sec = 2;
  tv.tv_usec = 0;
  (void)setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

  if (read_full(conn, &be_len, 4) < 0) {
    close(conn);
    return;
  }

  len = ntohl(be_len);

  if (len < 1 || len > 8 * 1024 * 1024) {
    close(conn);
    return;
  }

  body = malloc(len);

  if (body == NULL || read_full(conn, body, len) < 0) {
    free(body);
    close(conn);
    return;
  }

  cursor = body;
  end = body + len;
  opcode = *cursor++;

  if (opcode == 10) {
    free(body);
    handle_winsize(conn);
    return;
  }

  if (opcode == 11) {
    free(body);
    handle_tty_stream(conn);
    return;
  }

  if (opcode == 12) {
    free(body);
    handle_watch_interrupt(conn);
    return;
  }

  if (opcode == 13 || opcode == 14) {
    handle_native_pipeline(conn, opcode == 13, &cursor, end);
    free(body);
    return;
  }

  if (read_u32(&cursor, end, (uint32_t *)&adopt_pid) < 0 ||
      read_string(&cursor, end, &cwd, NULL) < 0 ||
      read_string(&cursor, end, &shell, NULL) < 0 ||
      read_string(&cursor, end, &script, &script_len) < 0) {
    goto fail;
  }

  if (opcode >= 5 && opcode <= 7) {
    handle_termios(conn, opcode, script, script_len);
    goto done_no_close;
  }

  if (opcode == 3 || opcode == 4) {
    int idx = find_job_index((pid_t)adopt_pid);
    int fg = (opcode == 3);

    if (idx < 0) {
      (void)write_i32_packet(conn, -1);
      close(conn);
      goto done_no_close;
    }

    if (jobs[idx].conn >= 0) {
      close(jobs[idx].conn);
    }

    jobs[idx].conn = conn;
    jobs[idx].fg = fg;

    if (fg && tty_fd >= 0) {
      signal(SIGTTOU, SIG_IGN);
      (void)tcsetpgrp(tty_fd, jobs[idx].pid);
    }

    if (jobs[idx].stopped) {
      jobs[idx].stopped = 0;
      jobs[idx].stopped_count = 0;
      if (kill(-jobs[idx].pid, SIGCONT) < 0 && errno != ESRCH) {
        (void)kill(jobs[idx].pid, SIGCONT);
      }
    }

    if (write_i32_packet(conn, adopt_pid) < 0) {
      close(conn);
      jobs[idx].conn = -1;
    }

    goto done_no_close;
  }

  if (opcode == 1 || opcode == 2) {
    char *sh_argv[4];
    int fg = (opcode == 1);
    pid_t pid;

    if (parse_env(&cursor, end, &envp) < 0) {
      goto fail;
    }

    sh_argv[0] = shell;
    sh_argv[1] = "-c";
    sh_argv[2] = script;
    sh_argv[3] = NULL;

    pid = spawn_async(shell, sh_argv, cwd, envp, fg);

    if (pid < 0) {
      (void)write_i32_packet(conn, -1);
      close(conn);
    } else if (add_job(pid, conn, fg) < 0 || write_i32_packet(conn, (int32_t)pid) < 0) {
      close(conn);
    }

    goto done_no_close;
  }

  if (opcode == 8 || opcode == 9) {
    uint32_t argc_val = 0;
    uint32_t i;
    int fg = (opcode == 8);
    pid_t pid;

    if (read_u32(&cursor, end, &argc_val) < 0 || argc_val == 0 || argc_val > 65536) {
      goto fail;
    }

    argv = calloc((size_t)argc_val + 1, sizeof(char *));
    if (argv == NULL) {
      goto fail;
    }

    for (i = 0; i < argc_val; i++) {
      if (read_string(&cursor, end, &argv[i], NULL) < 0) {
        goto fail;
      }
    }

    if (parse_env(&cursor, end, &envp) < 0) {
      goto fail;
    }

    pid = spawn_async(shell, argv, cwd, envp, fg);

    if (pid < 0) {
      (void)write_i32_packet(conn, -1);
      close(conn);
    } else if (add_job(pid, conn, fg) < 0 || write_i32_packet(conn, (int32_t)pid) < 0) {
      close(conn);
    }

    goto done_no_close;
  }

fail:
  close(conn);

done_no_close:
  free_strv(argv);
  free_strv(envp);
  free(cwd);
  free(shell);
  free(script);
  free(body);
}

static int pipeline_exit_code(const struct job *j) {
  int s;
  int code = 0;

  /* Pipefail semantics: rightmost non-zero stage status, else 0. */
  for (s = j->stage_count - 1; s >= 0; s--) {
    if (j->stage_status[s] != 0) {
      code = j->stage_status[s];
      break;
    }
  }

  return code;
}

static int reap_children(pid_t beam, int *beam_exit) {
  int status;
  pid_t pid;

  while ((pid = waitpid(-1, &status, WNOHANG | WUNTRACED)) > 0) {
    int stage_idx = 0;
    int idx;

    if (pid == beam) {
      *beam_exit = exit_from_status(status);
      return 1;
    }

    idx = find_job_by_child(pid, &stage_idx);

    if (idx < 0) {
      continue;
    }

    if (WIFSTOPPED(status)) {
      jobs[idx].stopped_count++;

      if (jobs[idx].stopped_count >= jobs[idx].alive_count) {
        if (jobs[idx].fg) {
          restore_tty();
          jobs[idx].fg = 0;
        }

        jobs[idx].stopped = 1;

        if (jobs[idx].conn >= 0) {
          (void)write_i32_packet(jobs[idx].conn, 148);
          close(jobs[idx].conn);
          jobs[idx].conn = -1;
        }
      }
    } else {
      jobs[idx].stage_status[stage_idx] = exit_from_status(status);
      jobs[idx].alive_count--;

      if (jobs[idx].alive_count <= 0) {
        int code = pipeline_exit_code(&jobs[idx]);

        if (jobs[idx].fg) {
          restore_tty();
        }

        if (jobs[idx].conn >= 0) {
          (void)write_i32_packet(jobs[idx].conn, code);
          close(jobs[idx].conn);
          jobs[idx].conn = -1;
        }

        remove_job_index(idx);
      }
    }
  }

  return 0;
}

static int listen_unix(const char *path) {
  int fd;
  struct sockaddr_un addr;

  fd = socket(AF_UNIX, SOCK_STREAM, 0);

  if (fd < 0) {
    perror("alchemsh: socket");
    return -1;
  }

  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  if (strlen(path) >= sizeof addr.sun_path) {
    fprintf(stderr, "alchemsh: socket path is too long\n");
    close(fd);
    return -1;
  }

  memcpy(addr.sun_path, path, strlen(path) + 1);
  unlink(path);

  if (bind(fd, (struct sockaddr *)&addr, sizeof addr) < 0 || listen(fd, 32) < 0) {
    perror("alchemsh: bind");
    close(fd);
    return -1;
  }

  set_cloexec(fd);
  return fd;
}

static int serve(int lfd, pid_t beam) {
  for (;;) {
    struct pollfd pfds[7];
    int nfds = 0;
    int idx_lfd = -1;
    int idx_chld = -1;
    int idx_winch = -1;
    int idx_int = -1;
    int idx_tty = -1;
    int idx_stream_conn = -1;
    int idx_watch_conn = -1;
    int beam_exit = 0;

    if (reap_children(beam, &beam_exit)) {
      return beam_exit;
    }

    idx_lfd = nfds;
    pfds[nfds].fd = lfd;
    pfds[nfds].events = POLLIN;
    pfds[nfds++].revents = 0;

    idx_chld = nfds;
    pfds[nfds].fd = sigchld_pipe[0];
    pfds[nfds].events = POLLIN;
    pfds[nfds++].revents = 0;

    idx_winch = nfds;
    pfds[nfds].fd = sigwinch_pipe[0];
    pfds[nfds].events = POLLIN;
    pfds[nfds++].revents = 0;

    idx_int = nfds;
    pfds[nfds].fd = sigint_pipe[0];
    pfds[nfds].events = POLLIN;
    pfds[nfds++].revents = 0;

    if (tty_stream_conn >= 0 && tty_fd >= 0) {
      idx_tty = nfds;
      pfds[nfds].fd = tty_fd;
      pfds[nfds].events = POLLIN;
      pfds[nfds++].revents = 0;

      idx_stream_conn = nfds;
      pfds[nfds].fd = tty_stream_conn;
      pfds[nfds].events = POLLIN;
      pfds[nfds++].revents = 0;
    }

    if (int_watch_conn >= 0) {
      idx_watch_conn = nfds;
      pfds[nfds].fd = int_watch_conn;
      pfds[nfds].events = POLLIN;
      pfds[nfds++].revents = 0;
    }

    if (poll(pfds, (nfds_t)nfds, -1) < 0) {
      if (errno == EINTR) {
        continue;
      }

      return 1;
    }

    if (pfds[idx_chld].revents & POLLIN) {
      drain_pipe(sigchld_pipe[0]);
    }

    if (pfds[idx_winch].revents & POLLIN) {
      drain_pipe(sigwinch_pipe[0]);
      if (tty_stream_conn >= 0 && send_resize_event(tty_stream_conn) < 0) {
        stop_tty_stream(0);
      }
    }

    if (pfds[idx_int].revents & POLLIN) {
      drain_pipe(sigint_pipe[0]);
      if (int_watch_conn >= 0) {
        (void)write_i32_packet(int_watch_conn, 1);
        stop_int_watch();
      }
    }

    if (idx_stream_conn >= 0 && tty_stream_conn >= 0 &&
        (pfds[idx_stream_conn].revents & (POLLIN | POLLHUP | POLLERR))) {
      uint32_t be_len;
      unsigned char cmd = 0;

      if (read_full(tty_stream_conn, &be_len, 4) == 0 && ntohl(be_len) == 1 &&
          read_full(tty_stream_conn, &cmd, 1) == 0 && cmd == 0) {
        stop_tty_stream(1);
      } else {
        stop_tty_stream(0);
      }
    }

    if (idx_tty >= 0 && tty_stream_conn >= 0 && (pfds[idx_tty].revents & POLLIN)) {
      unsigned char buf[4097];
      ssize_t got = read(tty_fd, buf + 1, sizeof(buf) - 1);

      if (got > 0) {
        buf[0] = 1; /* tty data event */
        if (write_packet(tty_stream_conn, buf, (uint32_t)(got + 1)) < 0) {
          stop_tty_stream(0);
        }
      } else if (got == 0) {
        stop_tty_stream(0);
      }
    }

    if (idx_watch_conn >= 0 && int_watch_conn >= 0 &&
        (pfds[idx_watch_conn].revents & (POLLIN | POLLHUP | POLLERR))) {
      stop_int_watch();
    }

    if (pfds[idx_lfd].revents & POLLIN) {
      int conn = accept(lfd, NULL, NULL);
      if (conn >= 0) {
        handle_connection(conn);
      }
    }
  }
}

static int shell_mode(char *escript, int argc, char **argv) {
  char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
  struct sigaction sa;
  int lfd;
  pid_t beam;
  int status;

  shell_pgrp = getpgrp();
#ifdef __APPLE__
  /* macOS poll() reports POLLNVAL for the /dev/tty alias device, so the
   * raw tty stream never sees input. Open the real terminal device instead. */
  {
    const char *name = isatty(STDIN_FILENO) ? ttyname(STDIN_FILENO) : NULL;
    if (name != NULL) {
      tty_fd = open(name, O_RDWR | O_CLOEXEC);
    }
  }
  if (tty_fd < 0)
#endif
  tty_fd = open("/dev/tty", O_RDWR | O_CLOEXEC);

  if (make_signal_pipe(sigchld_pipe) < 0 || make_signal_pipe(sigwinch_pipe) < 0 ||
      make_signal_pipe(sigint_pipe) < 0) {
    perror("alchemsh: pipe");
    return 1;
  }

  snprintf(path, sizeof path, "/tmp/alchemsh-%d.sock", (int)getpid());
  lfd = listen_unix(path);

  if (lfd < 0) {
    return 1;
  }

  session_signals();

  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_sigchld;
  sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  (void)sigaction(SIGCHLD, &sa, NULL);

  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_sigwinch;
  sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  (void)sigaction(SIGWINCH, &sa, NULL);

  beam = fork();

  if (beam < 0) {
    perror("alchemsh: fork");
    unlink(path);
    return 1;
  }

  if (beam == 0) {
    char **av = calloc((size_t)argc + 2, sizeof(char *));
    int i;

    if (av == NULL) {
      _exit(1);
    }

    signal(SIGCHLD, SIG_DFL);
    signal(SIGWINCH, SIG_DFL);
    setenv("ALCHEMSH_SERVER", path, 1);
    av[0] = escript;

    for (i = 0; i < argc; i++) {
      av[i + 1] = argv[i];
    }

    execv(escript, av);
    perror(escript);
    _exit(127);
  }

  status = serve(lfd, beam);
  stop_tty_stream(0);
  stop_int_watch();
  restore_tty();
  close(lfd);
  unlink(path);
  return status;
}

int main(int argc, char **argv) {
  if (argc >= 2 && strcmp(argv[1], "--shell") == 0) {
    if (argc < 3) {
      fprintf(stderr, "alchemsh: usage: alchemsh_exec --shell ESCRIPT [args]\n");
      return 2;
    }

    return shell_mode(argv[2], argc - 3, argv + 3);
  }

  fprintf(stderr, "alchemsh: usage: alchemsh_exec --shell ESCRIPT [args]\n");
  return 2;
}
