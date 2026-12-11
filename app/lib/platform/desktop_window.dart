import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';
import 'desktop_mode.dart';

/// Desktop window lifecycle manager.
///
/// 在 Zero v1 中，Linux 系统托盘已由后台 `zero daemon` 通过纯 D-Bus SNI 接管；
/// GUI 不再维护本地托盘，默认关窗即退出前端进程（后台继续播放），设为隐藏时保留
/// 连接并在收到 `ui.activate` 事件时通过 [activate] 显示并聚焦窗口。
class DesktopWindow with WindowListener {
  static final instance = DesktopWindow._();
  DesktopWindow._();
  static bool get installed => instance._installed;
  bool _installed = false;
  bool _switching = false;
  bool _maximized = false;
  Rect _normal = const Rect.fromLTWH(80, 80, 1280, 800);
  Rect _mini = const Rect.fromLTWH(80, 80, 420, 200);
  Timer? _debounce;
  String closeAction = 'quit';
  Future<void> Function()? quit;
  Future<void> Function(String)? save;

  static Future<void> install() => instance._install();
  Future<void> _install() async {
    if (_installed) return;
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
    await windowManager.setTitle('零拍');
    await windowManager.setMinimumSize(const Size(640, 480));
    DesktopMode.enterMiniWindow = _enterMini;
    DesktopMode.restoreWindow = _restore;
    windowManager.addListener(this);
    _installed = true;
  }

  Future<void> restoreSaved(String raw) async {
    if (!_installed || raw.isEmpty) return;
    try {
      final data = jsonDecode(raw) as Map;
      Rect rect(Object? value, Rect fallback) {
        if (value is! List || value.length != 4) return fallback;
        final n = value.map((v) => (v as num).toDouble()).toList();
        if (n.any((v) => !v.isFinite) || n[2] <= 0 || n[3] <= 0) {
          return fallback;
        }
        return Rect.fromLTWH(n[0], n[1], n[2], n[3]);
      }

      _normal = rect(data['normal'], _normal);
      _mini = rect(data['mini'], _mini);
      _maximized = data['maximized'] == true;
      await _restore();
    } catch (_) {
      /* A damaged preference must not prevent startup. */
    }
  }

  /// Restore entirely onto an available monitor after unplugging a display.
  static Rect fitBounds(Rect wanted, List<Rect> displays) {
    if (displays.isEmpty) return wanted;
    var screen = displays.first;
    var area = 0.0;
    for (final candidate in displays) {
      final intersection = candidate.intersect(wanted);
      final visible = intersection.isEmpty
          ? 0.0
          : intersection.width * intersection.height;
      if (visible > area) {
        area = visible;
        screen = candidate;
      }
    }
    final width = wanted.width.clamp(
      math.min(380.0, screen.width),
      screen.width,
    );
    final height = wanted.height.clamp(
      math.min(180.0, screen.height),
      screen.height,
    );
    return Rect.fromLTWH(
      wanted.left.clamp(screen.left, screen.right - width).toDouble(),
      wanted.top.clamp(screen.top, screen.bottom - height).toDouble(),
      width.toDouble(),
      height.toDouble(),
    );
  }

  Future<Rect> _fit(Rect bounds) async {
    final displays = await screenRetriever.getAllDisplays();
    return fitBounds(
      bounds,
      displays
          .map(
            (d) =>
                (d.visiblePosition ?? Offset.zero) & (d.visibleSize ?? d.size),
          )
          .toList(),
    );
  }

  Future<void> _enterMini() async {
    _switching = true;
    try {
      _maximized = await windowManager.isMaximized();
      if (!_maximized) _normal = await windowManager.getBounds();
      await windowManager.unmaximize();
      await windowManager.setAlwaysOnTop(true);
      await windowManager.setMinimumSize(const Size(380, 180));
      await windowManager.setBounds(await _fit(_mini));
      await show();
    } finally {
      _switching = false;
    }
  }

  Future<void> _restore() async {
    _switching = true;
    try {
      await windowManager.setAlwaysOnTop(false);
      await windowManager.setMinimumSize(const Size(640, 480));
      await windowManager.setBounds(await _fit(_normal));
      if (_maximized) await windowManager.maximize();
      await show();
    } finally {
      _switching = false;
    }
  }

  Future<void> show() async {
    await windowManager.show();
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.focus();
  }

  /// 响应 `zero daemon` 广播的 `ui.activate` 事件，显示并聚焦窗口。
  Future<void> activate() async {
    if (!_installed) return;
    await show();
  }

  static Future<void> closeWindow() => instance._close();
  Future<void> _close() async {
    try {
      await _persist();
    } catch (_) {
      /* Closing works while disconnected. */
    }
    switch (closeAction) {
      case 'hide':
      case 'background':
        await windowManager.hide();
      case 'mini':
        await DesktopMode.enterMini();
      case 'quit':
      default:
        await quit?.call();
    }
  }

  Future<void> _persist() async {
    if (!_installed || _switching || await windowManager.isMinimized()) return;
    final maximized = await windowManager.isMaximized();
    if (DesktopMode.mini.value) {
      _mini = await windowManager.getBounds();
    } else {
      _maximized = maximized;
      if (!maximized) _normal = await windowManager.getBounds();
    }
    List<double> rect(Rect r) => [r.left, r.top, r.width, r.height];
    await save?.call(
      jsonEncode({
        'normal': rect(_normal),
        'mini': rect(_mini),
        'maximized': _maximized,
      }),
    );
  }

  void _scheduleSave() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), () async {
      try {
        await _persist();
      } catch (_) {}
    });
  }

  @override
  void onWindowClose() {
    unawaited(_close());
  }

  @override
  void onWindowMoved() => _scheduleSave();
  @override
  void onWindowResized() => _scheduleSave();
  @override
  void onWindowMaximize() => _scheduleSave();
  @override
  void onWindowUnmaximize() => _scheduleSave();

  Future<void> dispose() async {
    _debounce?.cancel();
    try {
      await _persist();
    } catch (_) {
      // A disconnected core cannot persist bounds; cleanup must still run.
    }
    windowManager.removeListener(this);
    _installed = false;
    save = null;
  }
}
