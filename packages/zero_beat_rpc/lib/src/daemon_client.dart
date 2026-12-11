import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:zero_beat_core/zero_beat_core.dart';

import 'api.dart';
import 'envelope.dart';
import 'features.dart';
import 'methods.dart';
import 'models.dart';

/// 启动后台 `zero daemon` 的自定义回调，便于测试注入。
typedef DaemonStartFunc =
    Future<void> Function(String binary, List<String> args, String dataDir);

const _defaultEnsureTimeout = Duration(seconds: 10);
const _defaultPollInterval = Duration(milliseconds: 50);
const _defaultProbeTimeout = Duration(milliseconds: 500);
const _playheadTickInterval = Duration(milliseconds: 250);

/// 解析 `zero daemon` 的数据目录。
///
/// 优先使用 [overrideDir] 或环境变量 `ZERO_DATA_DIR`，其次遵循 XDG 约定
/// (`$XDG_CONFIG_HOME/zero-beat` 或 `$HOME/.config/zero-beat`)，与 Go 侧
/// `zero-beat-core/config.DataDir()` 保持一致。
String resolveDaemonDataDir({
  String? overrideDir,
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  final explicit = (overrideDir ?? '').trim();
  if (explicit.isNotEmpty) return explicit;
  final fromEnv = (env['ZERO_DATA_DIR'] ?? '').trim();
  if (fromEnv.isNotEmpty) return fromEnv;
  final xdg = (env['XDG_CONFIG_HOME'] ?? '').trim();
  if (xdg.isNotEmpty) {
    return '${_trimTrailingSlash(xdg)}/zero-beat';
  }
  final home = (env['HOME'] ?? '').trim();
  if (home.isNotEmpty) {
    return '${_trimTrailingSlash(home)}/.config/zero-beat';
  }
  throw StateError('无法确定零拍数据目录（缺少 ZERO_DATA_DIR / XDG_CONFIG_HOME / HOME）');
}

/// 返回指定数据目录下的 `control.sock` 路径。
String daemonSocketPath({
  String? dataDir,
  Map<String, String>? environment,
}) {
  final dir = resolveDaemonDataDir(
    overrideDir: dataDir,
    environment: environment,
  );
  return '${_trimTrailingSlash(dir)}/control.sock';
}

/// 探测 `zero daemon` 控制 socket 是否已在线并可响应 JSON-RPC。
Future<bool> probeDaemon(
  String socketPath, {
  Duration timeout = _defaultProbeTimeout,
}) async {
  try {
    await _unixRpcCall(
      socketPath,
      RpcMethod.coreInfo,
      const {},
      timeout: timeout,
    );
    return true;
  } on RpcException catch (error) {
    if (error.code == RpcCode.methodNotFound) {
      try {
        await _unixRpcCall(
          socketPath,
          RpcMethod.hello,
          const {},
          timeout: timeout,
        );
        return true;
      } catch (_) {
        return false;
      }
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// 确保 `zero daemon` 已在后台运行并就绪。
///
/// 先探测 `DataDir/control.sock`；若未在线，则自动以独立后台进程
/// (`ProcessStartMode.detached`) 拉起 `zero daemon`，并轮询等待 socket 就绪。
Future<String> ensureDaemon({
  String? dataDir,
  String? binaryPath,
  List<String> args = const ['daemon'],
  Duration timeout = _defaultEnsureTimeout,
  Duration pollInterval = _defaultPollInterval,
  Map<String, String>? environment,
  DaemonStartFunc? startDaemon,
}) async {
  final env = environment ?? Platform.environment;
  final dir = resolveDaemonDataDir(overrideDir: dataDir, environment: env);
  final sock = '${_trimTrailingSlash(dir)}/control.sock';
  if (await probeDaemon(sock)) return sock;

  await Directory(dir).create(recursive: true);

  final binary = _resolveDaemonBinary(
    explicit: binaryPath,
    environment: env,
  );
  if (startDaemon != null) {
    await startDaemon(binary, args, dir);
  } else {
    final childEnv = Map<String, String>.of(env);
    childEnv['ZERO_DATA_DIR'] = dir;
    await Process.start(
      binary,
      args,
      mode: ProcessStartMode.detached,
      environment: childEnv,
    );
  }

  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final remaining = deadline.difference(DateTime.now());
    final probeBudget = remaining < _defaultProbeTimeout
        ? remaining
        : _defaultProbeTimeout;
    if (probeBudget > Duration.zero &&
        await probeDaemon(sock, timeout: probeBudget)) {
      return sock;
    }
    final wait = remaining < pollInterval ? remaining : pollInterval;
    if (wait > Duration.zero) {
      await Future<void>.delayed(wait);
    }
  }
  throw RpcException(
    RpcCode.unavailable,
    '等待 zero daemon 就绪超时（socket: $sock）',
  );
}

/// 直连 `zero daemon` Unix socket (`DataDir/control.sock`) 的纯客户端。
///
/// 不在 GUI 进程内承载任何音频引擎、MPRIS 或系统托盘；所有播放与状态均由
/// 后台 `zero daemon` 独占驱动，GUI 仅负责发命令与订阅事件流。
class DaemonClient implements CoreApi, CoreFeatureTransport {
  DaemonClient._({
    required this.dataDir,
    required String socketPath,
    String? binaryPath,
    bool autoStart = true,
    Duration timeout = _defaultEnsureTimeout,
    Map<String, String>? environment,
    DaemonStartFunc? startDaemon,
  }) : _socketPath = socketPath,
       _binaryPath = binaryPath,
       _autoStart = autoStart,
       _timeout = timeout,
       _environment = environment,
       _startDaemon = startDaemon;

  final String dataDir;
  String _socketPath;
  String get socketPath => _socketPath;

  final String? _binaryPath;
  final bool _autoStart;
  final Duration _timeout;
  final Map<String, String>? _environment;
  final DaemonStartFunc? _startDaemon;

  final StreamController<bool> _connections = StreamController<bool>.broadcast();
  final StreamController<PlayerView> _states =
      StreamController<PlayerView>.broadcast();
  final StreamController<PlaybackClock> _positions =
      StreamController<PlaybackClock>.broadcast();
  final StreamController<String> _notices =
      StreamController<String>.broadcast();
  final StreamController<String> _changes =
      StreamController<String>.broadcast();
  final StreamController<void> _uiActivations =
      StreamController<void>.broadcast();
  final StreamController<CoreDisconnectEvent> _coreDisconnections =
      StreamController<CoreDisconnectEvent>.broadcast();

  HelloResult? _helloResult;
  PlayerView _currentView = _emptyPlayerView();
  String _queueRevision = '';
  String _cursor = '';
  bool _connected = false;
  bool _closed = false;

  Socket? _eventSocket;
  StreamSubscription<List<int>>? _eventSub;
  final List<int> _eventBuffer = [];
  bool _eventHandshakeDone = false;
  int _eventStreamGen = 0;
  bool _gracefulShuttingDown = false;
  bool _disconnectEmitted = false;
  Future<void>? _reconnecting;

  Timer? _playheadTimer;
  DateTime _anchorTime = DateTime.now();
  int _anchorPositionMs = 0;

  /// 探测并在必要时自动拉起 `zero daemon`，随后同步初始快照并建立事件流订阅。
  static Future<DaemonClient> connect({
    String? dataDir,
    String? binaryPath,
    bool autoStart = true,
    Duration timeout = _defaultEnsureTimeout,
    Map<String, String>? environment,
    DaemonStartFunc? startDaemon,
  }) async {
    final env = environment ?? Platform.environment;
    final dir = resolveDaemonDataDir(overrideDir: dataDir, environment: env);
    final sock = autoStart
        ? await ensureDaemon(
            dataDir: dir,
            binaryPath: binaryPath,
            timeout: timeout,
            environment: env,
            startDaemon: startDaemon,
          )
        : '${_trimTrailingSlash(dir)}/control.sock';

    final client = DaemonClient._(
      dataDir: dir,
      socketPath: sock,
      binaryPath: binaryPath,
      autoStart: autoStart,
      timeout: timeout,
      environment: environment,
      startDaemon: startDaemon,
    );
    try {
      await client._initialize();
      return client;
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  Future<void> _initialize() async {
    Map<String, Object?> info = const {};
    try {
      info = await _rpc(RpcMethod.coreInfo);
    } on RpcException catch (error) {
      if (error.code != RpcCode.methodNotFound) rethrow;
    }

    final initialView = await _fetchPlayerView(includeQueue: true);
    _currentView = initialView;
    _resetPlayheadAnchor(
      initialView.snapshot.positionMs,
      playing: initialView.snapshot.state == PlaybackStatus.valuePlaying,
    );

    final rawCaps = (info['capabilities'] as List?)
            ?.map((e) => e.toString())
            .toList() ??
        const <String>[];
    final capabilities = <String>{
      ...rawCaps,
      'clip',
      'loudnorm',
    }.toList(growable: false);

    _helloResult = HelloResult(
      api: rpcApiVersion,
      repo: rpcRepoVersion,
      coreVersion: info['version']?.toString() ?? '',
      guiVersion: rpcClientVersion,
      dataDir: info['data_dir']?.toString() ?? dataDir,
      capabilities: capabilities,
      accounts: const {},
      player: initialView,
    );

    await _startEventStream();
    _connected = true;
    if (!_connections.isClosed) _connections.add(true);
    if (!_states.isClosed) _states.add(initialView);
    if (!_positions.isClosed) {
      _positions.add(
        PlaybackClock(
          positionMs: initialView.snapshot.positionMs,
          durationMs: initialView.snapshot.durationMs,
        ),
      );
    }
  }

  Future<void> _startEventStream() async {
    final streamGen = ++_eventStreamGen;
    _gracefulShuttingDown = false;
    _disconnectEmitted = false;
    final socket = await Socket.connect(
      InternetAddress(_socketPath, type: InternetAddressType.unix),
      0,
      timeout: const Duration(seconds: 3),
    );
    _eventSocket = socket;
    _eventHandshakeDone = false;
    _eventBuffer.clear();

    final ready = Completer<void>();
    _eventSub = socket.listen(
      (chunk) => _onEventBytes(chunk, ready, streamGen),
      onError: (Object error) {
        if (!ready.isCompleted) ready.completeError(error);
        unawaited(
          _handleEventDisconnect(
            graceful: false,
            reason: error.toString(),
            streamGen: streamGen,
          ),
        );
      },
      onDone: () {
        if (!ready.isCompleted) {
          ready.completeError(RpcException(RpcCode.closed, '事件流连接已关闭'));
        }
        unawaited(
          _handleEventDisconnect(
            graceful: false,
            reason: '事件流连接已关闭',
            streamGen: streamGen,
          ),
        );
      },
    );

    final req = jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': RpcMethod.eventsSubscribe,
      'params': _cursor.isEmpty ? const <String, Object?>{} : {'after': _cursor},
    });
    socket.add(utf8.encode('$req\n'));
    await socket.flush();
    await ready.future.timeout(const Duration(seconds: 5));
  }

  void _onEventBytes(List<int> data, Completer<void> ready, int streamGen) {
    if (_closed || streamGen != _eventStreamGen) return;
    for (final byte in data) {
      if (byte == 10) {
        var line = utf8.decode(_eventBuffer);
        _eventBuffer.clear();
        if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
        if (line.isNotEmpty) _onEventLine(line, ready, streamGen);
        if (_closed || streamGen != _eventStreamGen) return;
        continue;
      }
      _eventBuffer.add(byte);
      if (_eventBuffer.length > rpcMaxFrameBytes) {
        if (!ready.isCompleted) {
          ready.completeError(RpcException(RpcCode.internal, '事件帧超过大小限制'));
        }
        unawaited(
          _handleEventDisconnect(
            graceful: false,
            reason: '事件帧超过大小限制',
            streamGen: streamGen,
          ),
        );
        return;
      }
    }
  }

  void _onEventLine(String line, Completer<void> ready, int streamGen) {
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final map = Map<String, Object?>.from(decoded);

    if (!_eventHandshakeDone) {
      _eventHandshakeDone = true;
      final rawErr = map['error'];
      if (rawErr is Map) {
        final err = RpcException(
          (rawErr['code'] as num?)?.toInt() ?? RpcCode.internal,
          rawErr['message']?.toString() ?? '订阅事件失败',
        );
        if (!ready.isCompleted) ready.completeError(err);
        unawaited(
          _handleEventDisconnect(
            graceful: false,
            reason: err.message,
            streamGen: streamGen,
          ),
        );
        return;
      }
      if (!ready.isCompleted) ready.complete();
      return;
    }

    if (map['method'] != RpcMethod.eventsBatch) return;
    final rawParams = map['params'];
    if (rawParams is! Map) return;
    final params = Map<String, Object?>.from(rawParams);
    final nextCursor = params['cursor']?.toString() ?? '';
    if (nextCursor.isNotEmpty) _cursor = nextCursor;

    final rawEvents = params['events'];
    if (rawEvents is! List) return;
    for (final item in rawEvents) {
      if (item is! Map) continue;
      _handleDaemonEvent(Map<String, Object?>.from(item));
      if (_closed || _gracefulShuttingDown) return;
    }
  }

  void _handleDaemonEvent(Map<String, Object?> event) {
    final type = event['type']?.toString() ?? '';
    final rawData = event['data'];
    final data = rawData is Map
        ? Map<String, Object?>.from(rawData)
        : const <String, Object?>{};

    switch (type) {
      case RpcMethod.coreShuttingDown:
        final reason = data['reason']?.toString() ?? '';
        _gracefulShuttingDown = true;
        unawaited(
          _handleEventDisconnect(graceful: true, reason: reason),
        );
      case RpcMethod.uiActivate:
        if (!_uiActivations.isClosed) _uiActivations.add(null);
      case 'playback.seeked':
        final pos = (data['position_ms'] as num?)?.toInt() ??
            _currentView.snapshot.positionMs;
        final dur = (data['duration_ms'] as num?)?.toInt() ??
            _currentView.snapshot.durationMs;
        final statusStr = data['state']?.toString() ?? '';
        final nextStatus = statusStr.isNotEmpty
            ? PlaybackStatus(statusStr)
            : _currentView.snapshot.state;
        final track = _parseOptionalTrack(data['track'], _currentView.snapshot.current);
        _applyView(
          _copyView(
            _currentView,
            state: nextStatus,
            positionMs: pos,
            durationMs: dur,
            current: track,
            keepCurrent: track != null,
          ),
          emitPosition: true,
        );
      case 'playback.state':
        final statusStr = data['state']?.toString() ?? '';
        final nextStatus = statusStr.isNotEmpty
            ? PlaybackStatus(statusStr)
            : _currentView.snapshot.state;
        final pos = (data['position_ms'] as num?)?.toInt() ??
            _currentView.snapshot.positionMs;
        final dur = (data['duration_ms'] as num?)?.toInt() ??
            _currentView.snapshot.durationMs;
        final track = _parseOptionalTrack(data['track'], _currentView.snapshot.current);
        _applyView(
          _copyView(
            _currentView,
            state: nextStatus,
            positionMs: pos,
            durationMs: dur,
            current: track,
            keepCurrent: data.containsKey('track') ? false : true,
          ),
          emitPosition: true,
        );
      case 'playback.track':
        final dur = (data['duration_ms'] as num?)?.toInt() ??
            _currentView.snapshot.durationMs;
        final track = _parseOptionalTrack(data['track'], null);
        _applyView(
          _copyView(
            _currentView,
            current: track,
            keepCurrent: false,
            positionMs: 0,
            durationMs: dur,
          ),
          emitPosition: true,
        );
        unawaited(_refreshSnapshot(includeQueue: true));
      case 'queue.updated':
        final rev = data['queue_revision']?.toString() ?? '';
        if (rev.isNotEmpty) _queueRevision = rev;
        unawaited(_refreshSnapshot(includeQueue: true));
      case 'playback.mode':
        final mode = data['mode']?.toString() ?? '';
        if (mode.isNotEmpty) {
          _applyView(
            _copyView(_currentView, mode: PlaybackMode(mode)),
          );
        }
      case 'playback.settings':
        final rawChanges = data['changes'];
        if (rawChanges is Map) {
          final changes = Map<String, Object?>.from(rawChanges);
          _applySettingsChanges(changes);
        }
        if (!_changes.isClosed) _changes.add('settings.changed');
      case 'library.changed':
        if (!_changes.isClosed) _changes.add('library.changed');
      case 'settings.changed':
        if (!_changes.isClosed) _changes.add('settings.changed');
      case 'tasks.updated':
        if (!_changes.isClosed) _changes.add('tasks.changed');
    }
  }

  void _applySettingsChanges(Map<String, Object?> changes) {
    final snap = _currentView.snapshot;
    final volume = (changes['volume'] as num?)?.toDouble() ?? snap.volume;
    final muted = changes.containsKey('muted')
        ? changes['muted'] == true
        : snap.muted;
    final autoGain = changes.containsKey('auto_gain')
        ? changes['auto_gain'] == true
        : snap.autoGain;
    final compDb = (changes['comp_db'] as num?)?.toDouble() ?? snap.compDb;
    final songCompDb =
        (changes['song_comp_db'] as num?)?.toDouble() ?? snap.songCompDb;
    final qualityStr = changes['quality']?.toString() ?? '';
    final quality =
        qualityStr.isNotEmpty ? Quality(qualityStr) : snap.quality;
    DateTime? sleepUntil = snap.sleepUntil;
    if (changes.containsKey('sleep_until')) {
      final raw = changes['sleep_until']?.toString() ?? '';
      sleepUntil = raw.isEmpty ? null : DateTime.tryParse(raw);
    }
    _applyView(
      _copyView(
        _currentView,
        volume: volume,
        muted: muted,
        autoGain: autoGain,
        compDb: compDb,
        songCompDb: songCompDb,
        quality: quality,
        sleepUntil: sleepUntil,
        keepSleepUntil: false,
      ),
    );
  }

  Future<void> _refreshSnapshot({bool includeQueue = false}) async {
    if (_closed) return;
    try {
      final view = await _fetchPlayerView(includeQueue: includeQueue);
      if (_closed) return;
      _applyView(view, emitPosition: true);
    } catch (_) {}
  }

  void _applyView(PlayerView next, {bool emitPosition = false}) {
    _currentView = next;
    _resetPlayheadAnchor(
      next.snapshot.positionMs,
      playing: next.snapshot.state == PlaybackStatus.valuePlaying,
    );
    if (!_states.isClosed) _states.add(next);
    if (emitPosition && !_positions.isClosed) {
      _positions.add(
        PlaybackClock(
          positionMs: next.snapshot.positionMs,
          durationMs: next.snapshot.durationMs,
        ),
      );
    }
  }

  void _resetPlayheadAnchor(int positionMs, {required bool playing}) {
    _anchorPositionMs = positionMs < 0 ? 0 : positionMs;
    _anchorTime = DateTime.now();
    if (playing && !_closed) {
      _playheadTimer ??= Timer.periodic(_playheadTickInterval, (_) {
        _tickPlayhead();
      });
    } else {
      _playheadTimer?.cancel();
      _playheadTimer = null;
    }
  }

  void _tickPlayhead() {
    if (_closed ||
        _currentView.snapshot.state != PlaybackStatus.valuePlaying) {
      _playheadTimer?.cancel();
      _playheadTimer = null;
      return;
    }
    final elapsed = DateTime.now().difference(_anchorTime).inMilliseconds;
    final duration = _currentView.snapshot.durationMs;
    var estimated = _anchorPositionMs + (elapsed < 0 ? 0 : elapsed);
    if (duration > 0 && estimated > duration) {
      estimated = duration;
    }
    if (!_positions.isClosed) {
      _positions.add(
        PlaybackClock(positionMs: estimated, durationMs: duration),
      );
    }
  }

  Future<void> _handleEventDisconnect({
    required bool graceful,
    String reason = '',
    int? streamGen,
    bool emitEvent = true,
  }) async {
    if (streamGen != null && streamGen != _eventStreamGen) return;
    _eventStreamGen++;
    _playheadTimer?.cancel();
    _playheadTimer = null;

    final sub = _eventSub;
    _eventSub = null;
    final sock = _eventSocket;
    _eventSocket = null;

    final wasConnected = _connected;
    final shouldEmit =
        emitEvent && !_closed && wasConnected && !_disconnectEmitted;
    if (wasConnected) {
      _connected = false;
    }
    if (shouldEmit) {
      _disconnectEmitted = true;
    }

    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (sock != null) {
      try {
        await sock.close();
      } catch (_) {}
    }

    if (wasConnected && !_connections.isClosed) {
      _connections.add(false);
    }
    if (shouldEmit && !_coreDisconnections.isClosed) {
      _coreDisconnections.add(
        CoreDisconnectEvent(
          graceful: graceful || _gracefulShuttingDown,
          reason: reason,
        ),
      );
    }
  }

  Future<PlayerView> _fetchPlayerView({required bool includeQueue}) async {
    final stateJson = await _rpc(RpcMethod.playerState);
    final cursor = stateJson['cursor']?.toString() ?? '';
    if (cursor.isNotEmpty) _cursor = cursor;

    Map<String, Object?> settingsJson = const {};
    try {
      settingsJson = await _rpc('settings.get');
    } catch (_) {}

    final queueMeta = stateJson['queue'] is Map
        ? Map<String, Object?>.from(stateJson['queue'] as Map)
        : const <String, Object?>{};
    final queueIndex = (queueMeta['index'] as num?)?.toInt() ?? 0;
    final queueRev = queueMeta['queue_revision']?.toString() ?? '';
    if (queueRev.isNotEmpty) _queueRevision = queueRev;

    var queueSongs = _currentView.snapshot.queue;
    if (includeQueue) {
      queueSongs = await _fetchAllQueueSongs();
    }

    final current = _parseOptionalTrack(stateJson['current'], null);
    final durationMs = (stateJson['duration_ms'] as num?)?.toInt() ?? 0;
    final positionMs = (stateJson['position_ms'] as num?)?.toInt() ?? 0;
    final statusStr = stateJson['state']?.toString() ?? 'idle';
    final modeStr = stateJson['mode']?.toString() ?? 'list_loop';
    final volume = (stateJson['volume'] as num?)?.toDouble() ??
        (settingsJson['volume'] as num?)?.toDouble() ??
        0.8;
    final muted = stateJson['muted'] == true || settingsJson['muted'] == true;
    final qualityStr = settingsJson['quality']?.toString() ?? 'auto';
    final autoGain = settingsJson['auto_gain'] == true;
    final compDb = (settingsJson['comp_db'] as num?)?.toDouble() ?? 0;
    final songCompDb = (settingsJson['song_comp_db'] as num?)?.toDouble() ?? 0;
    final rawSleep = settingsJson['sleep_until']?.toString() ?? '';
    final sleepUntil = rawSleep.isEmpty ? null : DateTime.tryParse(rawSleep);

    final status = PlaybackStatus(statusStr);
    return PlayerView(
      playbackId: current?.id,
      playWhenReady: status == PlaybackStatus.valuePlaying ||
          status == PlaybackStatus.valueBuffering,
      notice: '',
      noticeLevel: '',
      snapshot: PlaybackSnapshot(
        queue: queueSongs,
        index: queueIndex < 0 ? 0 : queueIndex,
        current: current,
        state: status,
        positionMs: positionMs,
        durationMs: durationMs,
        mode: PlaybackMode(modeStr),
        volume: volume,
        compDb: compDb,
        songCompDb: songCompDb,
        autoGain: autoGain,
        muted: muted,
        awaiting: status == PlaybackStatus.valueBuffering,
        requestId: 0,
        sleepUntil: sleepUntil,
        quality: Quality(qualityStr),
      ),
    );
  }

  Future<List<Song>> _fetchAllQueueSongs() async {
    const pageSize = 200;
    final songs = <Song>[];
    var offset = 0;
    while (true) {
      final page = await _rpc(RpcMethod.playerQueue, {
        'offset': offset,
        'limit': pageSize,
      });
      final rev = page['queue_revision']?.toString() ?? '';
      if (rev.isNotEmpty) _queueRevision = rev;
      final items = page['items'] as List? ?? const [];
      for (final raw in items) {
        if (raw is! Map) continue;
        final track = _parseOptionalTrack(raw['track'], null);
        if (track != null) songs.add(track);
      }
      final total = (page['total'] as num?)?.toInt() ?? songs.length;
      if (items.isEmpty || songs.length >= total) break;
      offset += items.length;
    }
    return songs;
  }

  Future<Map<String, Object?>> _rpc(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    if (_closed) throw RpcException(RpcCode.closed, '连接已断开');
    return _unixRpcCall(
      socketPath,
      method,
      params,
      timeout: timeoutFor(method),
    );
  }

  // ---- CoreApi ----

  @override
  HelloResult? get helloResult => _helloResult;

  @override
  bool get connected => _connected && !_closed;

  @override
  Stream<bool> get connections => _connections.stream;

  @override
  Stream<PlayerView> get states => _states.stream;

  @override
  Stream<PlaybackClock> get positions => _positions.stream;

  @override
  Stream<String> get notices => _notices.stream;

  @override
  Stream<void> get uiActivations => _uiActivations.stream;

  @override
  Stream<CoreDisconnectEvent> get coreDisconnections =>
      _coreDisconnections.stream;

  @override
  Future<void> reconnectCore() {
    if (_closed) {
      return Future.error(RpcException(RpcCode.closed, '客户端已关闭'));
    }
    final existing = _reconnecting;
    if (existing != null) return existing;
    final run = _reconnectCore().whenComplete(() {
      _reconnecting = null;
    });
    _reconnecting = run;
    return run;
  }

  Future<void> _reconnectCore() async {
    await _handleEventDisconnect(graceful: false, emitEvent: false);
    if (_closed) {
      throw RpcException(RpcCode.closed, '客户端已关闭');
    }
    if (_autoStart) {
      _socketPath = await ensureDaemon(
        dataDir: dataDir,
        binaryPath: _binaryPath,
        timeout: _timeout,
        environment: _environment,
        startDaemon: _startDaemon,
      );
    } else {
      final ok = await probeDaemon(_socketPath, timeout: _timeout);
      if (!ok) {
        throw RpcException(
          RpcCode.unavailable,
          '无法连接到 zero daemon（socket: $_socketPath）',
        );
      }
    }
    if (_closed) {
      throw RpcException(RpcCode.closed, '客户端已关闭');
    }
    _cursor = '';
    _queueRevision = '';
    _gracefulShuttingDown = false;
    _disconnectEmitted = false;
    await _initialize();
    if (!_changes.isClosed) {
      _changes.add('library.changed');
      _changes.add('settings.changed');
    }
  }

  @override
  Stream<String> get changes => _changes.stream;

  @override
  Future<HelloResult> hello({
    required String token,
    required String platform,
    required List<String> engineCapabilities,
  }) async {
    final existing = _helloResult;
    if (existing != null) return existing;
    await _initialize();
    return _helloResult!;
  }

  @override
  Future<void> cancel(int rpcId) async {}

  @override
  Future<PlaylistList> playlists() async =>
      PlaylistList.fromJson(await _rpc(RpcMethod.playlists));

  @override
  Future<SongPage> songs({
    required String playlistId,
    required int offset,
    required int limit,
  }) async => SongPage.fromJson(
    await _rpc(RpcMethod.songs, {
      'playlist_id': playlistId,
      'offset': offset,
      'limit': limit,
    }),
  );

  @override
  Future<SearchView> search({
    required String keyword,
    required int page,
    String source = '',
  }) async => SearchView.fromJson(
    await _rpc(RpcMethod.search, {
      'keyword': keyword,
      'page': page,
      'source': source,
    }),
  );

  @override
  Future<LinkView> openLink(String text) async =>
      LinkView.fromJson(await _rpc(RpcMethod.openLink, {'text': text}));

  @override
  Future<Accepted> play({
    String songId = '',
    Song? song,
    List<Song>? queue,
    int queueIndex = -1,
    int startAtMs = 0,
  }) async {
    final params = <String, Object?>{};
    if (startAtMs > 0) params['start_at_ms'] = startAtMs;
    if (queueIndex >= 0) {
      params['queue_index'] = queueIndex;
      if (_queueRevision.isNotEmpty) params['queue_revision'] = _queueRevision;
    } else if (songId.isNotEmpty) {
      params['song_id'] = songId;
    } else if (song != null) {
      if (song.id.isNotEmpty) {
        params['song_id'] = song.id;
      } else {
        params['track_ref'] = _trackRefMap(song);
      }
    }
    return Accepted.fromJson(await _rpc(RpcMethod.play, params));
  }

  @override
  Future<Accepted> toggle() async =>
      Accepted.fromJson(await _rpc(RpcMethod.toggle));

  @override
  Future<void> pause() async {
    await _rpc(RpcMethod.pause);
  }

  @override
  Future<void> stop() async {
    await _rpc(RpcMethod.stop);
  }

  @override
  Future<void> resume() async {
    await _rpc(RpcMethod.resume);
  }

  @override
  Future<Accepted> next() async =>
      Accepted.fromJson(await _rpc(RpcMethod.next));

  @override
  Future<Accepted> previous() async =>
      Accepted.fromJson(await _rpc(RpcMethod.previous));

  @override
  Future<void> seek(int positionMs) async {
    await _rpc(RpcMethod.seek, {'position_ms': positionMs});
  }

  @override
  Future<void> setVolume(double volume) async {
    await _rpc(RpcMethod.volume, {'volume': volume});
  }

  @override
  Future<void> setMode(String mode) async {
    await _rpc(RpcMethod.mode, {'mode': mode});
  }

  @override
  Future<int> enqueue(Song song) async {
    final res = await _rpc(RpcMethod.enqueue, _songLocatorParams(song));
    return (res['index'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<int> insertNext(Song song) async {
    final res = await _rpc(RpcMethod.insertNext, _songLocatorParams(song));
    return (res['index'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<void> removeQueueAt(int index) async {
    await _rpc(RpcMethod.queueRemove, {
      'index': index,
      if (_queueRevision.isNotEmpty) 'queue_revision': _queueRevision,
    });
  }

  @override
  Future<void> moveQueue(int index, int delta) async {
    await _rpc(RpcMethod.queueMove, {
      'index': index,
      'delta': delta,
      if (_queueRevision.isNotEmpty) 'queue_revision': _queueRevision,
    });
  }

  @override
  Future<void> clearQueue() async {
    await _rpc(RpcMethod.queueClear);
  }

  @override
  Future<PlayerView> playerState() async {
    final view = await _fetchPlayerView(includeQueue: true);
    _applyView(view, emitPosition: true);
    return view;
  }

  /// v1 桌面端关闭 GUI 只断开前端连接，不终止后台 `zero daemon`。
  @override
  Future<void> quit() => close();

  @override
  Future<Map<String, Object?>> featureCall(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == 'settings.gui.get') {
      return _readLocalGuiSettings();
    }
    if (method == 'settings.gui.set') {
      final raw = params['settings'];
      if (raw is Map) {
        await _writeLocalGuiSettings(Map<String, Object?>.from(raw));
      }
      return const {};
    }
    if (method == 'settings.set') {
      return _rpc(method, _translateSettingsSet(params));
    }
    return _rpc(method, params);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _handleEventDisconnect(graceful: true, emitEvent: false);
    if (!_connections.isClosed) await _connections.close();
    if (!_states.isClosed) await _states.close();
    if (!_positions.isClosed) await _positions.close();
    if (!_notices.isClosed) await _notices.close();
    if (!_changes.isClosed) await _changes.close();
    if (!_uiActivations.isClosed) await _uiActivations.close();
    if (!_coreDisconnections.isClosed) await _coreDisconnections.close();
  }

  File get _guiSettingsFile =>
      File('${_trimTrailingSlash(dataDir)}/gui_settings.json');

  Future<Map<String, Object?>> _readLocalGuiSettings() async {
    final defaults = <String, Object?>{
      'theme': 'system',
      'palette': 'zero-red',
      'accent': '',
      'close_action': 'quit',
      'on_core_disconnect': 'smart',
      'shortcuts': const <String, String>{},
      'window': '',
      'haptics': true,
    };
    try {
      if (await _guiSettingsFile.exists()) {
        final decoded = jsonDecode(await _guiSettingsFile.readAsString());
        if (decoded is Map) {
          final merged = <String, Object?>{
            ...defaults,
            ...Map<String, Object?>.from(decoded),
          };
          merged['on_core_disconnect'] = _normalizeOnCoreDisconnect(
            merged['on_core_disconnect']?.toString(),
          );
          return merged;
        }
      }
    } catch (_) {}
    return defaults;
  }

  Future<void> _writeLocalGuiSettings(Map<String, Object?> settings) async {
    final current = await _readLocalGuiSettings();
    final merged = <String, Object?>{...current, ...settings};
    merged['on_core_disconnect'] = _normalizeOnCoreDisconnect(
      merged['on_core_disconnect']?.toString(),
    );
    await Directory(dataDir).create(recursive: true);
    await _guiSettingsFile.writeAsString(jsonEncode(merged));
  }
}

String _normalizeOnCoreDisconnect(String? raw) => switch (raw) {
  'prompt' => 'prompt',
  'quit' => 'quit',
  _ => 'smart',
};

Map<String, Object?> _translateSettingsSet(Map<String, Object?> params) {
  final key = params['key']?.toString() ?? '';
  final raw = params['value'];
  switch (key) {
    case 'mute':
    case 'muted':
    case 'auto_gain':
    case 'local_first':
      final boolVal = raw is bool ? raw : (raw is num ? raw != 0 : false);
      return {'key': key == 'muted' ? 'mute' : key, 'value': boolVal};
    case 'quality':
      if (raw is String) return {'key': 'quality', 'value': raw};
      final idx = (raw as num?)?.toInt() ?? 0;
      const names = {0: 'auto', 1: 'high', 2: 'lossless'};
      return {'key': 'quality', 'value': names[idx] ?? 'auto'};
    case 'comp':
      return {'key': 'comp_db', 'value': raw};
    case 'song_comp':
      return {'key': 'song_comp_db', 'value': raw};
    case 'sleep':
      return {'key': 'sleep_minutes', 'value': raw};
    default:
      return params;
  }
}

Map<String, Object?> _songLocatorParams(Song song) {
  if (song.id.isNotEmpty) return {'song_id': song.id};
  return {'track_ref': _trackRefMap(song)};
}

Map<String, Object?> _trackRefMap(Song song) => {
  'source': song.source.value,
  'external_id': song.remoteId,
  'page': song.page,
  'cid': song.cid.toInt(),
};

Song? _parseOptionalTrack(Object? raw, Song? fallback) {
  if (raw == null) return null;
  if (raw is! Map) return fallback;
  final map = Map<String, Object?>.from(raw);
  final id = map['id']?.toString() ?? '';
  if (id.isEmpty) return fallback;
  final sameFallback = fallback != null && fallback.id == id ? fallback : null;
  return Song(
    id: id,
    source: SourceID(
      map['source']?.toString() ?? sameFallback?.source.value ?? 'local',
    ),
    remoteId: map['remote_id']?.toString() ?? sameFallback?.remoteId ?? '',
    page: (map['page'] as num?)?.toInt() ?? sameFallback?.page ?? 0,
    cid: map['cid'] != null
        ? BigInt.tryParse(map['cid'].toString()) ?? BigInt.zero
        : (sameFallback?.cid ?? BigInt.zero),
    title: map['title']?.toString() ?? sameFallback?.title ?? '',
    artist: map['artist']?.toString() ?? sameFallback?.artist ?? '',
    album: map['album']?.toString() ?? sameFallback?.album ?? '',
    durationMs:
        (map['duration_ms'] as num?)?.toInt() ?? sameFallback?.durationMs ?? 0,
    cover: map['cover']?.toString() ?? sameFallback?.cover ?? '',
    addedAt: sameFallback?.addedAt,
  );
}

PlayerView _emptyPlayerView() => PlayerView(
  playbackId: null,
  playWhenReady: false,
  notice: '',
  noticeLevel: '',
  snapshot: PlaybackSnapshot(
    queue: const [],
    index: 0,
    current: null,
    state: PlaybackStatus.valueIdle,
    positionMs: 0,
    durationMs: 0,
    mode: PlaybackMode.valueListLoop,
    volume: 0.8,
    compDb: 0,
    songCompDb: 0,
    autoGain: false,
    muted: false,
    awaiting: false,
    requestId: 0,
    quality: Quality.valueAuto,
  ),
);

PlayerView _copyView(
  PlayerView base, {
  PlaybackStatus? state,
  int? positionMs,
  int? durationMs,
  Song? current,
  bool keepCurrent = true,
  PlaybackMode? mode,
  double? volume,
  bool? muted,
  bool? autoGain,
  double? compDb,
  double? songCompDb,
  Quality? quality,
  DateTime? sleepUntil,
  bool keepSleepUntil = true,
}) {
  final snap = base.snapshot;
  final nextState = state ?? snap.state;
  final nextCurrent = keepCurrent ? (current ?? snap.current) : current;
  return PlayerView(
    playbackId: nextCurrent?.id,
    playWhenReady: nextState == PlaybackStatus.valuePlaying ||
        nextState == PlaybackStatus.valueBuffering,
    notice: base.notice,
    noticeLevel: base.noticeLevel,
    snapshot: PlaybackSnapshot(
      queue: snap.queue,
      index: snap.index,
      current: nextCurrent,
      state: nextState,
      positionMs: positionMs ?? snap.positionMs,
      durationMs: durationMs ?? snap.durationMs,
      mode: mode ?? snap.mode,
      volume: volume ?? snap.volume,
      compDb: compDb ?? snap.compDb,
      songCompDb: songCompDb ?? snap.songCompDb,
      autoGain: autoGain ?? snap.autoGain,
      muted: muted ?? snap.muted,
      awaiting: nextState == PlaybackStatus.valueBuffering,
      requestId: snap.requestId,
      sleepUntil: keepSleepUntil ? (sleepUntil ?? snap.sleepUntil) : sleepUntil,
      quality: quality ?? snap.quality,
    ),
  );
}

String _resolveDaemonBinary({
  String? explicit,
  required Map<String, String> environment,
}) {
  final trimmed = (explicit ?? '').trim();
  if (trimmed.isNotEmpty) return trimmed;
  final fromEnv = (environment['ZERO_DAEMON_BIN'] ??
          environment['ZERO_BIN'] ??
          '')
      .trim();
  if (fromEnv.isNotEmpty) return fromEnv;
  try {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final sibling = File('$exeDir/zero');
    if (sibling.existsSync()) return sibling.path;
  } catch (_) {}
  return 'zero';
}

String _trimTrailingSlash(String value) {
  var end = value.length;
  while (end > 1 && value.codeUnitAt(end - 1) == 47) {
    end--;
  }
  return value.substring(0, end);
}

Future<Map<String, Object?>> _unixRpcCall(
  String socketPath,
  String method,
  Map<String, Object?> params, {
  required Duration timeout,
}) async {
  final socket = await Socket.connect(
    InternetAddress(socketPath, type: InternetAddressType.unix),
    0,
    timeout: timeout,
  );
  try {
    final req = jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': method,
      'params': params,
    });
    socket.add(utf8.encode('$req\n'));
    await socket.flush();

    final line = await _readFirstLine(socket).timeout(timeout);
    final decoded = jsonDecode(line);
    if (decoded is! Map) {
      throw RpcException(RpcCode.internal, '响应不是有效的 JSON 对象');
    }
    final map = Map<String, Object?>.from(decoded);
    final rawErr = map['error'];
    if (rawErr is Map) {
      throw RpcException(
        (rawErr['code'] as num?)?.toInt() ?? RpcCode.internal,
        rawErr['message']?.toString() ?? 'RPC 调用失败',
        data: rawErr['data'] is Map
            ? Map<String, Object?>.from(rawErr['data'] as Map)
            : const {},
      );
    }
    final result = map['result'];
    if (result is Map) return Map<String, Object?>.from(result);
    return const {};
  } finally {
    try {
      await socket.close();
    } catch (_) {}
  }
}

Future<String> _readFirstLine(Socket socket) {
  final completer = Completer<String>();
  final buffer = <int>[];
  late final StreamSubscription<List<int>> sub;
  sub = socket.listen(
    (chunk) {
      for (final byte in chunk) {
        if (byte == 10) {
          var line = utf8.decode(buffer);
          if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
          unawaited(sub.cancel());
          if (!completer.isCompleted) completer.complete(line);
          return;
        }
        buffer.add(byte);
        if (buffer.length > rpcMaxFrameBytes) {
          unawaited(sub.cancel());
          if (!completer.isCompleted) {
            completer.completeError(
              RpcException(RpcCode.internal, '响应帧超过大小限制'),
            );
          }
          return;
        }
      }
    },
    onError: (Object error) {
      if (!completer.isCompleted) completer.completeError(error);
    },
    onDone: () {
      if (!completer.isCompleted) {
        if (buffer.isNotEmpty) {
          completer.complete(utf8.decode(buffer).trim());
        } else {
          completer.completeError(RpcException(RpcCode.closed, '连接已关闭'));
        }
      }
    },
  );
  return completer.future;
}
