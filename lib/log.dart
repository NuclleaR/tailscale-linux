import 'dart:io';

/// Whether [logDebug] writes anything: Settings' "Write debug logs".
bool debugLogsEnabled = false;

/// Writes a debug message to stderr when debug logs are on.
///
/// Everything the app prints goes to the log file: the runner
/// (`linux/runner/log_capture.cc`) adds the time. Warnings and errors use
/// `debugPrint` and are always logged; [logDebug] is for the detail that
/// helps to find a bug, such as every IPN bus event.
void logDebug(String message) {
  if (debugLogsEnabled) stderr.writeln('debug: $message');
}
