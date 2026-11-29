/* The entry deadline of logos_sdk/testing/bypath [IMPL]: one entry at a time is armed;
 * past its deadline the process writes the entry's label to stderr and leaves with
 * _exit, without destroy. Async-signal-safe: write and _exit on a buffer set before
 * the timer is armed. */
#include <signal.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

static char lcn_bypath_label[200];
static size_t lcn_bypath_label_len;
static int lcn_bypath_status = 3;

static void lcn_bypath_expired(int sig) {
  static const char head[] = "bypath: past its deadline: ";
  ssize_t w;
  (void)sig;
  w = write(2, head, sizeof head - 1);
  w = write(2, lcn_bypath_label, lcn_bypath_label_len);
  w = write(2, "\n", 1);
  (void)w;
  _exit(lcn_bypath_status);
}

/* Arms the deadline: `ms` from now, SIGALRM writes `label` and leaves with `status`.
 * 0, or -1 when the handler or the timer could not be set. */
int lcn_bypath_arm(const char *label, long ms, int status) {
  struct sigaction sa;
  struct itimerval t;
  size_t n = strlen(label);
  if (n > sizeof lcn_bypath_label - 1)
    n = sizeof lcn_bypath_label - 1;
  memcpy(lcn_bypath_label, label, n);
  lcn_bypath_label[n] = '\0';
  lcn_bypath_label_len = n;
  lcn_bypath_status = status;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = lcn_bypath_expired;
  sigemptyset(&sa.sa_mask);
  if (sigaction(SIGALRM, &sa, NULL) != 0)
    return -1;
  memset(&t, 0, sizeof t);
  t.it_value.tv_sec = ms / 1000;
  t.it_value.tv_usec = (ms % 1000) * 1000;
  if (t.it_value.tv_sec == 0 && t.it_value.tv_usec == 0)
    t.it_value.tv_usec = 1;
  return setitimer(ITIMER_REAL, &t, NULL);
}

/* Disarms it: 0, or -1. */
int lcn_bypath_disarm(void) {
  struct itimerval t;
  memset(&t, 0, sizeof t);
  return setitimer(ITIMER_REAL, &t, NULL);
}
