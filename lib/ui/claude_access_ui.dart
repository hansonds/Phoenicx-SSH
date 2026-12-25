import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/claude_access.dart';
import '../services/store.dart';
import '../theme.dart';

/// Connects the approval dialog and notes to the app's navigator, and starts
/// Claude access if the user turned it on before.
void setupClaudeAccess(GlobalKey<NavigatorState> navKey) {
  if (!ClaudeAccess.supported) return;
  final ca = ClaudeAccess.I;
  ca.approver = (r) async {
    final ctx = navKey.currentContext;
    if (ctx == null) return ClaudeDecision.deny;
    final d = await showDialog<ClaudeDecision>(
      context: ctx,
      barrierDismissible: false,
      builder: (c) => _ApproveDialog(r),
    );
    return d ?? ClaudeDecision.deny;
  };
  ca.notify = (m) {
    final ctx = navKey.currentContext;
    if (ctx == null) return;
    ScaffoldMessenger.maybeOf(ctx)
        ?.showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 2)));
  };
  if (Store.I.settings.claudeAccess && !ClaudeAccess.isStoreInstall) {
    ca.start().catchError((_) {});
  }
}

class _ApproveDialog extends StatelessWidget {
  final ClaudeRequest r;
  const _ApproveDialog(this.r);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(color: const Color(0xFFD97757), borderRadius: BorderRadius.circular(8)),
          child: const Icon(Icons.auto_awesome, size: 18, color: Colors.white),
        ),
        const SizedBox(width: 10),
        const Expanded(child: Text('Claude wants to…')),
      ]),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${r.action} on ${r.serverName}', style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxHeight: 240),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF0B0E14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: PX.line),
            ),
            child: SingleChildScrollView(
              child: SelectableText(r.detail, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
            ),
          ),
          const SizedBox(height: 10),
          const Text('Only the result goes back to Claude. Your passwords and keys stay in Phoenicx SSH.',
              style: TextStyle(fontSize: 12, color: PX.muted)),
        ]),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, ClaudeDecision.deny),
          child: const Text('Deny'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, ClaudeDecision.always),
          child: Text('Always allow on ${r.serverName}'),
        ),
        OutlinedButton(
          onPressed: () => Navigator.pop(context, ClaudeDecision.fifteenMinutes),
          child: const Text('Allow for 15 min'),
        ),
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, ClaudeDecision.once),
          child: const Text('Allow once'),
        ),
      ],
    );
  }
}

/// Settings section.
class ClaudeAccessTiles extends StatefulWidget {
  const ClaudeAccessTiles({super.key});

  @override
  State<ClaudeAccessTiles> createState() => _ClaudeAccessTilesState();
}

class _ClaudeAccessTilesState extends State<ClaudeAccessTiles> {
  final s = Store.I.settings;
  final ca = ClaudeAccess.I;

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> _toggle(bool v) async {
    s.claudeAccess = v;
    await Store.I.saveSettings();
    try {
      if (v) {
        await ca.start();
      } else {
        await ca.stop();
      }
    } catch (e) {
      _snack('Could not start Claude access: $e');
    }
    setState(() {});
  }

  Map<String, dynamic> get _entry => {'command': ClaudeAccess.bridgePath, 'args': <String>[]};

  String get _configText => const JsonEncoder.withIndent('  ').convert({
        'mcpServers': {'phoenicx-ssh': _entry}
      });

  /// Claude Desktop config files that exist (or the standard one to create).
  List<File> _configFiles() {
    final out = <File>[];
    final appData = Platform.environment['APPDATA'];
    final local = Platform.environment['LOCALAPPDATA'];
    if (Platform.isWindows) {
      if (local != null) {
        final pk = Directory('$local\\Packages');
        if (pk.existsSync()) {
          for (final d in pk.listSync().whereType<Directory>()) {
            final n = d.path.split('\\').last;
            if (n.startsWith('Claude_')) {
              out.add(File('${d.path}\\LocalCache\\Roaming\\Claude\\claude_desktop_config.json'));
            }
          }
        }
      }
      if (appData != null) out.add(File('$appData\\Claude\\claude_desktop_config.json'));
    } else if (Platform.isMacOS) {
      out.add(File('${Platform.environment['HOME']}/Library/Application Support/Claude/claude_desktop_config.json'));
    } else {
      out.add(File('${Platform.environment['HOME']}/.config/Claude/claude_desktop_config.json'));
    }
    return out;
  }

  Future<void> _addToClaudeDesktop() async {
    if (!File(ClaudeAccess.bridgePath).existsSync()) {
      _snack('phoenicx-mcp is missing next to the app. Reinstall Phoenicx SSH from GitHub.');
      return;
    }
    final written = <String>[];
    for (final f in _configFiles()) {
      // Only the packaged-Claude folders that Claude itself created, plus the standard one.
      if (!f.parent.existsSync() && !f.path.contains(r'\Packages\')) {
        await f.parent.create(recursive: true);
      }
      if (!f.parent.existsSync()) continue;
      Map<String, dynamic> cfg = {};
      if (f.existsSync()) {
        try {
          cfg = Map<String, dynamic>.from(jsonDecode(await f.readAsString()) as Map);
        } catch (_) {
          _snack('Claude Desktop\'s config file has an error, so it was not changed. Use "Copy setup" instead.');
          return;
        }
        await File('${f.path}.bak').writeAsString(await f.readAsString());
      }
      final servers = Map<String, dynamic>.from(cfg['mcpServers'] as Map? ?? {});
      servers['phoenicx-ssh'] = _entry;
      cfg['mcpServers'] = servers;
      await f.writeAsString(const JsonEncoder.withIndent('  ').convert(cfg));
      written.add(f.path);
    }
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Added to Claude Desktop'),
        content: Text(
          'Quit Claude Desktop completely (right-click its tray icon → Quit) and open it again. '
          'Then ask Claude something like "Check the disk space on my Oracle server".\n\n'
          'Keep Phoenicx SSH open while Claude works: it asks you before every action.\n\n'
          'Changed: ${written.join('\n')}',
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ClaudeAccess.isStoreInstall) {
      return const ListTile(
        leading: Icon(Icons.auto_awesome, color: Color(0xFFD97757)),
        title: Text('Not available in the Microsoft Store version'),
        subtitle: Text(
            'Windows doesn\'t let Claude Desktop start programs inside Store apps. Use the installer or portable '
            'version from GitHub (phoenicx.org) for Claude access.',
            style: TextStyle(color: PX.muted)),
      );
    }
    return ValueListenableBuilder<bool>(
      valueListenable: ca.running,
      builder: (context, on, _) => Column(children: [
        SwitchListTile(
          secondary: const Icon(Icons.auto_awesome, color: Color(0xFFD97757)),
          title: const Text('Let Claude use Phoenicx SSH'),
          subtitle: Text(
            on
                ? 'On. Claude Desktop can ask to run commands and edit files on your servers. You approve each request here.'
                : 'Off. Turn on to connect Claude Desktop (MCP). Your passwords and keys never leave this app.',
            style: const TextStyle(color: PX.muted),
          ),
          value: s.claudeAccess && on,
          onChanged: _toggle,
        ),
        ListTile(
          leading: const Icon(Icons.add_link_rounded, color: PX.accent),
          title: const Text('Add to Claude Desktop'),
          subtitle: const Text('Sets up Claude Desktop to use Phoenicx SSH (one time)', style: TextStyle(color: PX.muted)),
          onTap: _addToClaudeDesktop,
        ),
        ListTile(
          leading: const Icon(Icons.copy_rounded, color: PX.accent),
          title: const Text('Copy setup'),
          subtitle: const Text('For Claude Desktop → Settings → Developer → Edit Config, or other MCP apps',
              style: TextStyle(color: PX.muted)),
          onTap: () {
            Clipboard.setData(ClipboardData(text: _configText));
            _snack('Copied');
          },
        ),
        if (s.claudeAlways.isNotEmpty)
          ExpansionTile(
            leading: const Icon(Icons.verified_user_outlined, color: PX.accent),
            title: Text('Always allowed (${s.claudeAlways.length})'),
            subtitle: const Text('Claude acts on these servers without asking. Tap ✕ to ask again.',
                style: TextStyle(color: PX.muted)),
            children: [
              for (final id in List<String>.from(s.claudeAlways))
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.dns_outlined, size: 18),
                  title: Text(Store.I.hosts.value.where((h) => h.id == id).map((h) => h.name).firstOrNull ??
                      'Deleted server'),
                  trailing: IconButton(
                    tooltip: 'Ask every time',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () async {
                      s.claudeAlways.remove(id);
                      await Store.I.saveSettings();
                      setState(() {});
                    },
                  ),
                ),
            ],
          ),
        ValueListenableBuilder<List<ClaudeActivity>>(
          valueListenable: ca.activity,
          builder: (context, list, _) => list.isEmpty
              ? const SizedBox.shrink()
              : ExpansionTile(
                  leading: const Icon(Icons.history_rounded, color: PX.muted),
                  title: Text('Recent Claude activity (${list.length})'),
                  children: [
                    for (final a in list.take(20))
                      ListTile(
                        dense: true,
                        leading: Icon(a.allowed ? Icons.check_circle_outline : Icons.block,
                            size: 18, color: a.allowed ? PX.green : PX.red),
                        title: Text('${a.action} · ${a.serverName}'),
                        subtitle: Text(a.detail,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: PX.muted)),
                        trailing: Text(
                            '${a.at.hour.toString().padLeft(2, '0')}:${a.at.minute.toString().padLeft(2, '0')}',
                            style: const TextStyle(fontSize: 11, color: PX.muted)),
                      ),
                  ],
                ),
        ),
      ]),
    );
  }
}
