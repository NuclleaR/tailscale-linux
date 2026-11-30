import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tailscale_linux/platform/browser.dart';

void main() {
  late Directory tmp;
  late Map<String, String> env;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('browser_test');
    env = {
      'HOME': '${tmp.path}/home',
      'XDG_DATA_HOME': '${tmp.path}/user',
      'XDG_DATA_DIRS': '${tmp.path}/sys1:${tmp.path}/sys2',
    };
  });
  tearDown(() => tmp.delete(recursive: true));

  /// Writes a desktop file at [path] under the temporary dir.
  Future<void> write(String path, Object content) async {
    final file = File('${tmp.path}/$path');
    await file.parent.create(recursive: true);
    if (content is String) {
      await file.writeAsString(content);
    } else {
      await file.writeAsBytes(content as List<int>);
    }
  }

  String entry(
    String name, {
    String exec = 'x %u',
    String mime = 'text/html;x-scheme-handler/http;x-scheme-handler/https;',
    String extra = '',
  }) =>
      '[Desktop Entry]\nType=Application\nName=$name\nExec=$exec\n'
      'MimeType=$mime\n$extra';

  Future<void> writeFirefox() => write(
    'sys2/applications/firefox.desktop',
    entry('Firefox', exec: 'firefox %u'),
  );

  test('parseDesktopEntry reads only [Desktop Entry]', () {
    final e = parseDesktopEntry(
      '[Desktop Entry]\nName=Firefox\nName[uk]=Фаєрфокс\n'
      'Exec=firefox %u\n\n[Desktop Action new-window]\n'
      'Exec=firefox --new-window %u\n',
    );
    expect(e['Name'], 'Firefox');
    expect(e['Exec'], 'firefox %u');
  });

  test('splitExec follows the spec quoting', () {
    expect(splitExec('firefox %u'), ['firefox', '%u']);
    // `\\\\` is a value escape (`\\`) and then a quote escape (`\`).
    expect(splitExec(r'"/opt/my app/run" --x "a \"b\" \$c \\\\d"'), [
      '/opt/my app/run',
      '--x',
      r'a "b" $c \d',
    ]);
    expect(splitExec('"unterminated'), isNull);
  });

  test('execArgv puts the URL in place of the field code', () {
    const url = 'https://login.tailscale.com/a?b=1&c=2';
    expect(execArgv(['firefox', '%u'], url), ['firefox', url]);
    expect(execArgv(['chrome', '%U'], url), ['chrome', url]);
    expect(execArgv(['brave'], url), ['brave', url]);
    expect(execArgv(['app', '%i', '%c', '%k', '--p=100%%', '%u'], url), [
      'app',
      '--p=100%',
      url,
    ]);
    expect(
      execArgv([
        '/usr/bin/flatpak',
        'run',
        '--file-forwarding',
        'org.mozilla.firefox',
        '@@u',
        '%u',
        '@@',
      ], url),
      [
        '/usr/bin/flatpak',
        'run',
        '--file-forwarding',
        'org.mozilla.firefox',
        '@@u',
        url,
        '@@',
      ],
    );
  });

  test('execArgv: %u inside an argument becomes the URL', () {
    const url = 'https://x/?a=1';
    expect(execArgv(['app', '--url=%u'], url), ['app', '--url=$url']);
    expect(execArgv(['app', '--file=%f'], url), ['app', '--file=$url']);
  });

  test('execArgv: %u inside shell code reaches the shell quoted', () async {
    // `Exec=sh -c "printf %s %u"`: the quoted argument holds spaces, so it
    // is shell code. As GLib does, the URL goes in single quotes.
    const url = r"https://x/?a=1&b=$HOME;c='d' e";
    final argv = execArgv(['sh', '-c', 'printf %%s %u'], url);
    final result = await Process.run(argv.first, argv.sublist(1));
    expect(result.stdout, url);
  });

  test('findBrowsers: https handlers, user entries first, sorted', () async {
    await writeFirefox();
    await write(
      'sys1/applications/google-chrome.desktop',
      entry('Google Chrome', exec: '/usr/bin/google-chrome-stable %U'),
    );
    await write(
      'sys1/applications/gimp.desktop',
      entry('GIMP', exec: 'gimp %U', mime: 'image/png;'),
    );
    await write(
      'sys1/applications/hidden.desktop',
      entry('Hidden', extra: 'NoDisplay=true\n'),
    );
    await write(
      'user/applications/vendor/brave.desktop',
      entry('brave', exec: 'brave %U'),
    );

    final browsers = await findBrowsers(environment: env);
    expect(browsers.map((b) => (b.id, b.name)), [
      ('vendor-brave.desktop', 'brave'),
      ('firefox.desktop', 'Firefox'),
      ('google-chrome.desktop', 'Google Chrome'),
    ]);
    expect(browsers[1].exec, ['firefox', '%u']);
  });

  test('a user entry with Hidden=true hides the system one', () async {
    await writeFirefox();
    await write(
      'user/applications/firefox.desktop',
      '[Desktop Entry]\nHidden=true\n',
    );
    expect(await findBrowsers(environment: env), isEmpty);
  });

  test('without XDG_DATA_HOME, entries come from ~/.local/share', () async {
    await write(
      'home/.local/share/applications/firefox.desktop',
      entry('Firefox', exec: 'firefox %u'),
    );
    final browsers = await findBrowsers(
      environment: {...env}..remove('XDG_DATA_HOME'),
    );
    expect(browsers.map((b) => b.id), ['firefox.desktop']);
  });

  test('broken desktop files are skipped', () async {
    await writeFirefox();
    await write('sys1/applications/bad-utf8.desktop', [0xff, 0xfe, 0x0a, 0xc3]);
    await write(
      'sys1/applications/bad-quote.desktop',
      entry('Bad Quote', exec: '"unterminated %u'),
    );
    await write(
      'sys1/applications/no-exec.desktop',
      '[Desktop Entry]\nType=Application\nName=No Exec\n'
          'MimeType=x-scheme-handler/https;\n',
    );
    final browsers = await findBrowsers(environment: env);
    expect(browsers.map((b) => b.id), ['firefox.desktop']);
  });

  test('resolveLaunch', () async {
    await writeFirefox();
    const url = 'https://x';
    // Records holding a List compare it by identity: check the fields.
    Future<void> check(
      BrowserChoice choice,
      List<String> argv,
      bool notFound,
    ) async {
      final launch = await resolveLaunch(choice, url, environment: env);
      expect(launch.argv, argv);
      expect(launch.notFound, notFound);
    }

    await check(const SystemBrowser(), ['xdg-open', url], false);
    await check(const DesktopBrowser('firefox.desktop'), [
      'firefox',
      url,
    ], false);
    await check(const DesktopBrowser('gone.desktop'), ['xdg-open', url], true);
    await check(const CommandBrowser('firefox -P work'), [
      'sh',
      '-c',
      r'firefox -P work "$1"',
      'sh',
      url,
    ], false);
    await check(const CommandBrowser('  '), ['xdg-open', url], false);
  });

  test('a custom command gets the URL as one untouched argument', () async {
    const url = r"https://x/?a=1&b=$HOME;c='d' e";
    final launch = await resolveLaunch(
      const CommandBrowser('printf %s'),
      url,
      environment: env,
    );
    final result = await Process.run(launch.argv.first, launch.argv.sublist(1));
    expect(result.stdout, url);
  });

  test('BrowserChoice JSON round trip', () {
    for (final choice in [
      const SystemBrowser(),
      const DesktopBrowser('a.desktop'),
      const CommandBrowser('x -y'),
    ]) {
      expect(BrowserChoice.fromJson(choice.toJson()), choice);
    }
    expect(BrowserChoice.fromJson({'teleport': 1}), const SystemBrowser());
    expect(BrowserChoice.fromJson('firefox'), const SystemBrowser());
  });

  test('browserOptions', () {
    const firefox = InstalledBrowser(
      id: 'firefox.desktop',
      name: 'Firefox',
      exec: ['firefox', '%u'],
    );
    expect(
      browserOptions([firefox], const SystemBrowser()).map((o) => o.label),
      ['System default', 'Firefox', 'Custom command…'],
    );
    expect(
      browserOptions([
        firefox,
      ], const DesktopBrowser('gone.desktop')).map((o) => (o.choice, o.label)),
      [
        (const SystemBrowser(), 'System default'),
        (const DesktopBrowser('firefox.desktop'), 'Firefox'),
        (const DesktopBrowser('gone.desktop'), 'gone.desktop (not found)'),
        (const CommandBrowser(''), 'Custom command…'),
      ],
    );
    expect(
      browserOptions([firefox], const CommandBrowser('a -b')).last.choice,
      const CommandBrowser('a -b'),
    );
  });

  test('browserOptions: browsers with one name show their desktop IDs', () {
    // Native and Flatpak Firefox: picking the one that is not running starts
    // a second instance in a new window, so the two must differ.
    const native = InstalledBrowser(
      id: 'firefox.desktop',
      name: 'Firefox',
      exec: ['firefox', '%u'],
    );
    const flatpak = InstalledBrowser(
      id: 'org.mozilla.firefox.desktop',
      name: 'Firefox',
      exec: ['flatpak', 'run', 'org.mozilla.firefox', '%u'],
    );
    const brave = InstalledBrowser(
      id: 'brave.desktop',
      name: 'Brave',
      exec: ['brave', '%U'],
    );
    expect(
      browserOptions([
        brave,
        native,
        flatpak,
      ], const SystemBrowser()).map((o) => o.label),
      [
        'System default',
        'Brave',
        'Firefox (firefox.desktop)',
        'Firefox (org.mozilla.firefox.desktop)',
        'Custom command…',
      ],
    );
  });
}
