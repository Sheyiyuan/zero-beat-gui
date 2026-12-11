import 'package:zero_beat_core/zero_beat_core.dart';

import 'models.dart';

/// 核心服务断开连接事件，用于区分优雅退出 (`core.shutting_down`) 与意外断连。
class CoreDisconnectEvent {
  const CoreDisconnectEvent({
    required this.graceful,
    this.reason = '',
  });

  final bool graceful;
  final String reason;

  @override
  bool operator ==(Object other) =>
      other is CoreDisconnectEvent &&
      other.graceful == graceful &&
      other.reason == reason;

  @override
  int get hashCode => Object.hash(graceful, reason);

  @override
  String toString() =>
      'CoreDisconnectEvent(graceful: $graceful, reason: $reason)';
}

/// UI 使用的核心门面。播放进度来自 [positions]，其余播放状态来自 [states] 与 [playerState]。
abstract interface class CoreApi {
  Future<HelloResult> hello({
    required String token,
    required String platform,
    required List<String> engineCapabilities,
  });

  Future<void> cancel(int rpcId);

  Future<PlaylistList> playlists();

  Future<SongPage> songs({
    required String playlistId,
    required int offset,
    required int limit,
  });

  Future<SearchView> search({
    required String keyword,
    required int page,
    String source = '',
  });

  Future<LinkView> openLink(String text);

  Future<Accepted> play({
    String songId = '',
    Song? song,
    List<Song>? queue,
    int queueIndex = -1,
    int startAtMs = 0,
  });

  Future<Accepted> toggle();
  Future<void> pause();
  Future<void> stop();
  Future<void> resume();
  Future<Accepted> next();
  Future<Accepted> previous();
  Future<void> seek(int positionMs);
  Future<void> setVolume(double volume);
  Future<void> setMode(String mode);
  Future<int> enqueue(Song song);
  Future<int> insertNext(Song song);
  Future<void> removeQueueAt(int index);
  Future<void> moveQueue(int index, int delta);
  Future<void> clearQueue();
  Future<PlayerView> playerState();
  Future<void> quit();

  HelloResult? get helloResult;
  Stream<bool> get connections;

  Stream<PlayerView> get states;

  /// Playhead updates. These do not repeat the queue.
  Stream<PlaybackClock> get positions;

  Stream<String> get notices;

  /// Core 广播的窗口唤起事件（如 Linux 托盘点击时发送的 `ui.activate`）。
  Stream<void> get uiActivations;

  /// 核心断开连接事件流（区分优雅退出与意外断开）。
  Stream<CoreDisconnectEvent> get coreDisconnections;

  /// 重新拉起或探测核心服务，恢复初始快照与事件流订阅。
  Future<void> reconnectCore();

  /// 连接已断开。重连后必须重新 hello 并拉取快照，不能重放队列里的命令。
  bool get connected;

  Future<void> close();
}
