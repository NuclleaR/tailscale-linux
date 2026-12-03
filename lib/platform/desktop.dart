import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'browser.dart';

/// The user's config directory: `$XDG_CONFIG_HOME`, or `~/.config` when it
/// is unset.
String configHome([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  final xdg = env['XDG_CONFIG_HOME'] ?? '';
  return xdg.isNotEmpty ? xdg : '${env['HOME']}/.config';
}

/// The app's log folder, which the runner writes (`linux/runner/log_capture.cc`):
/// `$XDG_STATE_HOME/tailscale_linux/logs`, or `~/.local/state/…` when
/// `XDG_STATE_HOME` is unset.
String logDirectory([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  final xdg = env['XDG_STATE_HOME'] ?? '';
  final state = xdg.isNotEmpty ? xdg : '${env['HOME']}/.local/state';
  return '$state/tailscale_linux/logs';
}

/// Opens [path], a folder, in the file manager.
Future<void> openFolder(String path) async {
  try {
    await Directory(path).create(recursive: true);
    await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
  } on Exception catch (e) {
    debugPrint('cannot open $path: $e');
  }
}

/// The user's Downloads folder, as `user-dirs.dirs` names it (it may be
/// localized, such as `~/Завантаження`), or `~/Downloads`.
Future<Directory> downloadDirectory([Map<String, String>? environment]) async {
  final env = environment ?? Platform.environment;
  final home = env['HOME'] ?? '';
  try {
    final lines = await File('${configHome(env)}/user-dirs.dirs').readAsLines();
    for (final line in lines) {
      final match = RegExp(r'^XDG_DOWNLOAD_DIR="(.+)"$')
          .firstMatch(line.trim());
      if (match != null) {
        return Directory(match[1]!.replaceFirst(r'$HOME', home));
      }
    }
  } on FileSystemException {
    // No user-dirs.dirs: use the default.
  }
  return Directory('$home/Downloads');
}

/// Opens [url] in [browser]. A running browser gets it as a new tab: the app
/// runs the browser's own `Exec`, never a New Window action, and adds no
/// window flags. When the chosen browser is gone, the default one opens it
/// and a notification says so.
///
/// The browser gets a startup token (see [activationEnvironment]), so it may
/// bring its window to the front.
Future<void> openUrl(String url, BrowserChoice browser) async {
  final launch = await resolveLaunch(browser, url);
  if (launch.notFound && browser is DesktopBrowser) {
    await notify(
      'Browser not found',
      body:
          '${browser.desktopId} is not installed. '
          'The link opened in the default browser.',
    );
  }
  final token = await _activationToken(launch.argv.first);
  try {
    await Process.start(
      launch.argv.first,
      launch.argv.sublist(1),
      environment: activationEnvironment(token),
      mode: ProcessStartMode.detached,
    );
  } on ProcessException catch (e) {
    debugPrint('cannot open $url: $e');
  }
}

/// The environment that hands a startup [token] to a program the app starts,
/// as GLib does when it launches an app. On Wayland a program may raise its
/// window only with an xdg-activation token from the app the user clicked;
/// on X11 the startup ID does the same. Without one, KWin keeps a browser
/// behind other windows.
Map<String, String> activationEnvironment(String? token) =>
    token == null || token.isEmpty
    ? const {}
    : {'XDG_ACTIVATION_TOKEN': token, 'DESKTOP_STARTUP_ID': token};

const _launch = MethodChannel('tailscale_linux/launch');

/// A startup token for [executable] from GTK (`linux/runner`), or null.
Future<String?> _activationToken(String executable) async {
  try {
    return await _launch.invokeMethod<String>('activationToken', {
      'executable': executable,
    });
  } on PlatformException catch (e) {
    debugPrint('no startup token: ${e.message}');
  } on MissingPluginException {
    debugPrint('no startup token: the runner has no launch channel');
  }
  return null;
}

/// Puts [text] on the clipboard. False when it cannot be done from here.
///
/// On Wayland a window without keyboard focus may not set the clipboard (KWin
/// ignores it), and the app's window has none after a click in the tray. So
/// on Wayland `wl-copy` sets it, and without `wl-copy` only a focused window
/// can. [environment] and [wlCopy] are for tests.
Future<bool> copyText(
  String text, {
  required bool windowFocused,
  Map<String, String>? environment,
  String wlCopy = 'wl-copy',
}) async {
  final env = environment ?? Platform.environment;
  if ((env['WAYLAND_DISPLAY'] ?? '').isNotEmpty) {
    try {
      final process = await Process.start(wlCopy, ['--', text]);
      // wl-copy leaves a child behind that serves the clipboard until it
      // changes, and the child may hold these open: never wait on them.
      final errors = StringBuffer();
      process.stdout.listen(null);
      process.stderr.transform(utf8.decoder).listen(errors.write);
      final code = await process.exitCode;
      if (code == 0) return true;
      debugPrint('cannot copy: $wlCopy exited with $code: $errors');
    } on ProcessException catch (e) {
      debugPrint('cannot copy with wl-copy: $e');
    }
    if (!windowFocused) return false;
  }
  await Clipboard.setData(ClipboardData(text: text));
  return true;
}

/// True on Wayland when `wl-copy` is not on the `PATH`: copying from the tray
/// then needs a click in the window (see [copyText]).
bool wlCopyMissing([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  if ((env['WAYLAND_DISPLAY'] ?? '').isEmpty) return false;
  for (final dir in (env['PATH'] ?? '').split(':')) {
    if (dir.isEmpty) continue;
    final stat = FileStat.statSync('$dir/wl-copy');
    // Any execute bit.
    if (stat.type == FileSystemEntityType.file && stat.mode & 0x49 != 0) {
      return false;
    }
  }
  return true;
}

/// Shows a desktop notification through `notify-send`.
Future<void> notify(String summary, {String body = ''}) async {
  try {
    await Process.run('notify-send', [
      '--app-name=Tailscale',
      summary,
      if (body.isNotEmpty) body,
    ]);
  } on ProcessException catch (e) {
    debugPrint('cannot notify: $e');
  }
}
