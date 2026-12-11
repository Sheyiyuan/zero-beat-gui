import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:zero_beat_rpc/zero_beat_rpc.dart';

import '../app/layout.dart';
import '../app/providers.dart';
import '../app/zero_beat_app.dart';
import '../features/settings_page.dart';
import '../platform/desktop_window.dart';
import 'bootstrap.dart';
import 'developer_log.dart';
import 'startup_appearance.dart';
import 'startup_splash.dart';

class CoreStartup extends StatefulWidget {
  const CoreStartup({this.appearance = const StartupAppearance(), super.key});

  final StartupAppearance appearance;

  @override
  State<CoreStartup> createState() => _CoreStartupState();
}

class _CoreStartupState extends State<CoreStartup> {
  StartedCore? _started;
  StreamSubscription<void>? _uiActivateSub;
  StreamSubscription<CoreDisconnectEvent>? _coreDisconnectSub;
  StreamSubscription<bool>? _connectionSub;
  CoreDisconnectEvent? _disconnectEvent;
  bool _quitting = false;
  Object? _error;
  bool _splash = true;
  bool _intro = true;
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    _track(_start());
  }

  @override
  void dispose() {
    unawaited(_uiActivateSub?.cancel());
    unawaited(_coreDisconnectSub?.cancel());
    unawaited(_connectionSub?.cancel());
    super.dispose();
  }

  void _track(Future<StartedCore> future) {
    final attempt = ++_attempt;
    future.then(
      (started) {
        if (mounted && attempt == _attempt) {
          _bindCoreLifecycle(started);
          setState(() {
            _started = started;
            _disconnectEvent = null;
          });
        }
      },
      onError: (Object error) {
        if (mounted && attempt == _attempt) setState(() => _error = error);
      },
    );
  }

  void _bindCoreLifecycle(StartedCore started) {
    unawaited(_uiActivateSub?.cancel());
    unawaited(_coreDisconnectSub?.cancel());
    unawaited(_connectionSub?.cancel());

    _uiActivateSub = started.api.uiActivations.listen((_) {
      if (DesktopWindow.installed) {
        unawaited(DesktopWindow.instance.activate());
      }
    });

    _connectionSub = started.api.connections.listen((connected) {
      if (connected &&
          mounted &&
          identical(_started, started) &&
          _disconnectEvent != null) {
        setState(() => _disconnectEvent = null);
      }
    });

    _coreDisconnectSub = started.api.coreDisconnections.listen((event) {
      unawaited(_handleCoreDisconnect(started, event));
    });
  }

  Future<void> _handleCoreDisconnect(
    StartedCore started,
    CoreDisconnectEvent event,
  ) async {
    final policy = await _readOnCoreDisconnectPolicy(started.api);
    final shouldQuit =
        policy == 'quit' || (policy == 'smart' && event.graceful);
    if (shouldQuit) {
      DeveloperLog.instance.info(
        '核心断开',
        '按策略 ($policy) 跟随关闭窗口（graceful=${event.graceful}, reason=${event.reason}）',
      );
      await _quitWindow();
      return;
    }
    DeveloperLog.instance.warning(
      '核心断开',
      '核心连接已断开（graceful=${event.graceful}, reason=${event.reason}），冻结界面等待处理',
    );
    if (mounted && identical(_started, started)) {
      setState(() => _disconnectEvent = event);
    }
  }

  Future<String> _readOnCoreDisconnectPolicy(CoreApi api) async {
    if (api is CoreFeatureTransport) {
      try {
        final raw = await api.featureCall('settings.gui.get', const {});
        return normalizeOnCoreDisconnect(
          raw['on_core_disconnect']?.toString(),
        );
      } catch (_) {}
    }
    return defaultOnCoreDisconnect;
  }

  Future<void> _quitWindow() async {
    if (_quitting) return;
    _quitting = true;
    if (DesktopWindow.installed) {
      try {
        await DesktopWindow.instance.dispose();
      } catch (_) {}
    }
    try {
      await CoreRuntime.instance.close();
    } catch (_) {}
    exit(0);
  }

  Future<StartedCore> _start() async {
    final log = DeveloperLog.instance;
    try {
      if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
        await _installWindow();
      }
      log.info('启动', '正在连接播放服务');
      final started = await CoreRuntime.instance.ensureStarted();
      log.info('启动', '播放服务已就绪（${started.platform}）');
      return started;
    } catch (error) {
      log.error('启动', '无法连接播放服务：$error');
      rethrow;
    }
  }

  Future<void> _installWindow() async {
    try {
      await DesktopWindow.install();
      DesktopWindow.instance.quit = () async {
        await CoreRuntime.instance.close();
        exit(0);
      };
    } catch (_) {}
  }

  void _retry() {
    setState(() {
      _started = null;
      _disconnectEvent = null;
      _error = null;
      _splash = true;
      _intro = false;
    });
    _track(CoreRuntime.instance.ensureStarted());
  }

  @override
  Widget build(BuildContext context) {
    final started = _started;
    // The app mounts under the splash as soon as the core is ready, so the
    // fade-out reveals a page that is already laid out.
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (started != null) _scope(started),
          if (_splash)
            ExcludeFocus(
              key: const ValueKey('startup-splash'),
              excluding: started != null,
              child: IgnorePointer(
                ignoring: started != null,
                child: StartupSplash(
                  appearance: widget.appearance,
                  ready: started != null,
                  intro: _intro,
                  error: _error?.toString(),
                  onRetry: _retry,
                  onExited: () => setState(() => _splash = false),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _scope(StartedCore started) {
    return ProviderScope(
      key: ObjectKey(started.api),
      overrides: [
        coreApiProvider.overrideWithValue(started.api),
        coreDisconnectEventProvider.overrideWithValue(_disconnectEvent),
        reconnectActionProvider.overrideWithValue(_retry),
        quitActionProvider.overrideWithValue(_quitWindow),
        playbackHostProvider.overrideWithValue(started.host),
        interruptionPolicyProvider.overrideWithValue(started.policy),
        platformLabelProvider.overrideWithValue(started.platform),
        engineCapabilitiesProvider.overrideWithValue(
          List<String>.unmodifiable(started.capabilities),
        ),
      ],
      child: ZeroBeatApp(
        layout: started.platform == 'android'
            ? AppLayout.mobile
            : AppLayout.desktop,
      ),
    );
  }
}
