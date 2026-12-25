import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models.dart';
import 'session.dart';
import 'store.dart';

/// What the user decided for one request from Claude.
enum ClaudeDecision { deny, once, fifteenMinutes, always }

/// One thing Claude wants to do, shown to the user before it happens.
class ClaudeRequest {
  final String serverName;
  final String action; // "Run a command", "Read a file", ...
  final String detail; // the command or path
  ClaudeRequest(this.serverName, this.action, this.detail);
}

class ClaudeActivity {
  final DateTime at;
  final String serverName;
  final String action;
  final String detail;
  final bool allowed;
  ClaudeActivity(this.serverName, this.action, this.detail, this.allowed) : at = DateTime.now();
}

/// "Claude access": lets Claude Desktop use Phoenicx SSH through MCP.
///
/// The app listens on 127.0.0.1 only, with a random secret token written to
/// a small file that only the user's own programs can read. The separate
/// phoenicx-mcp program (tool/phoenicx_mcp.dart), which Claude Desktop starts,
/// reads that file and forwards Claude's tool calls here.
///
/// Passwords and keys never leave the app: Claude only gets command output.
/// Every request is shown to the user first (allow once / 15 minutes / deny).
class ClaudeAccess {
  ClaudeAccess._();
  static final ClaudeAccess I = ClaudeAccess._();

  HttpServer? _server;
  String _token = '';
  final running = ValueNotifier<bool>(false);
  final activity = ValueNotifier<List<ClaudeActivity>>([]);

  /// Set by the UI: shows the approval dialog.
  Future<ClaudeDecision> Function(ClaudeRequest r)? approver;

  /// Set by the UI: a short note after each request ("Claude ran … on …").
  void Function(String message)? notify;

  /// Tests only: hosts to use instead of the saved ones.
  @visibleForTesting
  List<HostConfig>? hostsOverride;

  final Map<String, DateTime> _allowedUntil = {};

  static bool get supported => Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Microsoft Store (MSIX) installs can't be started by Claude Desktop.
  static bool get isStoreInstall =>
      Platform.isWindows && Platform.resolvedExecutable.toLowerCase().contains(r'\windowsapps\');

  /// Where the port + token are written (the bridge computes the same path).
  static String get infoPath {
    final o = Platform.environment['PHOENICX_MCP_INFO'];
    if (o != null && o.isNotEmpty) return o;
    if (Platform.isWindows) {
      return '${Platform.environment['APPDATA']}\\PhoenicxSSH\\mcp.json';
    }
    return '${Platform.environment['HOME']}/.config/phoenicx-ssh/mcp.json';
  }

  /// The bridge program that Claude Desktop starts (shipped next to the app).
  static String get bridgePath {
    final dir = File(Platform.resolvedExecutable).parent.path;
    return Platform.isWindows ? '$dir\\phoenicx-mcp.exe' : '$dir/phoenicx-mcp';
  }

  String? _infoFile;

  /// [infoPath] is for tests; the app uses the standard place.
  Future<void> start({String? infoPath}) async {
    if (_server != null || !supported) return;
    final rnd = Random.secure();
    _token = List.generate(32, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = s;
    final f = File(infoPath ?? ClaudeAccess.infoPath);
    _infoFile = f.path;
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode({'port': s.port, 'token': _token, 'pid': pid}));
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', f.path]);
      } catch (_) {}
    }
    s.listen(_handle, onError: (_) {});
    running.value = true;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    running.value = false;
    _allowedUntil.clear();
    await s?.close(force: true);
    try {
      await File(_infoFile ?? infoPath).delete();
    } catch (_) {}
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    Map<String, dynamic> out;
    try {
      if (req.method != 'POST' || req.uri.path != '/call') throw const _Fail('Not found');
      if (req.headers.value('authorization') != 'Bearer $_token') {
        res.statusCode = 401;
        throw const _Fail('Wrong token: restart Claude Desktop after restarting Phoenicx SSH.');
      }
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
      final text = await call(body['tool'] as String, Map<String, dynamic>.from(body['args'] as Map? ?? {}));
      out = {'ok': true, 'text': text};
    } on _Fail catch (e) {
      out = {'ok': false, 'error': e.message};
    } catch (e) {
      out = {'ok': false, 'error': e.toString()};
    }
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(out));
    await res.close();
  }

  // ---------------------------------------------------------------- tools

  List<HostConfig> get _hosts {
    final list = <HostConfig>[...?hostsOverride, ...Store.I.hosts.value];
    for (final t in Sessions.I.tabs) {
      if (!list.any((h) => h.id == t.host.id)) list.add(t.host);
    }
    return list;
  }

  HostConfig _find(Object? name) {
    final n = (name ?? '').toString().trim().toLowerCase();
    if (n.isEmpty) throw const _Fail('Say which server (use list_servers to see the names).');
    final hosts = _hosts;
    final hit = hosts.where((h) => h.name.toLowerCase() == n || h.id == n).toList();
    if (hit.isNotEmpty) return hit.first;
    final part = hosts.where((h) => h.name.toLowerCase().contains(n)).toList();
    if (part.length == 1) return part.first;
    throw _Fail('No saved server called "$name". Saved servers: ${hosts.map((h) => h.name).join(', ')}');
  }

  /// Runs one tool. Public so tests can call it directly.
  Future<String> call(String tool, Map<String, dynamic> a) async {
    switch (tool) {
      case 'list_servers':
        final hosts = _hosts;
        if (hosts.isEmpty) return 'No servers saved in Phoenicx SSH yet.';
        return hosts.map((h) {
          final live = Sessions.I.tabs.any((t) => t.host.id == h.id && t.status == TabStatus.connected);
          return '${h.name}: ${h.username}@${h.host}:${h.port}${live ? '  (connected)' : ''}';
        }).join('\n');

      case 'run_command':
        final h = _find(a['server']);
        final cmd = (a['command'] ?? '').toString();
        if (cmd.trim().isEmpty) throw const _Fail('No command given.');
        await _approve(h, 'Run a command', cmd);
        final secs = (a['timeout_seconds'] as num?)?.toInt().clamp(5, 600) ?? 60;
        final tab = await _tab(h);
        return _shown(tab, (e) async {
          e.begin('runs a command', '\$ $cmd');
          final r = await _exec(tab, cmd, secs, e);
          var text = r.$2;
          if (text.length > 30000) text = '${text.substring(0, 30000)}\n… (output cut to 30000 characters)';
          return 'exit code ${r.$1}\n$text';
        });

      case 'read_file':
        final h = _find(a['server']);
        final path = (a['path'] ?? '').toString();
        await _approve(h, 'Read a file', path);
        final tab = await _tab(h);
        return _shown(tab, (e) async {
          e.begin('reads a file', path);
          var text = await tab.files.readText(path);
          e.end('read ${text.length} characters');
          if (text.length > 100000) text = '${text.substring(0, 100000)}\n… (file cut to 100000 characters)';
          return text;
        });

      case 'write_file':
        final h = _find(a['server']);
        final path = (a['path'] ?? '').toString();
        final content = (a['content'] ?? '').toString();
        await _approve(h, 'Write a file', '$path  (${content.length} characters)');
        final tab = await _tab(h);
        return _shown(tab, (e) async {
          e.begin('writes a file', path);
          await tab.files.writeText(path, content);
          e.end('saved ${content.length} characters');
          return 'Saved $path (${content.length} characters).';
        });

      case 'list_dir':
        final h = _find(a['server']);
        final path = (a['path'] ?? '').toString();
        await _approve(h, 'List a folder', path.isEmpty ? 'home folder' : path);
        final tab = await _tab(h);
        return _shown(tab, (e) async {
          e.begin('lists a folder', path.isEmpty ? '~' : path);
          final dir = path.isEmpty ? await tab.files.homeDir() : path;
          final items = await tab.files.list(dir);
          e.end('${items.length} items');
          return '$dir\n${items.map((e) => '${e.isDir ? 'd' : '-'} ${e.perms}  ${e.isDir ? '' : '${e.size} '}${e.name}').join('\n')}';
        });

      case 'server_status':
        final h = _find(a['server']);
        await _approve(h, 'Check server status', 'uptime, memory, disk, Docker');
        final tab = await _tab(h);
        return _shown(tab, (e) async {
          e.begin('checks server status', 'uptime, memory, disk, top processes, Docker');
          final r = await _exec(
              tab,
              'echo "== uptime"; uptime; echo "== memory"; free -h; echo "== disk"; df -h -x tmpfs -x devtmpfs 2>/dev/null || df -h; '
              'echo "== top processes"; ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -8; '
              'if command -v docker >/dev/null 2>&1; then echo "== docker"; docker ps --format "{{.Names}}  {{.Status}}" 2>/dev/null || sudo -n docker ps --format "{{.Names}}  {{.Status}}" 2>/dev/null; fi',
              60,
              e);
          return r.$2;
        });
    }
    throw _Fail('Unknown tool $tool');
  }

  Future<void> _approve(HostConfig h, String action, String detail) async {
    final until = _allowedUntil[h.id];
    final always = Store.I.settings.claudeAlways;
    var ok = always.contains(h.id) || (until != null && DateTime.now().isBefore(until));
    if (!ok) {
      final ask = approver;
      final d = ask == null ? ClaudeDecision.deny : await ask(ClaudeRequest(h.name, action, detail));
      if (d == ClaudeDecision.always) {
        always.add(h.id);
        unawaited(Store.I.saveSettings().catchError((_) {}));
      }
      if (d == ClaudeDecision.fifteenMinutes) {
        _allowedUntil[h.id] = DateTime.now().add(const Duration(minutes: 15));
      }
      ok = d != ClaudeDecision.deny;
    }
    activity.value = [ClaudeActivity(h.name, action, detail, ok), ...activity.value.take(49)];
    if (!ok) throw const _Fail('The user did not allow this in Phoenicx SSH.');
    notify?.call('Claude · $action on ${h.name}');
  }

  final Map<SshTab, Future<void>> _busy = {};

  /// Runs [job] with the tab shown and Claude's work echoed in it, one job at
  /// a time per tab so outputs don't mix.
  Future<String> _shown(SshTab tab, Future<String> Function(_Echo e) job) async {
    final prev = _busy[tab] ?? Future.value();
    final done = Completer<void>();
    _busy[tab] = done.future;
    try {
      await prev;
      final i = Sessions.I.tabs.indexOf(tab);
      if (i >= 0 && Sessions.I.selected != i) Sessions.I.select(i);
      final e = _Echo(tab);
      try {
        return await job(e);
      } catch (err) {
        e.end('failed: $err', ok: false);
        rethrow;
      }
    } finally {
      done.complete();
      if (_busy[tab] == done.future) _busy.remove(tab);
    }
  }

  /// Runs [cmd] on its own channel, streaming the output to the screen.
  /// Returns (exit code, output).
  Future<(int, String)> _exec(SshTab tab, String cmd, int secs, _Echo e) async {
    final session = await tab.client!.execute(cmd);
    final out = StringBuffer();
    void feed(String s) {
      out.write(s);
      e.out(s);
    }

    final a = session.stdout.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true)).forEach(feed);
    final b = session.stderr.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true)).forEach(feed);
    var timedOut = false;
    try {
      await Future.wait([a, b, session.done]).timeout(Duration(seconds: secs));
    } on TimeoutException {
      timedOut = true;
      session.close();
    }
    if (timedOut) {
      e.end('stopped after $secs s', ok: false);
      return (-1, '$out\n(stopped after $secs s: the command was still running)');
    }
    final code = session.exitCode ?? 0;
    e.end('exit code $code', ok: code == 0);
    return (code, out.toString());
  }

  /// A connected tab for [h]: an open one, or a new tab (visible to the user).
  Future<SshTab> _tab(HostConfig h) async {
    SshTab? t;
    for (final x in Sessions.I.tabs) {
      if (x.host.id == h.id && x.status == TabStatus.connected) t = x;
    }
    t ??= Sessions.I.tabs.where((x) => x.host.id == h.id && x.isLive).firstOrNull;
    t ??= Sessions.I.open(h);
    final end = DateTime.now().add(const Duration(seconds: 40));
    while (t.status != TabStatus.connected || t.client == null) {
      if (t.status == TabStatus.failed || t.status == TabStatus.ended) {
        throw _Fail('Could not connect to ${h.name}: ${t.message ?? 'connection failed'}');
      }
      if (DateTime.now().isAfter(end)) throw _Fail('Timed out connecting to ${h.name}.');
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return t;
  }
}

/// Shows what Claude does in the server's terminal tab, in Claude's colour.
/// Written only to the screen (nothing is typed into the shell). Skipped while
/// a full-screen program (vim, htop, …) is open there.
class _Echo {
  final SshTab t;
  final bool on;
  String _prompt = '';
  int _shownChars = 0;
  _Echo(this.t) : on = !t.terminal.isUsingAltBuffer;

  static String _crlf(String s) => s.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');

  void begin(String what, String detail) {
    if (!on) return;
    final b = t.terminal.buffer;
    _prompt = b.currentLine.getText(0, b.cursorX);
    t.terminal.write('\r\x1b[2K\x1b[38;2;217;119;87m\u2733 Claude\x1b[0m \x1b[2m$what\x1b[0m\r\n'
        '\x1b[1;38;2;242;166;90m${_crlf(detail)}\x1b[0m\r\n');
  }

  void out(String s) {
    if (!on || _shownChars > 200000) return;
    _shownChars += s.length;
    t.terminal.write(_crlf(s));
    if (_shownChars > 200000) t.terminal.write('\r\n\x1b[2m… (more output, sent to Claude)\x1b[0m\r\n');
  }

  void end(String note, {bool ok = true}) {
    if (!on) return;
    final b = t.terminal.buffer;
    final atStart = b.cursorX == 0;
    final c = ok ? '38;2;76;195;138' : '38;2;248;113;113';
    t.terminal.write('${atStart ? '' : '\r\n'}\x1b[${c}m\u2733 $note\x1b[0m\r\n$_prompt');
  }
}

class _Fail implements Exception {
  final String message;
  const _Fail(this.message);
  @override
  String toString() => message;
}
