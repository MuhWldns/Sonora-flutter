library;

import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sonora_flutter/data/music_models.dart';
import 'package:sonora_flutter/data/youtube_music_service.dart';
import 'package:sonora_flutter/data/youtube_session.dart';
import 'package:sonora_flutter/ui/player/player_controller.dart';

import 'blackbox_ui_test.dart' show FakeSonoraAudioHandler;

class _Pemutar extends FakeSonoraAudioHandler {
  final siap = Completer<void>();
  int percobaan = 0;

  @override
  Future<void> playItems(List<MusicItem> items, {int startIndex = 0}) async {
    if (++percobaan == 1) {
      await siap.future;
      error.value = 'Gagal memuat audio.';
      playbackState.add(PlaybackState(errorMessage: error.value));
      return;
    }
    error.value = null;
    await super.playItems(items, startIndex: startIndex);
  }
}

void main() {
  test(
    'Pemutar anonim memakai konteks pencarian dan memeriksa audio langsung',
    () async {
      final requests = <http.Request>[];
      final service = YouTubeMusicService(
        httpClient: MockClient((request) async {
          requests.add(request);
          if (request.method == 'GET') {
            return http.Response.bytes(
              [2, 3],
              206,
              headers: {'content-type': 'audio/mp4'},
            );
          }
          final data = request.url.path.endsWith('search')
              ? {
                  'responseContext': {'visitorData': 'pengunjung'},
                }
              : {
                  'playabilityStatus': {'status': 'OK'},
                  'streamingData': {
                    'adaptiveFormats': [
                      {
                        'mimeType': 'audio/mp4',
                        'url':
                            'https://media.googlevideo.com/uji?c=WEB_REMIX&clen=4000000',
                      },
                    ],
                  },
                };
          return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        }),
      );
      addTearDown(service.dispose);
      await service.search('Uji');
      expect((await service.resolveStreamUri('uji'))?.path, '/uji');
      expect(requests[1].headers['x-goog-visitor-id'], 'pengunjung');
      expect(requests[1].headers['cookie'], isNull);
      expect(requests.last.headers['range'], isNull);
      expect(requests.last.headers['x-goog-visitor-id'], isNull);
    },
  );

  test('Pencarian publik tidak memakai kunci lama yang ditolak', () async {
    final service = YouTubeMusicService(
      httpClient: MockClient((request) async {
        expect(request.url.path, '/youtubei/v1/search');
        expect(request.url.queryParameters, isNot(contains('key')));
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'videoRenderer': {
                'videoId': 'uji',
                'title': {'simpleText': 'Uji suara'},
              },
            }),
          ),
          200,
        );
      }),
    );
    addTearDown(service.dispose);
    expect((await service.search('Uji suara')).single.videoId, 'uji');
  });

  test('Pilihan tetap terlihat saat gagal dan bisa dimuat ulang', () async {
    final handler = _Pemutar();
    final player = PlayerController(handler);
    addTearDown(handler.dispose);
    addTearDown(player.dispose);
    final load = player.playQueue(const [
      MusicItem(type: 'album', title: 'Koleksi'),
      MusicItem(type: 'song', title: 'Satu', videoId: 'a'),
      MusicItem(type: 'song', title: 'Dua', videoId: 'b'),
    ], startIndex: 2);
    handler.queue.add([]);
    handler.mediaItem.add(null);
    await Future<void>.delayed(Duration.zero);
    expect(player.snapshot.current?.videoId, 'b');
    expect(player.snapshot.buffering, isTrue);
    handler.siap.complete();
    await load;
    await Future<void>.delayed(Duration.zero);
    expect(player.snapshot.error, isNotNull);
    expect(player.snapshot.buffering, isFalse);
    expect(player.snapshot.current?.videoId, 'b');
    await player.togglePlay();
    await Future<void>.delayed(Duration.zero);
    expect(handler.percobaan, 2);
    expect(player.snapshot.current?.videoId, 'b');
    expect(player.snapshot.error, isNull);
    expect(player.snapshot.playing, isTrue);
  });

  test(
    'Pemutaran tidak mengirim sesi akun dan cache hanya menyimpan audio valid',
    () async {
      var requests = 0;
      final probes = <String>[];
      final service = YouTubeMusicService(
        httpClient: MockClient((request) async {
          if (request.method == 'POST') {
            requests++;
            expect(request.url.host, 'music.youtube.com');
            expect(request.headers['cookie'], isNull);
            expect(request.headers['authorization'], isNull);
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'playabilityStatus': {'status': 'OK'},
                  'streamingData': {
                    'adaptiveFormats': [
                      for (final name in ['opus', 'html', 'kosong', 'aac'])
                        {
                          'mimeType': name == 'opus'
                              ? 'audio/webm'
                              : 'audio/mp4',
                          'bitrate': {
                            'opus': 400,
                            'html': 300,
                            'kosong': 200,
                            'aac': 100,
                          }[name],
                          'url':
                              'https://media.googlevideo.com/$name?c=WEB_REMIX',
                        },
                    ],
                  },
                }),
              ),
              200,
            );
          }
          probes.add(request.url.path);
          expect(request.headers['cookie'], isNull);
          expect(request.headers['authorization'], isNull);
          expect(request.headers['origin'], youtubeMusicOrigin);
          return http.Response.bytes(
            request.url.path == '/kosong' ? [] : [1, 2, 3],
            200,
            headers: {
              'content-type': request.url.path == '/html'
                  ? 'text/html'
                  : 'audio/mp4',
            },
          );
        }),
      );
      addTearDown(service.dispose);
      service.sessionProvider = () async => const YoutubeSession(
        cookie: 'SAPISID=uji',
        dataSyncId: '',
        authUser: '0',
        visitorData: '',
        clientVersion: '1',
      );
      expect((await service.resolveStreamUri('uji'))?.path, '/aac');
      expect(probes, ['/html', '/kosong', '/aac']);
      await service.resolveStreamUri('uji');
      expect(requests, 1);
      service.invalidateStream('uji');
      await service.resolveStreamUri('uji');
      expect(requests, 2);
    },
  );
}
