#ifndef RUNNER_LOG_CAPTURE_H_
#define RUNNER_LOG_CAPTURE_H_

// Sends everything the process writes to stdout and stderr (Dart's print,
// the Flutter engine, GTK, GL drivers) to a log file per day in
// $XDG_STATE_HOME/tailscale_linux/logs, each line with a timestamp. The
// output still reaches the original stderr, so a terminal shows it too.
// Files older than the last LOG_KEEP_DAYS days are deleted.
//
// Call it first in main(), before anything writes output.
void log_capture_start();

#endif  // RUNNER_LOG_CAPTURE_H_
