// phoenicx-mcp: the MCP server that Claude Desktop starts.
//
// It speaks MCP (JSON-RPC over stdin/stdout) and forwards every tool call to
// the running Phoenicx SSH app on 127.0.0.1, which asks the user for
// permission, runs it with its saved logins, and returns only the output.
// No passwords or keys are ever read or sent by this program.
//
// Build: dart compile exe tool/phoenicx_mcp.dart -o phoenicx-mcp.exe
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const _version = '1.0.0';

String get _infoPath {
  final o = Platform.environment['PHOENICX_MCP_INFO'];
  if (o != null && o.isNotEmpty) return o;
  if (Platform.isWindows) return '${Platform.environment['APPDATA']}\\PhoenicxSSH\\mcp.json';
  return '${Platform.environment['HOME']}/.config/phoenicx-ssh/mcp.json';
}

const _server = {
  'type': 'string',
  'description': 'Server name exactly as saved in Phoenicx SSH (see list_servers).',
};

final _tools = [
  {
    'name': 'list_servers',
    'description': 'List the servers saved in Phoenicx SSH (name, user@host:port, whether connected). '
        'Logins stay inside Phoenicx SSH and are never shown.',
    'inputSchema': {'type': 'object', 'properties': {}},
  },
  {
    'name': 'run_command',
    'description': 'Run a shell command on a saved server and return its exit code and output. '
        'The user approves each request in Phoenicx SSH. Commands run non-interactively '
        '(no prompts; use flags like -y). Avoid commands that never end (use timeout_seconds).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'server': _server,
        'command': {'type': 'string', 'description': 'The shell command to run (bash/sh).'},
        'timeout_seconds': {'type': 'integer', 'description': 'Give up after this many seconds (5-600, default 60).'},
      },
      'required': ['server', 'command'],
    },
  },
  {
    'name': 'read_file',
    'description': 'Read a text file on a saved server (up to 1 MB) using SFTP.',
    'inputSchema': {
      'type': 'object',
      'properties': {'server': _server, 'path': {'type': 'string', 'description': 'Absolute path of the file.'}},
      'required': ['server', 'path'],
    },
  },
  {
    'name': 'write_file',
    'description': 'Create or replace a text file on a saved server using SFTP. Read it first and keep '
        'everything you are not changing.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'server': _server,
        'path': {'type': 'string', 'description': 'Absolute path of the file.'},
        'content': {'type': 'string', 'description': 'The full new content of the file.'},
      },
      'required': ['server', 'path', 'content'],
    },
  },
  {
    'name': 'list_dir',
    'description': 'List a folder on a saved server (empty path = home folder).',
    'inputSchema': {
      'type': 'object',
      'properties': {'server': _server, 'path': {'type': 'string', 'description': 'Absolute folder path.'}},
      'required': ['server'],
    },
  },
  {
    'name': 'server_status',
    'description': 'Quick health check of a saved server: uptime and load, memory, disks, top processes, Docker containers.',
    'inputSchema': {
      'type': 'object',
      'properties': {'server': _server},
      'required': ['server'],
    },
  },
];

Future<Map<String, dynamic>> _callApp(String tool, Map<String, dynamic> args) async {
  final f = File(_infoPath);
  if (!f.existsSync()) {
    return {
      'ok': false,
      'error': 'Phoenicx SSH is not running, or Claude access is off. Open Phoenicx SSH and turn on '
          'Settings > Claude access, then try again.',
    };
  }
  final info = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final req = await client.post('127.0.0.1', info['port'] as int, '/call');
    req.headers.set('authorization', 'Bearer ${info['token']}');
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'tool': tool, 'args': args}));
    final res = await req.close();
    final body = await utf8.decoder.bind(res).join();
    return jsonDecode(body) as Map<String, dynamic>;
  } on SocketException {
    return {
      'ok': false,
      'error': 'Could not reach Phoenicx SSH. Open it and make sure Settings > Claude access is on.',
    };
  } finally {
    client.close(force: true);
  }
}

void _send(Map<String, dynamic> m) {
  stdout.writeln(jsonEncode(m));
}

Future<void> _handle(Map<String, dynamic> msg) async {
  final id = msg['id'];
  final method = msg['method'] as String?;
  final params = (msg['params'] as Map?)?.cast<String, dynamic>() ?? {};
  if (method == null) return; // a response; we never send requests
  if (id == null) return; // notification (e.g. notifications/initialized)
  switch (method) {
    case 'initialize':
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'protocolVersion': params['protocolVersion'] ?? '2025-06-18',
          'capabilities': {'tools': {}},
          'serverInfo': {'name': 'phoenicx-ssh', 'version': _version},
          'instructions': 'Phoenicx SSH runs commands and edits files on the user\'s own servers. '
              'Start with list_servers. Every request needs the user\'s approval in the Phoenicx SSH '
              'window, so explain what you are about to do and why. Prefer read-only checks first.',
        },
      });
    case 'ping':
      _send({'jsonrpc': '2.0', 'id': id, 'result': {}});
    case 'tools/list':
      _send({'jsonrpc': '2.0', 'id': id, 'result': {'tools': _tools}});
    case 'tools/call':
      final name = params['name'] as String? ?? '';
      final args = (params['arguments'] as Map?)?.cast<String, dynamic>() ?? {};
      Map<String, dynamic> r;
      try {
        r = await _callApp(name, args);
      } catch (e) {
        r = {'ok': false, 'error': e.toString()};
      }
      final ok = r['ok'] == true;
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'content': [
            {'type': 'text', 'text': ok ? (r['text'] ?? '') : (r['error'] ?? 'Failed')}
          ],
          'isError': !ok,
        },
      });
    default:
      _send({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32601, 'message': 'Method not found: $method'},
      });
  }
}

Future<void> main(List<String> argv) async {
  if (argv.contains('--version')) {
    stdout.writeln('phoenicx-mcp $_version');
    return;
  }
  final pending = <Future<void>>[];
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      _send({'jsonrpc': '2.0', 'id': null, 'error': {'code': -32700, 'message': 'Parse error'}});
      continue;
    }
    // Calls run side by side so a long command doesn't block ping.
    pending.add(_handle(msg));
  }
  await Future.wait(pending);
}
