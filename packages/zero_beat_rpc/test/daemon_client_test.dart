import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zero_beat_core/zero_beat_core.dart';
import 'package:zero_beat_rpc/client.dart';
import 'package:zero_beat_rpc/zero_beat_rpc.dart';

void main() {
  test('resolveDaemonDataDir prefers ZERO_DATA_DIR then XDG then HOME', () {
    expect(
      resolveDaemonDataDir(
        environment: {
          'ZERO_DATA_DIR': '/tmp/custom-zero/',
          'XDG_CONFIG_HOME': '/tmp/xdg',
          'HOME': '/home/tester',
        },
      ),
      '/tmp/custom-zero/',
    );
    expect(
      resolveDaemonDataDir(
        environment: {
          'XDG_CONFIG_HOME': '/tmp/xdg',
          'HOME': '/home/tester',
        },
      ),
      '/tmp/xdg/zero-beat',
    );
    expect(
      resolveDaemonDataDir(environment: {'HOME': '/home/tester'}),
      '/home/tester/.config/zero-beat',
    );
  });

  test(
    'DaemonClient connects, auto-starts, receives playback and ui.activate events',
    () async {
      final dir = await Directory.systemTemp.createTemp('zero-daemon-test-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final sockPath = '${dir.path}/control.sock';
      ServerSocket? server;
      Socket? eventConn;
      var startedCalls = 0;

      Future<void> startFakeDaemon() async {
        server = await ServerSocket.bind(
          InternetAddress(sockPath, type: InternetAddressType.unix),
          0,
        );
        server!.listen((conn) async {
          final line = await utf8.decoder
              .bind(conn)
              .transform(const LineSplitter())
              .first;
          final req = jsonDecode(line) as Map<String, Object?>;
          final method = req['method'] as String;
          final id = req['id'];

          void reply(Object result) {
            conn.add(
              utf8.encode(
                '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n',
              ),
            );
          }

          switch (method) {
            case 'core.info':
              reply({
                'version': '1.0.0-test',
                'pid': pid,
                'data_dir': dir.path,
                'socket_path': sockPath,
                'capabilities': ['rpc', 'events', 'unix_socket'],
              });
              await conn.close();
            case 'player.state':
              reply({
                'current': {
                  'id': 'song-1',
                  'title': 'Song One',
                  'artist': 'Artist',
                  'source': 'local',
                },
                'state': 'paused',
                'position_ms': 1000,
                'duration_ms': 180000,
                'mode': 'list_loop',
                'volume': 0.75,
                'muted': false,
                'cursor': 'inst:1',
                'queue': {'length': 1, 'index': 0, 'queue_revision': 'inst:0'},
              });
              await conn.close();
            case 'player.queue':
              reply({
                'items': [
                  {
                    'index': 0,
                    'track': {
                      'id': 'song-1',
                      'title': 'Song One',
                      'artist': 'Artist',
                      'source': 'local',
                    },
                  },
                ],
                'offset': 0,
                'limit': 200,
                'total': 1,
                'index': 0,
                'queue_revision': 'inst:0',
              });
              await conn.close();
            case 'settings.get':
              reply({
                'volume': 0.75,
                'muted': false,
                'quality': 'auto',
                'auto_gain': false,
                'local_first': false,
                'comp_db': 0.0,
                'song_comp_db': 0.0,
              });
              await conn.close();
            case 'events.subscribe':
              eventConn = conn;
              reply({});
              await conn.flush();
            default:
              reply({});
              await conn.close();
          }
        });
      }

      addTearDown(() async {
        await eventConn?.close();
        await server?.close();
      });

      final client = await DaemonClient.connect(
        dataDir: dir.path,
        startDaemon: (binary, args, dataDir) async {
          startedCalls++;
          await startFakeDaemon();
        },
      );
      addTearDown(client.close);

      expect(startedCalls, 1);
      expect(client.connected, isTrue);
      expect(client.helloResult?.coreVersion, '1.0.0-test');
      expect(client.helloResult?.player.snapshot.current?.id, 'song-1');

      final positions = <PlaybackClock>[];
      final states = <PlayerView>[];
      var activated = 0;
      final pSub = client.positions.listen(positions.add);
      final sSub = client.states.listen(states.add);
      final aSub = client.uiActivations.listen((_) => activated++);
      addTearDown(() async {
        await pSub.cancel();
        await sSub.cancel();
        await aSub.cancel();
      });

      void pushEvents(List<Map<String, Object?>> events, String cursor) {
        eventConn!.add(
          utf8.encode(
            '${jsonEncode({
              'jsonrpc': '2.0',
              'method': 'events.batch',
              'params': {'events': events, 'cursor': cursor},
            })}\n',
          ),
        );
      }

      pushEvents([
        {
          'seq': 2,
          'type': 'playback.seeked',
          'data': {
            'position_ms': 6000,
            'duration_ms': 180000,
            'state': 'playing',
            'track': {'id': 'song-1', 'title': 'Song One', 'artist': 'Artist', 'source': 'local'},
          },
        },
        {'seq': 3, 'type': 'ui.activate', 'data': {}},
      ], 'inst:3');

      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(positions.any((c) => c.positionMs >= 6000), isTrue);
      expect(
        states.any((v) => v.snapshot.state == PlaybackStatus.valuePlaying),
        isTrue,
      );
      expect(activated, 1);
    },
    onPlatform: {'windows': const Skip('Unix socket daemon test')},
  );

  test(
    'DaemonClient handles core.shutting_down gracefully without duplicate events or auto-restart',
    () async {
      final dir = await Directory.systemTemp.createTemp('zero-daemon-graceful-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final sockPath = '${dir.path}/control.sock';
      ServerSocket? server;
      Socket? eventConn;
      var startedCalls = 0;

      Future<void> startFakeDaemon() async {
        server = await ServerSocket.bind(
          InternetAddress(sockPath, type: InternetAddressType.unix),
          0,
        );
        server!.listen((conn) async {
          final line = await utf8.decoder
              .bind(conn)
              .transform(const LineSplitter())
              .first;
          final req = jsonDecode(line) as Map<String, Object?>;
          final method = req['method'] as String;
          final id = req['id'];

          void reply(Object result) {
            conn.add(
              utf8.encode(
                '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n',
              ),
            );
          }

          switch (method) {
            case 'core.info':
              reply({
                'version': '1.0.0-test',
                'pid': pid,
                'data_dir': dir.path,
                'socket_path': sockPath,
                'capabilities': ['rpc', 'events', 'unix_socket'],
              });
              await conn.close();
            case 'player.state':
              reply({
                'current': {
                  'id': 'song-1',
                  'title': 'Song One',
                  'artist': 'Artist',
                  'source': 'local',
                },
                'state': 'playing',
                'position_ms': 2000,
                'duration_ms': 180000,
                'mode': 'list_loop',
                'volume': 0.75,
                'muted': false,
                'cursor': 'inst:1',
                'queue': {'length': 1, 'index': 0, 'queue_revision': 'inst:0'},
              });
              await conn.close();
            case 'player.queue':
              reply({
                'items': [],
                'offset': 0,
                'limit': 200,
                'total': 0,
                'index': 0,
                'queue_revision': 'inst:0',
              });
              await conn.close();
            case 'settings.get':
              reply({'volume': 0.75, 'muted': false, 'quality': 'auto'});
              await conn.close();
            case 'events.subscribe':
              eventConn = conn;
              reply({});
              await conn.flush();
            default:
              reply({});
              await conn.close();
          }
        });
      }

      addTearDown(() async {
        await eventConn?.close();
        await server?.close();
      });

      final client = await DaemonClient.connect(
        dataDir: dir.path,
        startDaemon: (binary, args, dataDir) async {
          startedCalls++;
          await startFakeDaemon();
        },
      );
      addTearDown(client.close);

      final disconnects = <CoreDisconnectEvent>[];
      final connections = <bool>[];
      final positions = <PlaybackClock>[];
      final dSub = client.coreDisconnections.listen(disconnects.add);
      final cSub = client.connections.listen(connections.add);
      final pSub = client.positions.listen(positions.add);
      addTearDown(() async {
        await dSub.cancel();
        await cSub.cancel();
        await pSub.cancel();
      });

      eventConn!.add(
        utf8.encode(
          '${jsonEncode({
            'jsonrpc': '2.0',
            'method': 'events.batch',
            'params': {
              'events': [
                {
                  'seq': 2,
                  'type': 'core.shutting_down',
                  'data': {'reason': 'signal'},
                },
              ],
              'cursor': 'inst:2',
            },
          })}\n',
        ),
      );
      await eventConn!.flush();
      await eventConn!.close();

      await Future<void>.delayed(const Duration(milliseconds: 80));
      final positionsAfterDisconnect = positions.length;
      await Future<void>.delayed(const Duration(milliseconds: 320));

      expect(disconnects, hasLength(1));
      expect(disconnects.first.graceful, isTrue);
      expect(disconnects.first.reason, 'signal');
      expect(client.connected, isFalse);
      expect(connections, contains(false));
      expect(startedCalls, 1);
      expect(positions.length, positionsAfterDisconnect);
    },
    onPlatform: {'windows': const Skip('Unix socket daemon test')},
  );

  test(
    'DaemonClient detects unexpected disconnect and recovers via reconnectCore',
    () async {
      final dir = await Directory.systemTemp.createTemp('zero-daemon-reconn-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final sockPath = '${dir.path}/control.sock';
      ServerSocket? server;
      Socket? eventConn;
      var startedCalls = 0;

      Future<void> startFakeDaemon({required String songId}) async {
        final sockFile = File(sockPath);
        if (await sockFile.exists()) await sockFile.delete();
        server = await ServerSocket.bind(
          InternetAddress(sockPath, type: InternetAddressType.unix),
          0,
        );
        server!.listen((conn) async {
          final line = await utf8.decoder
              .bind(conn)
              .transform(const LineSplitter())
              .first;
          final req = jsonDecode(line) as Map<String, Object?>;
          final method = req['method'] as String;
          final id = req['id'];

          void reply(Object result) {
            conn.add(
              utf8.encode(
                '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n',
              ),
            );
          }

          switch (method) {
            case 'core.info':
              reply({
                'version': '1.0.0-test-$startedCalls',
                'pid': pid,
                'data_dir': dir.path,
                'socket_path': sockPath,
                'capabilities': ['rpc', 'events', 'unix_socket'],
              });
              await conn.close();
            case 'player.state':
              reply({
                'current': {
                  'id': songId,
                  'title': 'Track $songId',
                  'artist': 'Artist',
                  'source': 'local',
                },
                'state': 'playing',
                'position_ms': 5000,
                'duration_ms': 180000,
                'mode': 'list_loop',
                'volume': 0.8,
                'muted': false,
                'cursor': 'inst:1',
                'queue': {'length': 1, 'index': 0, 'queue_revision': 'inst:1'},
              });
              await conn.close();
            case 'player.queue':
              reply({
                'items': [
                  {
                    'index': 0,
                    'track': {
                      'id': songId,
                      'title': 'Track $songId',
                      'artist': 'Artist',
                      'source': 'local',
                    },
                  },
                ],
                'offset': 0,
                'limit': 200,
                'total': 1,
                'index': 0,
                'queue_revision': 'inst:1',
              });
              await conn.close();
            case 'settings.get':
              reply({'volume': 0.8, 'muted': false, 'quality': 'auto'});
              await conn.close();
            case 'events.subscribe':
              eventConn = conn;
              reply({});
              await conn.flush();
            default:
              reply({});
              await conn.close();
          }
        });
      }

      addTearDown(() async {
        await eventConn?.close();
        await server?.close();
      });

      final client = await DaemonClient.connect(
        dataDir: dir.path,
        startDaemon: (binary, args, dataDir) async {
          startedCalls++;
          await startFakeDaemon(songId: 'song-$startedCalls');
        },
      );
      addTearDown(client.close);

      // Verify local gui_settings.json defaults and preservation of on_core_disconnect.
      final initialSettings = await client.featureCall('settings.gui.get', const {});
      expect(initialSettings['on_core_disconnect'], 'smart');
      await client.featureCall('settings.gui.set', {
        'settings': {'on_core_disconnect': 'prompt'},
      });
      await client.featureCall('settings.gui.set', {
        'settings': {'theme': 'dark'},
      });
      final updatedSettings = await client.featureCall('settings.gui.get', const {});
      expect(updatedSettings['theme'], 'dark');
      expect(updatedSettings['on_core_disconnect'], 'prompt');

      final disconnects = <CoreDisconnectEvent>[];
      final connections = <bool>[];
      final positions = <PlaybackClock>[];
      var activated = 0;
      final dSub = client.coreDisconnections.listen(disconnects.add);
      final cSub = client.connections.listen(connections.add);
      final pSub = client.positions.listen(positions.add);
      final aSub = client.uiActivations.listen((_) => activated++);
      addTearDown(() async {
        await dSub.cancel();
        await cSub.cancel();
        await pSub.cancel();
        await aSub.cancel();
      });

      // Simulate unexpected daemon crash (EOF without core.shutting_down).
      await eventConn!.close();
      eventConn = null;
      await server!.close();
      server = null;
      final sockFile = File(sockPath);
      if (await sockFile.exists()) await sockFile.delete();

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(disconnects, hasLength(1));
      expect(disconnects.first.graceful, isFalse);
      expect(client.connected, isFalse);

      // Reconnect should re-launch daemon, re-fetch snapshot/queue, and resume interpolation + events.
      await client.reconnectCore();
      expect(startedCalls, 2);
      expect(client.connected, isTrue);
      expect(connections.last, isTrue);
      expect(client.helloResult?.coreVersion, '1.0.0-test-2');
      expect(client.helloResult?.player.snapshot.current?.id, 'song-2');

      final beforeTicks = positions.length;
      await Future<void>.delayed(const Duration(milliseconds: 320));
      expect(positions.length, greaterThan(beforeTicks));

      eventConn!.add(
        utf8.encode(
          '${jsonEncode({
            'jsonrpc': '2.0',
            'method': 'events.batch',
            'params': {
              'events': [
                {'seq': 2, 'type': 'ui.activate', 'data': {}},
              ],
              'cursor': 'inst:2',
            },
          })}\n',
        ),
      );
      await eventConn!.flush();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(activated, 1);
    },
    onPlatform: {'windows': const Skip('Unix socket daemon test')},
  );
}
