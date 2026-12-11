import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zero_beat_rpc/zero_beat_rpc.dart';
import '../core/startup_appearance.dart';
import '../features/session.dart';
import 'developer_log_collectors.dart';
import 'providers.dart';
import '../features/settings_page.dart';
import '../platform/desktop_window.dart';
import '../platform/haptics.dart';
import '../platform/window_frame.dart';

import '../desktop/desktop_shell.dart';
import '../mobile/mobile_shell.dart';
import '../shared/player_bar.dart';
import 'layout.dart';
import 'theme.dart';

class ZeroBeatApp extends ConsumerWidget {
  const ZeroBeatApp({required this.layout, super.key});

  final AppLayout layout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(guiSettingsProvider);
    ref.listen(
      guiSettingsProvider.select(
        (s) => StartupAppearance(
          theme: s.theme,
          palette: s.palette,
          accent: s.accent,
        ),
      ),
      (_, next) => next.save(),
    );
    return MaterialApp(
      title: '零拍',
      debugShowCheckedModeBanner: false,
      theme: buildZeroTheme(palette: settings.palette, accent: settings.accent),
      darkTheme: buildZeroTheme(
        brightness: Brightness.dark,
        palette: settings.palette,
        accent: settings.accent,
      ),
      themeMode: zeroThemeMode(settings.theme),
      builder: (context, child) {
        final gated = HapticTapListener(
          enabled: settings.haptics,
          child: _ConnectionGate(child: child!),
        );
        final observed = DeveloperLogCollectors(
          child: PlaybackErrorToast(child: gated),
        );
        return layout == AppLayout.desktop && DesktopWindow.installed
            ? ZeroWindowFrame(child: observed)
            : observed;
      },
      home: _LibraryRefreshOnResume(
        child: layout == AppLayout.desktop
            ? const DesktopShell()
            : const MobileShell(),
      ),
    );
  }
}

/// Keeps the library reasonably fresh after the window was in the background.
/// A short session switch does not hit the core, and the refresh reuses the
/// selected playlist so it cannot override the user's choice.
class _LibraryRefreshOnResume extends ConsumerStatefulWidget {
  const _LibraryRefreshOnResume({required this.child});

  final Widget child;

  @override
  ConsumerState<_LibraryRefreshOnResume> createState() =>
      _LibraryRefreshOnResumeState();
}

class _LibraryRefreshOnResumeState
    extends ConsumerState<_LibraryRefreshOnResume>
    with WidgetsBindingObserver {
  static const _staleAfter = Duration(seconds: 30);

  DateTime? _backgroundedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _backgroundedAt ??= DateTime.now();
      return;
    }
    final backgroundedAt = _backgroundedAt;
    _backgroundedAt = null;
    if (backgroundedAt == null ||
        DateTime.now().difference(backgroundedAt) < _staleAfter) {
      return;
    }
    final library = ref.read(libraryProvider);
    if (library.loading || library.refreshing) return;
    ref.read(libraryProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _ConnectionGate extends ConsumerStatefulWidget {
  const _ConnectionGate({required this.child});
  final Widget child;

  @override
  ConsumerState<_ConnectionGate> createState() => _ConnectionGateState();
}

class _ConnectionGateState extends ConsumerState<_ConnectionGate> {
  bool _reconnecting = false;
  String? _reconnectError;

  Future<void> _handleReconnectCore() async {
    if (_reconnecting) return;
    setState(() {
      _reconnecting = true;
      _reconnectError = null;
    });
    try {
      await ref.read(coreApiProvider).reconnectCore();
      if (!mounted) return;
      setState(() {
        _reconnecting = false;
        _reconnectError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _reconnecting = false;
        _reconnectError = error.toString();
      });
    }
  }

  Widget _buildCoreDisconnectOverlay(
    BuildContext context,
    CoreDisconnectEvent event,
  ) {
    final theme = Theme.of(context);
    final title = event.graceful ? '零拍核心已退出' : '与零拍核心的连接已断开';
    final trimmedReason = event.reason.trim();
    final reasonText = trimmedReason.isNotEmpty
        ? '原因：$trimmedReason'
        : (event.graceful
            ? '零拍核心服务已主动停止运行。'
            : '零拍核心服务意外断开，当前界面已冻结。');
    return Positioned.fill(
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ModalBarrier(dismissible: false, color: Colors.black54),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: AlertDialog(
                title: Text(title),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(reasonText),
                    if (_reconnectError != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        '重连失败：$_reconnectError',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () {
                      unawaited(ref.read(quitActionProvider)());
                    },
                    child: const Text('关闭窗口'),
                  ),
                  FilledButton(
                    onPressed: _reconnecting ? null : _handleReconnectCore,
                    child: _reconnecting
                        ? const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                              SizedBox(width: 8),
                              Text('正在重连…'),
                            ],
                          )
                        : const Text('重启核心并重连'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final connected = ref.watch(connectionProvider);
    final disconnectEvent = ref.watch(coreDisconnectEventProvider);
    ref.listen<CoreDisconnectEvent?>(coreDisconnectEventProvider, (prev, next) {
      if (next == null && (_reconnecting || _reconnectError != null)) {
        setState(() {
          _reconnecting = false;
          _reconnectError = null;
        });
      }
    });
    final frozen = !connected || disconnectEvent != null;
    return Stack(
      children: [
        ExcludeFocus(
          excluding: frozen,
          child: AbsorbPointer(absorbing: frozen, child: widget.child),
        ),
        if (disconnectEvent != null)
          _buildCoreDisconnectOverlay(context, disconnectEvent)
        else if (!connected)
          Positioned.fill(
            child: ColoredBox(
              color: Colors.black54,
              child: Center(
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('播放服务已断开，播放已停止'),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: ref.read(reconnectActionProvider),
                          child: const Text('重新连接'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
