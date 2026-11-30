import 'dart:io';
import 'dart:isolate';

/// The browser links open in: the system default, an installed browser, or a
/// command the user typed.
sealed class BrowserChoice {
  const BrowserChoice();

  /// Parses what [toJson] wrote. Anything else is the system default.
  static BrowserChoice fromJson(Object? json) => switch (json) {
    {'desktopId': final String id} => DesktopBrowser(id),
    {'command': final String command} => CommandBrowser(command),
    _ => const SystemBrowser(),
  };

  Object? toJson();
}

/// The desktop's default browser, through `xdg-open`.
final class SystemBrowser extends BrowserChoice {
  const SystemBrowser();

  @override
  Object? toJson() => null;

  @override
  bool operator ==(Object other) => other is SystemBrowser;

  @override
  int get hashCode => (SystemBrowser).hashCode;

  @override
  String toString() => 'SystemBrowser()';
}

/// An installed browser, by its desktop ID, such as `firefox.desktop`.
final class DesktopBrowser extends BrowserChoice {
  const DesktopBrowser(this.desktopId);

  final String desktopId;

  @override
  Object? toJson() => {'desktopId': desktopId};

  @override
  bool operator ==(Object other) =>
      other is DesktopBrowser && other.desktopId == desktopId;

  @override
  int get hashCode => Object.hash(DesktopBrowser, desktopId);

  @override
  String toString() => 'DesktopBrowser($desktopId)';
}

/// A command the user typed, such as a browser with a profile. The link is
/// its last argument.
final class CommandBrowser extends BrowserChoice {
  const CommandBrowser(this.command);

  final String command;

  @override
  Object? toJson() => {'command': command};

  @override
  bool operator ==(Object other) =>
      other is CommandBrowser && other.command == command;

  @override
  int get hashCode => Object.hash(CommandBrowser, command);

  @override
  String toString() => 'CommandBrowser($command)';
}

/// A browser found in a `.desktop` file.
class InstalledBrowser {
  const InstalledBrowser({
    required this.id,
    required this.name,
    required this.exec,
  });

  /// The desktop ID, such as `firefox.desktop`.
  final String id;
  final String name;

  /// The `Exec` key, split into arguments by [splitExec].
  final List<String> exec;
}

/// The keys of a desktop file's `[Desktop Entry]` group. Other groups, such
/// as `[Desktop Action new-window]`, are left out.
Map<String, String> parseDesktopEntry(String content) {
  final entry = <String, String>{};
  var inEntry = false;
  for (final raw in content.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (line.startsWith('[')) {
      inEntry = line == '[Desktop Entry]';
      continue;
    }
    final eq = line.indexOf('=');
    if (!inEntry || eq <= 0) continue;
    entry[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
  }
  return entry;
}

/// Splits an `Exec` value into arguments, as the Desktop Entry spec says:
/// first the value escapes (`\s`, `\n`, `\t`, `\r`, `\\`), then arguments
/// separated by spaces, where `"…"` quotes one and, inside it, a backslash
/// escapes `"`, `` ` ``, `$` and `\`. Null when a quote is not closed.
List<String>? splitExec(String exec) {
  final value = _unescapeValue(exec);
  final args = <String>[];
  final current = StringBuffer();
  // Whether [current] holds an argument; an empty "" is one.
  var inArg = false;
  var quoted = false;
  for (var i = 0; i < value.length; i++) {
    final c = value[i];
    if (quoted) {
      if (c == '"') {
        quoted = false;
      } else if (c == r'\' &&
          i + 1 < value.length &&
          '"`\$\\'.contains(value[i + 1])) {
        i++;
        current.write(value[i]);
      } else {
        current.write(c);
      }
    } else if (c == '"') {
      quoted = true;
      inArg = true;
    } else if (c == ' ' || c == '\t' || c == '\n') {
      if (inArg) {
        args.add(current.toString());
        current.clear();
        inArg = false;
      }
    } else {
      current.write(c);
      inArg = true;
    }
  }
  if (quoted) return null;
  if (inArg) args.add(current.toString());
  return args;
}

String _unescapeValue(String value) {
  final out = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    final c = value[i];
    final decoded = c == r'\' && i + 1 < value.length
        ? switch (value[i + 1]) {
            's' => ' ',
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            r'\' => r'\',
            _ => null,
          }
        : null;
    if (decoded == null) {
      out.write(c);
    } else {
      out.write(decoded);
      i++;
    }
  }
  return out.toString();
}

const _urlFieldCodes = {'%u', '%U', '%f', '%F'};
const _droppedFieldCodes = {
  '%i',
  '%c',
  '%k',
  '%d',
  '%D',
  '%n',
  '%N',
  '%v',
  '%m',
};

/// The command line that opens [url] with a split `Exec` value.
///
/// `%u`, `%U`, `%f` or `%F` as a whole argument becomes the URL, and so does
/// `%u` or `%f` inside an argument. Inside an argument with spaces, which is
/// shell code such as `sh -c "firefox %u"`, the URL goes in single quotes,
/// as GLib does. With no URL code the URL goes last. Other field codes are
/// dropped, and `%%` is `%`.
List<String> execArgv(List<String> exec, String url) {
  var hasUrl = false;
  final argv = <String>[];
  for (final arg in exec) {
    if (_urlFieldCodes.contains(arg)) {
      argv.add(url);
      hasUrl = true;
    } else if (!_droppedFieldCodes.contains(arg)) {
      final inline = arg.contains(RegExp(r'\s')) ? _shellQuote(url) : url;
      argv.add(
        arg.replaceAllMapped(RegExp('%(.)'), (m) {
          if (m[1] == '%') return '%';
          if (m[1] == 'u' || m[1] == 'f') {
            hasUrl = true;
            return inline;
          }
          return '';
        }),
      );
    }
  }
  if (!hasUrl) argv.add(url);
  return argv;
}

/// [text] in single quotes for `sh`; a `'` inside becomes `'\''`.
String _shellQuote(String text) => "'${text.replaceAll("'", r"'\''")}'";

/// The `applications` folders, most important first: `$XDG_DATA_HOME`
/// (else `~/.local/share`), then each of `$XDG_DATA_DIRS` (else
/// `/usr/local/share:/usr/share`).
List<String> _applicationDirs(Map<String, String> env) {
  final dataHome = env['XDG_DATA_HOME'] ?? '';
  final dataDirs = env['XDG_DATA_DIRS'] ?? '';
  return [
    dataHome.isNotEmpty ? dataHome : '${env['HOME']}/.local/share',
    ...(dataDirs.isNotEmpty ? dataDirs : '/usr/local/share:/usr/share')
        .split(':')
        .where((dir) => dir.isNotEmpty),
  ].map((dir) => '$dir/applications').toList();
}

/// The installed browsers: desktop entries that handle `https` links, sorted
/// by name. The first file with a desktop ID wins, so the user's own entries
/// override the system's, and a user entry with `Hidden=true` removes one.
///
/// The scan runs in a background isolate. In the app's main isolate every
/// file operation waits about a millisecond for the GTK main loop, and the
/// ~1200 operations of a scan took 1.4 s instead of 70 ms.
Future<List<InstalledBrowser>> findBrowsers({
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  return Isolate.run(() => _scanBrowsers(env));
}

Future<List<InstalledBrowser>> _scanBrowsers(Map<String, String> env) async {
  final entries = <String, Map<String, String>>{};
  for (final dir in _applicationDirs(env)) {
    final root = Directory(dir);
    final List<FileSystemEntity> files;
    try {
      files = await root.list(recursive: true).toList();
    } on FileSystemException {
      continue;
    }
    for (final file in files) {
      if (file is! File || !file.path.endsWith('.desktop')) continue;
      final id = file.path.substring(root.path.length + 1).replaceAll('/', '-');
      if (entries.containsKey(id)) continue;
      try {
        entries[id] = parseDesktopEntry(await file.readAsString());
      } on FileSystemException {
        entries[id] = const {};
      } on FormatException {
        entries[id] = const {};
      }
    }
  }

  final browsers = <InstalledBrowser>[];
  for (final MapEntry(key: id, value: entry) in entries.entries) {
    final exec = splitExec(entry['Exec'] ?? '');
    final mimeTypes = (entry['MimeType'] ?? '').split(';');
    if (entry['Type'] != 'Application' ||
        entry['NoDisplay'] == 'true' ||
        entry['Hidden'] == 'true' ||
        !mimeTypes.contains('x-scheme-handler/https') ||
        exec == null ||
        exec.isEmpty) {
      continue;
    }
    browsers.add(
      InstalledBrowser(id: id, name: entry['Name'] ?? id, exec: exec),
    );
  }
  browsers.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return browsers;
}

/// The command line that opens [url] with [browser]. [notFound] is true when
/// the chosen browser is no longer installed: the system default opens it.
Future<({List<String> argv, bool notFound})> resolveLaunch(
  BrowserChoice browser,
  String url, {
  Map<String, String>? environment,
}) async {
  final system = ['xdg-open', url];
  switch (browser) {
    case SystemBrowser():
      return (argv: system, notFound: false);
    case DesktopBrowser(:final desktopId):
      final installed = await findBrowsers(environment: environment);
      final match = installed.where((b) => b.id == desktopId).firstOrNull;
      if (match == null) return (argv: system, notFound: true);
      return (argv: execArgv(match.exec, url), notFound: false);
    case CommandBrowser(:final command):
      if (command.trim().isEmpty) return (argv: system, notFound: false);
      // The URL is `$1`, an argument: it never becomes shell code.
      return (argv: ['sh', '-c', '$command "\$1"', 'sh', url], notFound: false);
  }
}

/// The items of the browser list in Settings: the system default, each
/// installed browser, the [current] one if it is no longer installed, and a
/// custom command (the [current] one, if it is a command).
///
/// Browsers with the same name, such as a native and a Flatpak Firefox, show
/// their desktop IDs: picking the one that is not running opens a window.
List<({BrowserChoice choice, String label})> browserOptions(
  List<InstalledBrowser> installed,
  BrowserChoice current,
) {
  final sameName = <String, int>{};
  for (final browser in installed) {
    sameName[browser.name] = (sameName[browser.name] ?? 0) + 1;
  }
  return [
    (choice: const SystemBrowser(), label: 'System default'),
    for (final browser in installed)
      (
        choice: DesktopBrowser(browser.id),
        label: sameName[browser.name]! > 1
            ? '${browser.name} (${browser.id})'
            : browser.name,
      ),
    if (current case DesktopBrowser(:final desktopId)
        when !installed.any((b) => b.id == desktopId))
      (choice: current, label: '$desktopId (not found)'),
    (
      choice: current is CommandBrowser ? current : const CommandBrowser(''),
      label: 'Custom command…',
    ),
  ];
}
