import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../services/debug_log.dart';
import '../services/session.dart';
import '../services/store.dart';
import '../theme.dart';
import 'commands_panel.dart';
import 'files_panel.dart';
import 'monitor_panel.dart';

class TerminalPage extends StatefulWidget {
  final SshTab tab;
  final bool active;
  const TerminalPage({super.key, required this.tab, required this.active});

  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

/// Lets the automated tests open the Commands and Files panels.
final commandsRequest = ValueNotifier<int>(0);
final filesRequest = ValueNotifier<int>(0);

class _TerminalPageState extends State<TerminalPage> {
  final _focus = FocusNode();
  SshTab get tab => widget.tab;
  bool get _touch => Platform.isAndroid;

  @override
  void initState() {
    super.initState();
    if (widget.active) _grabFocus();
    commandsRequest.addListener(_onCommandsRequest);
    filesRequest.addListener(_onFilesRequest);
  }

  void _onFilesRequest() {
    if (mounted && widget.active) _openFiles();
  }

  void _onCommandsRequest() {
    if (mounted && widget.active) _openCommands();
  }

  void _openCommands() {
    tab.setMonitorExpanded(false);
    showCommands(context, tab, wide: Layout.wide(context), afterPaste: _grabFocus);
  }

  @override
  void didUpdateWidget(covariant TerminalPage old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) _grabFocus();
  }

  /// Explicitly request focus (not just autofocus) so the keyboard input
  /// connection is opened and typing reaches the terminal.
  void _grabFocus() {
    if (_touch) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    commandsRequest.removeListener(_onCommandsRequest);
    filesRequest.removeListener(_onFilesRequest);
    _focus.dispose();
    super.dispose();
  }

  /// Windows: like PuTTY, finishing a mouse selection copies it right away
  /// (no pop-up menu). The highlight stays until you click elsewhere.
  String? _lastAutoCopied;
  void _onPointerUp(PointerUpEvent e) {
    if (_touch) return;
    Future.delayed(const Duration(milliseconds: 60), () async {
      if (!mounted) return;
      final sel = tab.controller.selection;
      if (sel == null || sel.isCollapsed) {
        _lastAutoCopied = null;
        return;
      }
      final text = tab.terminal.buffer.getText(sel).trimRight();
      if (text.isEmpty || text == _lastAutoCopied) return;
      _lastAutoCopied = text;
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(
            content: Text('Copied - right-click to paste'),
            duration: Duration(milliseconds: 900),
            behavior: SnackBarBehavior.floating,
            width: 260,
          ));
      }
    });
  }

  /// Desktop shortcuts like Windows Terminal: Ctrl+C copies when text is
  /// selected (otherwise it is sent as normal Ctrl+C), Ctrl+V pastes.
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent e) {
    if (DebugLog.on) {
      final k = HardwareKeyboard.instance;
      DebugLog.log('key ${e.runtimeType} ${e.logicalKey.debugName} phys=${e.physicalKey.debugName} '
          'ctrl=${k.isControlPressed} shift=${k.isShiftPressed} alt=${k.isAltPressed} '
          'char=${e.character?.codeUnits}');
    }
    if (_touch || e is! KeyDownEvent) return KeyEventResult.ignored;
    final hw = HardwareKeyboard.instance;
    if (!hw.isControlPressed || hw.isShiftPressed || hw.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyC) {
      final sel = tab.controller.selection;
      if (sel != null && !sel.isCollapsed) {
        _copy();
        return KeyEventResult.handled;
      }
    } else if (e.logicalKey == LogicalKeyboardKey.keyV && Store.I.settings.ctrlVPaste) {
      _paste();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _copy() async {
    final sel = tab.controller.selection;
    if (sel == null) return;
    final text = tab.terminal.buffer.getText(sel);
    await Clipboard.setData(ClipboardData(text: text));
    tab.controller.clearSelection();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Copied'), duration: Duration(milliseconds: 900)),
      );
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    tab.terminal.paste(text);
    _grabFocus();
  }

  double get _fs => Store.I.settings.terminalFontSize;

  void _setFontSize(double v, {bool save = true}) {
    Store.I.settings.terminalFontSize = v.clamp(6.0, 32.0).toDouble();
    if (save) Store.I.saveSettings();
    setState(() {});
  }

  void _fontSize(double delta) => _setFontSize(_fs + delta);

  // ---- Pinch to zoom (Android). Uses a raw Listener so it never fights the
  // terminal's own scroll / selection gestures.
  final Map<int, Offset> _pointers = {};
  double? _pinchStartDist, _pinchStartSize;

  void _ptrDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2) {
      final p = _pointers.values.toList();
      _pinchStartDist = (p[0] - p[1]).distance;
      _pinchStartSize = _fs;
    }
  }

  void _ptrMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2 && _pinchStartDist != null && _pinchStartDist! > 20) {
      final p = _pointers.values.toList();
      final scale = (p[0] - p[1]).distance / _pinchStartDist!;
      final target = (_pinchStartSize! * scale * 2).roundToDouble() / 2; // 0.5 steps
      if ((target - _fs).abs() >= 0.5) _setFontSize(target, save: false);
    }
  }

  void _ptrEnd(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length < 2 && _pinchStartDist != null) {
      _pinchStartDist = null;
      Store.I.saveSettings();
    }
  }

  void _selectAll() {
    final b = tab.terminal.buffer;
    tab.controller.setSelection(
      b.createAnchor(0, 0),
      b.createAnchor(tab.terminal.viewWidth, b.height - 1),
    );
  }

  Future<void> _copyAll() async {
    await Clipboard.setData(ClipboardData(text: tab.terminal.buffer.getText().trimRight()));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Whole screen copied'), duration: Duration(milliseconds: 900)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: tab,
      builder: (context, _) {
        final wide = Layout.wide(context);
        final showMonitor = tab.monitorVisible;
        final term = _terminalArea();
        Widget body;
        if (wide && showMonitor && tab.monitorExpanded) {
          body = MonitorPanel(tab: tab);
        } else if (wide) {
          body = Row(children: [
            Expanded(child: term),
            if (showMonitor) ...[
              const VerticalDivider(width: 1),
              SizedBox(width: 440, child: MonitorPanel(tab: tab)),
            ],
          ]);
        } else {
          body = showMonitor ? MonitorPanel(tab: tab) : term;
        }
        return Column(children: [
          // The toolbar is one fixed-height row: keep its labels at normal size
          // even with a large system font, so every button stays on screen.
          MediaQuery.withClampedTextScaling(maxScaleFactor: 1.0, child: _toolbar(wide)),
          const Divider(height: 1),
          Expanded(child: body),
          if (_touch && !(showMonitor && (!wide || tab.monitorExpanded)))
            _ExtraKeys(tab: tab, onPaste: _paste),
        ]);
      },
    );
  }

  Widget _terminalArea() {
    final settings = Store.I.settings;
    return Stack(children: [
      Positioned.fill(
        child: Container(
          color: PX.terminal.background,
          child: Listener(
           onPointerUp: (e) {
             _onPointerUp(e);
             _ptrEnd(e);
           },
           onPointerDown: _touch ? _ptrDown : null,
           onPointerMove: _touch ? _ptrMove : null,
           onPointerCancel: _ptrEnd,
           child: TerminalView(
            tab.terminal,
            controller: tab.controller,
            focusNode: _focus,
            autofocus: false,
            enableSuggestions: false,
            // The library's pop-up dims the whole app; we show our own bar.
            showToolbar: false,
            theme: PX.terminal,
            textStyle: TerminalStyle(fontSize: _fs),
            padding: const EdgeInsets.all(6),
            keyboardType: TextInputType.visiblePassword,
            deleteDetection: _touch,
            shortcuts: const {
              SingleActivator(LogicalKeyboardKey.keyC, control: true, shift: true):
                  CopySelectionTextIntent.copy,
              SingleActivator(LogicalKeyboardKey.keyV, control: true, shift: true):
                  PasteTextIntent(SelectionChangedCause.keyboard),
              SingleActivator(LogicalKeyboardKey.insert, shift: true):
                  PasteTextIntent(SelectionChangedCause.keyboard),
            },
            onKeyEvent: _onKeyEvent,
            onSecondaryTapDown: (details, offset) async {
              // PuTTY style: selecting copies, right-click pastes.
              if (!settings.rightClickPaste) return;
              await _paste();
            },
           ),
          ),
        ),
      ),
      if (tab.status != TabStatus.connected) Positioned(left: 0, right: 0, bottom: 0, child: _statusBanner()),
      if (_touch)
        Positioned(
          top: 8,
          right: 8,
          child: AnimatedBuilder(
            animation: tab.controller,
            builder: (context, _) =>
                tab.controller.selection == null ? const SizedBox.shrink() : _selectionBar(),
          ),
        ),
    ]);
  }

  /// Small floating bar shown while text is selected on a touch screen.
  Widget _selectionBar() {
    Widget b(IconData i, String label, VoidCallback onTap) => InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(i, size: 18, color: PX.accent2),
              const SizedBox(width: 5),
              Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            ]),
          ),
        );
    return Material(
      color: PX.surface2,
      elevation: 6,
      borderRadius: BorderRadius.circular(12),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        b(Icons.content_copy, 'Copy', _copy),
        b(Icons.select_all, 'All', _selectAll),
        b(Icons.content_paste, 'Paste', () {
          tab.controller.clearSelection();
          _paste();
        }),
        IconButton(
          visualDensity: VisualDensity.compact,
          iconSize: 18,
          tooltip: 'Clear selection',
          onPressed: tab.controller.clearSelection,
          icon: const Icon(Icons.close),
        ),
      ]),
    );
  }

  Widget _statusBanner() {
    final s = tab.status;
    String text;
    IconData icon;
    Color color;
    switch (s) {
      case TabStatus.connecting:
        text = 'Connecting to ${tab.host.address}...';
        icon = Icons.sync;
        color = PX.accent2;
      case TabStatus.reconnecting:
        text = tab.retryIn > 0
            ? '${tab.message ?? 'Disconnected'} - retrying in ${tab.retryIn}s (attempt ${tab.attempt})'
            : 'Reconnecting...';
        icon = Icons.sync_problem;
        color = PX.yellow;
      case TabStatus.failed:
        text = tab.message ?? 'Could not connect';
        icon = Icons.error_outline;
        color = PX.red;
      case TabStatus.ended:
        text = tab.message ?? 'Session ended';
        icon = Icons.power_settings_new;
        color = PX.muted;
      case TabStatus.connected:
        return const SizedBox.shrink();
    }
    return Material(
      color: PX.surface.withValues(alpha: 0.96),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        child: Row(children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 12.5))),
          if (s != TabStatus.connecting)
            TextButton.icon(
              onPressed: tab.reconnectNow,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(s == TabStatus.reconnecting ? 'Now' : 'Reconnect'),
            ),
        ]),
      ),
    );
  }

  Widget _toolbar(bool wide) {
    final m = tab.monitor;
    final connected = tab.status == TabStatus.connected;
    return Container(
      height: 46,
      decoration: const BoxDecoration(
        color: PX.bg,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(children: [
        _dot(tab.status),
        const SizedBox(width: 6),
        Expanded(
          // Phones: the tab already shows the server name; keep room for buttons.
          child: (_touch && !wide)
              ? const SizedBox.shrink()
              : Text(
                  tab.remoteTitle?.isNotEmpty == true ? tab.remoteTitle! : tab.host.address,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5, color: PX.muted),
                ),
        ),
        if (connected)
          AnimatedBuilder(
            animation: m,
            builder: (context, _) => !m.hasData
                ? const SizedBox.shrink()
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    _mini('CPU', m.cpu, PX.accent),
                    // Narrow phones: leave room for the Files button.
                    if (wide || MediaQuery.sizeOf(context).width >= 400) _mini('RAM', m.memPerc, PX.blue),
                    if (wide) _netMini(m.rxRate, m.txRate),
                  ]),
          ),
        if (!_touch || wide) ...[
          _iconBtn(Icons.text_decrease, 'Smaller text', () => _fontSize(-1), color: PX.soft),
          _iconBtn(Icons.text_increase, 'Bigger text', () => _fontSize(1), color: PX.soft),
        ],
        // Phones copy via the selection bar, so the Commands button takes
        // the copy button's place there.
        if (!_touch || wide)
          _iconBtn(Icons.content_copy_rounded, 'Copy selection', _copy, color: Color(0xFF8FB3F7)),
        _iconBtn(Icons.content_paste_rounded, 'Paste', _paste, color: Color(0xFF7ED3A6)),
        _commandsBtn(wide),
        _filesBtn(wide),
        if (_touch && !wide)
          _iconBtn(Icons.keyboard_rounded, 'Keyboard', color: PX.soft, () {
            tab.setMonitorVisible(false);
            _focus.requestFocus();
            SystemChannels.textInput.invokeMethod('TextInput.show');
          }),
        if (wide && tab.monitorVisible)
          _iconBtn(
            tab.monitorExpanded ? Icons.close_fullscreen_rounded : Icons.open_in_full_rounded,
            tab.monitorExpanded ? 'Back to terminal + monitor' : 'Full-screen monitor',
            color: Color(0xFFF2A65A),
            () {
              tab.setMonitorExpanded(!tab.monitorExpanded);
              _grabFocus();
            },
          ),
        _monitorBtn(wide),
        PopupMenuButton<String>(
          tooltip: 'More',
          padding: EdgeInsets.zero,
          child: _btnFace(Icons.more_vert_rounded, PX.soft),
          onSelected: (v) {
            switch (v) {
              case 'smaller':
                _fontSize(-1);
              case 'bigger':
                _fontSize(1);
              case 'selectall':
                _selectAll();
              case 'copyall':
                _copyAll();
              case 'clear':
                tab.send('\x0c');
              case 'reconnect':
                tab.reconnectNow();
              case 'dup':
                Sessions.I.open(tab.host);
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'smaller', child: Text('Smaller text  (or pinch)')),
            const PopupMenuItem(value: 'bigger', child: Text('Bigger text  (or pinch)')),
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'selectall', child: Text('Select all')),
            const PopupMenuItem(value: 'copyall', child: Text('Copy whole screen')),
            const PopupMenuItem(value: 'clear', child: Text('Clear screen')),
            const PopupMenuItem(value: 'reconnect', child: Text('Reconnect')),
            const PopupMenuItem(value: 'dup', child: Text('Duplicate session')),
          ],
        ),
      ]),
    );
  }

  /// Coloured rounded button used across the toolbar.
  Widget _btnFace(IconData icon, Color color) => Container(
        width: 34,
        height: 32,
        margin: const EdgeInsets.symmetric(horizontal: 2.5),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          color: const Color(0xFF1A1D26),
          border: Border.all(color: const Color(0xFF2B2F3B)),
        ),
        child: Icon(icon, size: 18, color: color),
      );

  Widget _iconBtn(IconData icon, String tip, VoidCallback onTap, {Color color = PX.text}) => Tooltip(
        message: tip,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: _btnFace(icon, color),
        ),
      );

  /// Saved Linux commands: tap one to paste it.
  Widget _commandsBtn(bool wide) => Tooltip(
        message: 'Commands',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2.5),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: _openCommands,
            child: Container(
              height: 32,
              padding: EdgeInsets.symmetric(horizontal: wide ? 10 : 7),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: const Color(0xFF1A1D26),
                border: Border.all(color: const Color(0xFF2B2F3B)),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.bolt_rounded, size: 19, color: Color(0xFFF2C46D)),
                if (wide) ...[
                  const SizedBox(width: 5),
                  const Text('Commands',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PX.soft)),
                ],
              ]),
            ),
          ),
        ),
      );

  void _openFiles() {
    if (tab.status != TabStatus.connected) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not connected')));
      return;
    }
    showFiles(context, tab, wide: Layout.wide(context)).whenComplete(_grabFocus);
  }

  /// Upload / download files (SFTP). Shows a badge while transfers run.
  Widget _filesBtn(bool wide) => Tooltip(
        message: 'Files (upload / download)',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2.5),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: _openFiles,
            child: AnimatedBuilder(
              animation: tab.files,
              builder: (context, _) {
                final busy = tab.files.activeCount;
                return Container(
                  height: 32,
                  padding: EdgeInsets.symmetric(horizontal: wide ? 10 : 7),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: const Color(0xFF1A1D26),
                    border: Border.all(color: busy > 0 ? PX.neonBlue : const Color(0xFF2B2F3B)),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.folder_copy_rounded, size: 18, color: Color(0xFF8FB3F7)),
                    if (wide) ...[
                      const SizedBox(width: 5),
                      const Text('Files',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: PX.soft)),
                    ],
                    if (busy > 0) ...[
                      const SizedBox(width: 5),
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: PX.neonBlue,
                          backgroundColor: Color(0x334F8EF7), // faint full ring so it reads as progress
                        ),
                      ),
                    ],
                  ]),
                );
              },
            ),
          ),
        ),
      );

  /// The Monitor button stands out: bigger, gradient, glowing.
  Widget _monitorBtn(bool wide) {
    final on = tab.monitorVisible;
    final icon = on ? Icons.terminal_rounded : Icons.monitor_heart_rounded;
    final label = on ? (wide ? 'Hide monitor' : 'Terminal') : 'Monitor';
    return Tooltip(
      message: on ? (wide ? 'Hide monitor' : 'Show terminal') : 'Server monitor',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            tab.setMonitorVisible(!on);
            _grabFocus();
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            height: 34,
            padding: EdgeInsets.symmetric(horizontal: wide ? 12 : 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              gradient: on ? null : const LinearGradient(colors: PX.gBrand),
              color: on ? const Color(0xFF1A1D26) : null,
              border: on ? Border.all(color: PX.accent.withValues(alpha: 0.7)) : null,
              boxShadow: on
                  ? null
                  : [BoxShadow(color: PX.accent.withValues(alpha: 0.3), blurRadius: 10, spreadRadius: -3)],
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 20, color: on ? PX.accent2 : Colors.white),
              if (wide) ...[
                const SizedBox(width: 6),
                Text(label,
                    style: TextStyle(
                        fontSize: 12.5, fontWeight: FontWeight.w800, color: on ? PX.accent2 : Colors.white)),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _mini(String label, double v, Color c) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text.rich(
          TextSpan(children: [
            TextSpan(text: '$label ', style: const TextStyle(color: PX.muted)),
            TextSpan(text: '${v.toStringAsFixed(0)}%', style: TextStyle(color: c, fontWeight: FontWeight.w700)),
          ]),
          style: const TextStyle(fontSize: 11.5),
        ),
      );

  Widget _netMini(double rx, double tx) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Text('↓${fmtRate(rx)} ↑${fmtRate(tx)}',
            style: const TextStyle(fontSize: 11.5, color: PX.muted)),
      );
}

Widget _dot(TabStatus s) {
  final c = switch (s) {
    TabStatus.connected => PX.green,
    TabStatus.connecting || TabStatus.reconnecting => PX.yellow,
    TabStatus.failed => PX.red,
    TabStatus.ended => PX.muted,
  };
  return Container(width: 8, height: 8, decoration: BoxDecoration(color: c, shape: BoxShape.circle));
}

Widget statusDot(TabStatus s) => _dot(s);

/// Keys phones don't have. Row 1: Esc, Tab, Ctrl, Alt, arrows.
/// Row 2 (scrolls): one-tap shortcuts (^C ^X ^O ...), symbols, Home/End,
/// PgUp/PgDn, F1-F12. Long-press CTRL or ALT to lock it on.
class _ExtraKeys extends StatelessWidget {
  final SshTab tab;
  final VoidCallback onPaste;
  const _ExtraKeys({required this.tab, required this.onPaste});

  void _key(TerminalKey k) {
    final ctrl = tab.ctrlArmed, alt = tab.altArmed;
    if (!tab.ctrlLocked) tab.ctrlArmed = false;
    if (!tab.altLocked) tab.altArmed = false;
    tab.terminal.keyInput(k, ctrl: ctrl, alt: alt);
    tab.refresh();
    HapticFeedback.selectionClick();
  }

  void _raw(String s) {
    tab.sendRaw(s);
    HapticFeedback.selectionClick();
  }

  void _text(String s) {
    tab.terminal.textInput(s);
    HapticFeedback.selectionClick();
  }

  @override
  Widget build(BuildContext context) {
    Widget k(String label, VoidCallback onTap,
            {bool on = false, bool locked = false, VoidCallback? onLong, double? w, Color? fg}) =>
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: on ? (locked ? PX.accent2 : PX.accent) : PX.surface2,
            borderRadius: BorderRadius.circular(7),
            child: InkWell(
              borderRadius: BorderRadius.circular(7),
              onTap: onTap,
              onLongPress: onLong,
              child: SizedBox(
                width: w,
                height: 34,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: w == null ? 10 : 2),
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(label,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: on ? Colors.black : (fg ?? PX.text))),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

    Widget mod(String label, bool armed, bool locked, void Function(bool armed, bool locked) set) => k(
          w: double.infinity,
          locked ? '$label 🔒' : label,
          () {
            if (locked) {
              set(false, false);
            } else {
              set(!armed, false);
            }
            tab.refresh();
          },
          onLong: () {
            set(true, true);
            tab.refresh();
            HapticFeedback.mediumImpact();
          },
          on: armed,
          locked: locked,
        );

    final row1 = Row(children: [
      Expanded(flex: 4, child: k('ESC', () => _key(TerminalKey.escape), w: double.infinity)),
      Expanded(flex: 4, child: k('TAB', () => _key(TerminalKey.tab), w: double.infinity)),
      Expanded(
        flex: 5,
        child: mod('CTRL', tab.ctrlArmed, tab.ctrlLocked, (a, l) {
          tab.ctrlArmed = a;
          tab.ctrlLocked = l;
        }),
      ),
      Expanded(
        flex: 4,
        child: mod('ALT', tab.altArmed, tab.altLocked, (a, l) {
          tab.altArmed = a;
          tab.altLocked = l;
        }),
      ),
      Expanded(flex: 4, child: k('←', () => _key(TerminalKey.arrowLeft), w: double.infinity)),
      Expanded(flex: 4, child: k('↑', () => _key(TerminalKey.arrowUp), w: double.infinity)),
      Expanded(flex: 4, child: k('↓', () => _key(TerminalKey.arrowDown), w: double.infinity)),
      Expanded(flex: 4, child: k('→', () => _key(TerminalKey.arrowRight), w: double.infinity)),
    ]);

    const ctrlKeys = ['C', 'D', 'Z', 'X', 'O', 'W', 'K', 'U', 'R', 'L', 'A', 'E'];
    // Faded edges show that this row scrolls sideways (more keys off-screen).
    final row2 = ShaderMask(
      shaderCallback: (r) => const LinearGradient(
        colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
        stops: [0.0, 0.03, 0.9, 1.0],
      ).createShader(r),
      blendMode: BlendMode.dstIn,
      child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(right: 24),
      child: Row(children: [
        for (final c in ctrlKeys)
          k('^$c', () => _raw(String.fromCharCode(c.codeUnitAt(0) - 64)), fg: PX.accent2),
        k('|', () => _text('|'), w: 34),
        k('/', () => _text('/'), w: 34),
        k('-', () => _text('-'), w: 34),
        k('~', () => _text('~'), w: 34),
        k('\$', () => _text('\$'), w: 34),
        k('*', () => _text('*'), w: 34),
        k('HOME', () => _key(TerminalKey.home)),
        k('END', () => _key(TerminalKey.end)),
        k('PGUP', () => _key(TerminalKey.pageUp)),
        k('PGDN', () => _key(TerminalKey.pageDown)),
        k('DEL', () => _key(TerminalKey.delete)),
        for (var i = 1; i <= 12; i++)
          k('F$i', () => _key(TerminalKey.values.byName('f$i'))),
        k('PASTE', onPaste),
      ]),
    ),
    );

    return Container(
      color: PX.bg,
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          row1,
          const SizedBox(height: 4),
          row2,
        ]),
      ),
    );
  }
}
