// Claude access (MCP) end to end: the real connector (tool/phoenicx_mcp.dart)
// is started like Claude Desktop starts it, and drives the app's loopback
// server against a real SSH server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:phoenicx_ssh/models.dart';
import 'package:phoenicx_ssh/services/claude_access.dart';
import 'package:phoenicx_ssh/services/session.dart';

final env = Platform.environment;
final port = int.tryParse(env['SSH_PORT'] ?? '') ?? 0;
final keyDir = env['KEY_DIR'] ?? '';

void main() {
  final skip = port == 0 ? 'SSH_PORT not set' : null;

  test('Claude connector runs commands only when allowed, never sees the key', () async {
    final key = File('$keyDir/id_ed25519').readAsStringSync();
    final h = HostConfig(
      name: 'ci-server',
      host: env['SSH_HOST'] ?? '127.0.0.1',
      port: port,
      username: env['SSH_USER'] ?? 'runner',
      auth: AuthType.key,
      privateKey: key,
    );
    final info = '${Directory.systemTemp.createTempSync('phxmcp').path}/mcp.json';
    final ca = ClaudeAccess.I;
    ca.hostsOverride = [h];
    var allow = ClaudeDecision.once;
    final asked = <String>[];
    ca.approver = (r) async {
      asked.add('${r.action}|${r.detail}');
      return allow;
    };
    await ca.start(infoPath: info);
    expect(File(info).existsSync(), isTrue);

    final p = await Process.start('dart', ['run', 'tool/phoenicx_mcp.dart'],
        environment: {'PHOENICX_MCP_INFO': info});
    final replies = <int, Map<String, dynamic>>{};
    p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
      final m = jsonDecode(l) as Map<String, dynamic>;
      if (m['id'] != null) replies[m['id'] as int] = m;
    });
    p.stderr.transform(utf8.decoder).listen((e) => print('bridge: $e'));
    var id = 0;
    Future<Map<String, dynamic>> rpc(String method, [Map<String, dynamic>? params]) async {
      final my = ++id;
      p.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'id': my, 'method': method, 'params': params ?? {}}));
      final end = DateTime.now().add(const Duration(seconds: 90));
      while (!replies.containsKey(my)) {
        if (DateTime.now().isAfter(end)) fail('no reply to $method');
        await Future.delayed(const Duration(milliseconds: 100));
      }
      return replies[my]!;
    }

    Future<String> tool(String name, Map<String, dynamic> args) async {
      final r = await rpc('tools/call', {'name': name, 'arguments': args});
      final res = r['result'] as Map<String, dynamic>;
      final text = (res['content'] as List).map((c) => c['text']).join();
      return (res['isError'] == true ? 'ERROR: ' : '') + text;
    }

    final init = await rpc('initialize', {'protocolVersion': '2025-06-18'});
    expect(init['result']['serverInfo']['name'], 'phoenicx-ssh');
    p.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}));

    final tools = await rpc('tools/list');
    final names = (tools['result']['tools'] as List).map((t) => t['name']).toSet();
    expect(names, containsAll(['list_servers', 'run_command', 'read_file', 'write_file', 'list_dir', 'server_status']));

    final list = await tool('list_servers', {});
    print(list);
    expect(list, contains('ci-server'));

    final run = await tool('run_command', {'server': 'ci-server', 'command': 'echo MCP_OK; exit 3'});
    print(run);
    expect(run, contains('MCP_OK'));
    expect(run, contains('exit code 3'));
    expect(asked.first, 'Run a command|echo MCP_OK; exit 3');

    // What Claude did is shown in the server's tab.
    final shown = Sessions.I.tabs.firstWhere((t) => t.host.name == 'ci-server').terminal.buffer.getText();
    print('--- tab screen ---\n$shown');
    expect(shown, contains('Claude'));
    expect(shown, contains('\$ echo MCP_OK; exit 3'));
    expect(shown, contains('exit code 3'));

    final w = await tool('write_file', {'server': 'ci', 'path': '/tmp/phx_mcp.txt', 'content': 'hello from claude\n'});
    expect(w, isNot(startsWith('ERROR')));
    expect(await tool('read_file', {'server': 'ci', 'path': '/tmp/phx_mcp.txt'}), contains('hello from claude'));
    expect(await tool('list_dir', {'server': 'ci', 'path': '/tmp'}), contains('phx_mcp.txt'));
    expect(await tool('server_status', {'server': 'ci'}), contains('== disk'));

    allow = ClaudeDecision.deny;
    final denied = await tool('run_command', {'server': 'ci', 'command': 'touch /tmp/should_not_exist'});
    print(denied);
    expect(denied, startsWith('ERROR'));
    expect(denied, contains('did not allow'));
    expect(File('/tmp/should_not_exist').existsSync(), isFalse);

    // "Always allow": asked once, then never again for that server.
    allow = ClaudeDecision.always;
    expect(await tool('run_command', {'server': 'ci', 'command': 'echo A1'}), contains('A1'));
    allow = ClaudeDecision.deny;
    final n = asked.length;
    expect(await tool('run_command', {'server': 'ci', 'command': 'echo A2'}), contains('A2'));
    expect(asked.length, n);

    // Wrong token is refused.
    final c = HttpClient();
    final info2 = jsonDecode(File(info).readAsStringSync());
    final rq = await c.post('127.0.0.1', info2['port'] as int, '/call');
    rq.headers.set('Authorization', 'Bearer wrong');
    rq.write(jsonEncode({'tool': 'list_servers', 'args': {}}));
    final rs = await rq.close();
    expect(rs.statusCode, 401);
    c.close(force: true);

    // Nothing Claude received contains the private key.
    final all = replies.values.map(jsonEncode).join();
    final keyBody = key.split('\n').where((l) => l.length > 40).first;
    expect(all.contains(keyBody), isFalse);
    expect(ca.activity.value.where((a) => !a.allowed).length, 1);

    p.kill();
    await ca.stop();
    expect(File(info).existsSync(), isFalse);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 4)));
}
