library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'music_models.dart';
import 'youtube_session.dart';

class _AccessRestricted implements Exception {
  const _AccessRestricted();
}

/// Item cache stream URL direct dari YouTube CDN (GoogleVideo).
class _CachedStream {
  const _CachedStream({required this.uri, required this.expiresAt});

  final Uri uri;
  final DateTime expiresAt;

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

/// Layanan mandiri YouTube Music langsung dari klien.
///
/// Berjalan langsung dari perangkat klien tanpa membutuhkan proxy server VPS.
/// Mengambil stream audio dengan bitrate tertinggi langsung dari CDN YouTube
/// (GoogleVideo) dan menangani pencarian audio mandiri.
class YouTubeMusicService {
  YouTubeMusicService({YoutubeExplode? client, http.Client? httpClient})
    : _yt = client ?? YoutubeExplode(),
      _http = httpClient ?? http.Client();

  final YoutubeExplode _yt;
  final http.Client _http;
  final _streamCache = <(String, AudioQuality), _CachedStream>{};
  String? _visitor;
  final _pending = <(String, AudioQuality), Future<Uri?>>{};
  final _loginRequired = <String>{};

  bool requiresSignIn(String videoId) => _loginRequired.contains(videoId);
  bool _disposed = false;

  /// Penyedia sesi aktif untuk request terotorisasi (disetel dari bootstrap).
  Future<YoutubeSession?> Function()? _sessionProvider;
  set sessionProvider(Future<YoutubeSession?> Function()? provider) =>
      _sessionProvider = provider;

  /// Masa aktif cache URL stream (token googlevideo valid ~4-6 jam).
  static const Duration _cacheTtl = Duration(hours: 4);
  static const _visionVersion = '1.02';
  static const _visionModel = 'RealityDevice14,1';
  static const _visionAgent =
      'com.google.visionos.youtube/$_visionVersion'
      '($_visionModel; U; CPU visionOS 25_6_0 like Mac OS X; $_musicGl)';

  /// User-Agent yang sama dengan yang dikirim ExoPlayer saat memutar stream.
  static const String _playerUserAgent =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';

  /// Endpoint innertube untuk pencarian langsung (tanpa parser library yang
  /// masih crash pada beberapa bentuk respons).
  static const String _searchEndpoint =
      'https://www.youtube.com/youtubei/v1/search';
  static const int _maxSearchResults = 30;

  /// Basis endpoint innertube YouTube Music (klien WEB_REMIX).
  static const String _musicInnertubeBase =
      'https://music.youtube.com/youtubei/v1/';
  static const String _remixClientName = 'WEB_REMIX';
  // API key client resmi YouTube untuk endpoint player publik. Key ini tidak
  // memberi akses akun dan hanya diperlukan agar client Android sdkless tidak
  // dianggap sebagai request bot oleh endpoint player.
  static const String _androidPlayerKey =
      'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';

  /// Versi klien cadangan saat request dikirim tanpa sesi aktif.
  static const String _fallbackRemixClientVersion = '1.20261213.16.00';
  static const String _musicHl = 'en';
  static const String _musicGl = 'US';
  static const int _maxLibraryResults = 100;
  static const Duration _musicRequestTimeout = Duration(seconds: 20);
  static const MethodChannel _webViewChannel = MethodChannel(
    'sonora/youtube_webview',
  );
  static const _publicAudio = MethodChannel('sonora/public_audio');

  // Ikuti umur URI di cache tanpa menyimpan salinan URL atau data akun.
  static final _mediaAgent = Expando<String>('agenMedia');

  /// Browse ID feed beranda YouTube Music untuk sesi masuk.
  static const String _homeBrowseId = 'FEmusic_home';

  /// Batas jumlah rak beranda dan item per rak agar feed tetap ringan.
  static const int _maxHomeShelves = 10;
  static const int _maxHomeItemsPerShelf = 30;

  /// Judul pengganti rak beranda tanpa judul (mengikuti YouTube Music).
  static const String _homeDefaultShelfTitle = 'For you';

  /// User-Agent peramban untuk request innertube langsung.
  static const String _browserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  /// Mengambil direct stream URI sesuai preferensi [quality].
  ///
  /// Mengembalikan `null` jika resolusi gagal agar pemanggil dapat melakukan fallback.
  Future<Uri?> resolveStreamUri(
    String videoId, {
    AudioQuality quality = AudioQuality.auto,
  }) async {
    if (_disposed || videoId.isEmpty) return null;

    final key = (videoId, quality);
    final cached = _streamCache[key];
    if (cached != null && !cached.isExpired) return cached.uri;
    // Ketukan berulang pada lagu yang sama memakai satu permintaan.
    return _pending.putIfAbsent(key, () async {
      _loginRequired.remove(videoId);
      try {
        final uri = await _resolve(
          videoId,
          quality,
        ).timeout(const Duration(seconds: 75));
        if (_disposed || uri == null) return null;
        final expires = _expiry(uri);
        if (!expires.isAfter(DateTime.now())) return null;
        _streamCache[key] = _CachedStream(uri: uri, expiresAt: expires);
        return uri;
      } on _AccessRestricted {
        // URL khusus akun tidak boleh masuk cache pemutaran publik.
        return await _resolveWithAccount(videoId, quality);
      } catch (e) {
        debugPrint('[YouTubeMusicService] Resolusi gagal: ${e.runtimeType}');
        return null;
      } finally {
        _pending.remove(key);
      }
    });
  }

  /// Hanya gunakan sesi YouTube Music saat YouTube meminta pengguna masuk.
  /// Pemeriksaan dan pemutaran audio tetap memakai header media tanpa sesi.
  Future<Uri?> _resolveWithAccount(String videoId, AudioQuality quality) async {
    if (_disposed) return null;
    try {
      final session = await _sessionProvider?.call();
      if (_disposed) return null;
      if (session != null) {
        final response = await _postMusicInnertube('player', {
          'videoId': videoId,
        }, session: session);
        final uri = await _readPlayerResponse(response, quality, 'akun');
        if (uri != null &&
            identical(session, await _sessionProvider?.call()) &&
            !_disposed &&
            _expiry(uri).isAfter(DateTime.now())) {
          return uri;
        }
      }
    } catch (error) {
      debugPrint(
        '[YouTubeMusicService] Pemutaran akun gagal: ${error.runtimeType}',
      );
    }
    if (!_disposed) _loginRequired.add(videoId);
    return null;
  }

  static DateTime _expiry(Uri uri) {
    final limit = DateTime.now().add(_cacheTtl);
    final seconds = int.tryParse(uri.queryParameters['expire'] ?? '');
    if (seconds == null || seconds >= limit.millisecondsSinceEpoch ~/ 1000) {
      return limit;
    }
    return DateTime.fromMillisecondsSinceEpoch(
      seconds * 1000,
    ).subtract(const Duration(minutes: 1));
  }

  /// URL yang ditolak pemutar harus diambil ulang saat pengguna mencoba lagi.
  void invalidateStream(String videoId) {
    _streamCache.removeWhere((key, _) => key.$1 == videoId);
  }

  /// Coba audio publik lebih dulu tanpa menunggu inisialisasi WebView.
  Future<Uri?> _resolve(String videoId, AudioQuality quality) async {
    if (io.Platform.isAndroid) {
      final muxed = <({Uri url, int bitrate})>[];
      for (final provider in const ['InnerTubeX', 'NewPipe']) {
        try {
          final response = await _publicAudio
              .invokeMapMethod<String, dynamic>(provider, {'videoId': videoId})
              .timeout(Duration(seconds: provider == 'InnerTubeX' ? 14 : 22));
          if (_disposed) return null;
          if (response == null) continue;
          final status = response['status'];
          if (status != 'OK') {
            final type = response['type'];
            debugPrint(
              '[YouTubeMusicService] $provider status=$status'
              '${type == null ? '' : ' ($type)'}',
            );
            if (status == 'HTTP_429') return null;
            if (status == 'LOGIN_REQUIRED' || status == 'AGE_CHECK_REQUIRED') {
              throw const _AccessRestricted();
            }
            continue;
          }
          muxed.addAll(_muxedCandidates(response));
          final uri = await _selectAudio(response, quality, provider);
          if (uri != null) return uri;
        } on _AccessRestricted {
          rethrow;
        } on MissingPluginException {
          debugPrint(
            '[YouTubeMusicService] Modul audio Android belum tersedia',
          );
          break;
        } catch (error) {
          debugPrint(
            '[YouTubeMusicService] $provider gagal: ${error.runtimeType}',
          );
        }
        if (_disposed) return null;
      }

      // Utamakan audio dari kedua sumber. MP4 juga memuat video, jadi
      // pilih bitrate terendah untuk membatasi tambahan pemakaian data.
      if (muxed.isNotEmpty && !_disposed) {
        muxed.sort((a, b) => a.bitrate.compareTo(b.bitrate));
        final uri = await _firstUsable(muxed.map((entry) => entry.url));
        debugPrint(
          '[YouTubeMusicService] MP4 dengan audio: ${muxed.length}, '
          'tersedia=${uri != null}',
        );
        if (uri != null) return uri;
      }
    }

    if (io.Platform.isAndroid || _visitor != null) {
      try {
        final response = await _visionPlayer(videoId);
        final direct = await _readPlayerResponse(response, quality, 'VISIONOS');
        if (direct != null) return direct;
      } on _AccessRestricted {
        rethrow;
      } catch (error) {
        debugPrint(
          '[YouTubeMusicService] VISIONOS gagal: ${error.runtimeType}',
        );
      }
      if (_disposed) return null;
    }

    if (io.Platform.isAndroid && (_visitor == null || _visitor!.isEmpty)) {
      try {
        final visitor = await _webViewChannel
            .invokeMethod<String>('visitorData')
            .timeout(const Duration(seconds: 15));
        if (visitor != null && visitor.isNotEmpty) _visitor = visitor;
      } catch (error) {
        debugPrint(
          '[YouTubeMusicService] Visitor data tidak tersedia: ${error.runtimeType}',
        );
      }
    }
    Map<String, String>? poTokens;
    if (io.Platform.isAndroid) {
      try {
        final rawTokens = await _webViewChannel
            .invokeMethod<String>('mintPoTokens', <String, String>{
              'videoId': videoId,
              'visitorData': _visitor ?? '',
            })
            .timeout(const Duration(seconds: 30));
        if (rawTokens != null && rawTokens.isNotEmpty) {
          final decoded = jsonDecode(rawTokens);
          if (decoded is Map<dynamic, dynamic>) {
            final player = decoded['playerRequestPoToken'];
            final streaming = decoded['streamingDataPoToken'];
            if (player is String &&
                streaming is String &&
                player.isNotEmpty &&
                streaming.isNotEmpty) {
              poTokens = <String, String>{
                'player': player,
                'streaming': streaming,
                'visitor': _visitor ?? videoId,
              };
            }
          }
        }
      } catch (error) {
        debugPrint(
          '[YouTubeMusicService] PO token tidak tersedia: ${error.runtimeType}',
        );
      }
    }

    for (final guest in <bool>[true, false]) {
      try {
        final response =
            await (guest
                    ? _guestPlayer(videoId, poTokens: poTokens)
                    : _postMusicInnertube('player', {'videoId': videoId}))
                .timeout(const Duration(seconds: 6));
        final direct = await _readPlayerResponse(
          response,
          quality,
          guest ? 'guest' : 'music',
          streamingToken: guest && poTokens != null
              ? poTokens['streaming']
              : null,
        );
        if (direct != null) return direct;
      } on _AccessRestricted {
        rethrow;
      } catch (_) {
        debugPrint(
          '[YouTubeMusicService] Resolver attempt gagal '
          '(${guest ? 'guest' : 'music'})',
        );
      }
      if (_disposed) return null;
    }

    // Bila jaringan memberi challenge BotGuard, browser WebView Android dapat
    // menyelesaikannya tanpa akun lalu mengekspos URL GoogleVideo dari respons
    // player. Ini tetap direct dan hanya menjadi fallback setelah Innertube.
    try {
      final raw = await _webViewChannel
          .invokeMethod<String>('resolve', {'videoId': videoId})
          .timeout(const Duration(seconds: 18));
      final webViewUri = raw == null ? null : Uri.tryParse(raw);
      if (webViewUri != null &&
          webViewUri.scheme == 'https' &&
          webViewUri.host.endsWith('.googlevideo.com')) {
        final usable = await _streamUsable(webViewUri);
        if (usable) return webViewUri;
      }
    } catch (error) {
      debugPrint(
        '[YouTubeMusicService] WebView resolver gagal: ${error.runtimeType}',
      );
    }

    // Halaman watch dapat kehilangan meta og:url meskipun video tersedia.
    try {
      final manifest = await _yt.videos.streamsClient
          .getManifest(
            videoId,
            requireWatchPage: false,
            ytClients: [
              YoutubeApiClient.androidSdkless,
              YoutubeApiClient.androidMusic,
              YoutubeApiClient.androidVr,
              YoutubeApiClient.ios,
              YoutubeApiClient.safari,
              YoutubeApiClient.tv,
              YoutubeApiClient.mweb,
            ],
          )
          .timeout(const Duration(seconds: 8));
      final fallback = await _firstUsable(
        _orderCandidates(manifest, quality).map((s) => s.url),
      );
      if (fallback != null) return fallback;
    } catch (error) {
      if (error is VideoUnplayableException &&
          error.toString().toLowerCase().contains('sign in')) {
        throw const _AccessRestricted();
      }
      debugPrint(
        '[YouTubeMusicService] Manifest fallback gagal: ${error.runtimeType}',
      );
    }
    return null;
  }

  /// Profil publik seperti pada BitChord. Header media harus konsisten
  /// dengan permintaan pemutar, termasuk saat memeriksa byte pertama.
  Future<http.Response> _visionPlayer(String videoId) {
    final visitor = _visitor;
    return _http
        .post(
          Uri.https('youtubei.googleapis.com', '/youtubei/v1/player', {
            'prettyPrint': 'false',
          }),
          headers: {
            'Content-Type': 'application/json',
            'User-Agent': _visionAgent,
            'X-YouTube-Client-Name': '101',
            'X-YouTube-Client-Version': _visionVersion,
            'X-Goog-Visitor-Id': ?visitor,
          },
          body: jsonEncode({
            'videoId': videoId,
            'context': {
              'client': {
                'clientName': 'VISIONOS',
                'clientVersion': _visionVersion,
                'deviceMake': 'Apple',
                'deviceModel': _visionModel,
                'osName': 'visionOS',
                'osVersion': '25.6.0.23O471',
                'userAgent': _visionAgent,
                'visitorData': ?visitor,
                'hl': _musicHl,
                'gl': _musicGl,
              },
            },
          }),
        )
        .timeout(const Duration(seconds: 6));
  }

  /// Konteks pengunjung publik terpisah dari akun dan kuki YouTube Music.
  Future<http.Response?> _guestPlayer(
    String videoId, {
    Map<String, String>? poTokens,
  }) async {
    // Pencarian publik sudah mengembalikan visitorData. Jangan membuat request
    // tambahan di jalur playback, karena itu hanya menambah latensi dan pada
    // beberapa jaringan endpoint sw.js_data diblokir.
    final visitor =
        _visitor ?? (poTokens == null ? null : poTokens['visitor'] ?? videoId);
    if (_disposed || visitor == null || visitor.isEmpty) return null;
    final useWebMusic = poTokens != null;
    final clientName = useWebMusic ? _remixClientName : 'ANDROID';
    final clientVersion = useWebMusic
        ? _fallbackRemixClientVersion
        : '20.10.38';
    final userAgent = useWebMusic ? _browserUserAgent : _playerUserAgent;
    final body = jsonEncode({
      'videoId': videoId,
      'contentCheckOk': true,
      'racyCheckOk': true,
      'context': {
        'client': {
          'clientName': clientName,
          'clientVersion': clientVersion,
          'userAgent': userAgent,
          if (!useWebMusic) 'osName': 'Android',
          if (!useWebMusic) 'osVersion': '11',
          if (!useWebMusic) 'androidSdkVersion': 30,
          'hl': _musicHl,
          'gl': _musicGl,
          if (!useWebMusic) 'timeZone': 'UTC',
          if (!useWebMusic) 'utcOffsetMinutes': 0,
          if (visitor.isNotEmpty) 'visitorData': visitor,
        },
        if (poTokens != null && poTokens['player'] != null)
          'serviceIntegrityDimensions': <String, String>{
            'poToken': poTokens['player']!,
          },
      },
    });
    final headers = {
      'Content-Type': 'application/json',
      'User-Agent': userAgent,
      'Accept-Language': 'en-US,en;q=0.9',
      'X-YouTube-Client-Name': useWebMusic ? '67' : '3',
      'X-YouTube-Client-Version': clientVersion,
      'X-Goog-Visitor-Id': visitor,
      if (useWebMusic) ...<String, String>{
        'Origin': youtubeMusicOrigin,
        'Referer': '$youtubeMusicOrigin/',
      },
    };
    http.Response? last;
    // Host resmi ini memakai backend player yang sama, tetapi beberapa ISP
    // memisahkan pemeriksaan bot berdasarkan hostname. Coba berurutan agar
    // tetap direct dan tidak memerlukan server perantara.
    final hosts = useWebMusic
        ? const ['music.youtube.com']
        : const ['youtubei.googleapis.com', 'm.youtube.com', 'www.youtube.com'];
    for (final host in hosts) {
      try {
        final response = await _http.post(
          Uri.https(host, '/youtubei/v1/player', {
            'prettyPrint': 'false',
            if (!useWebMusic) 'key': _androidPlayerKey,
          }),
          headers: headers,
          body: body,
        );
        last = response;
        if (response.statusCode != 200) {
          continue;
        }
        final root = jsonDecode(utf8.decode(response.bodyBytes));
        final status = _asMap(_asMap(root)?['playabilityStatus'])?['status'];
        if (status != 'UNPLAYABLE') return response;
      } catch (_) {
        // Host berikutnya tetap dicoba.
      }
    }
    return last;
  }

  Future<Uri?> _readPlayerResponse(
    http.Response? response,
    AudioQuality quality,
    String profile, {
    String? streamingToken,
  }) async {
    if (_disposed || response == null || response.statusCode != 200) {
      debugPrint(
        '[YouTubeMusicService] Player $profile HTTP '
        '${response?.statusCode ?? 'null'}',
      );
      return null;
    }
    final root = _asMap(jsonDecode(utf8.decode(response.bodyBytes)));
    final status = _asMap(root?['playabilityStatus']);
    if (status?['status'] != 'OK') {
      final reason = status?['reason'];
      debugPrint(
        '[YouTubeMusicService] Player $profile status=${status?['status']}',
      );
      if (status?['status'] == 'LOGIN_REQUIRED' ||
          (reason is String && reason.toLowerCase().contains('sign in'))) {
        throw const _AccessRestricted();
      }
      return null;
    }
    return _selectAudio(
      _asMap(root?['streamingData']),
      quality,
      profile,
      streamingToken: streamingToken,
    );
  }

  /// Hanya terima format yang dikonfirmasi memiliki audio oleh modul Android.
  Iterable<({Uri url, int bitrate})> _muxedCandidates(
    Map<String, dynamic> response,
  ) sync* {
    final agent = response['userAgent'];
    for (final entry in _asList(response['muxedFormats']) ?? const []) {
      final format = _asMap(entry);
      final raw = format?['url'];
      if (raw is! String) continue;
      final url = Uri.tryParse(raw);
      if (url == null ||
          url.scheme != 'https' ||
          !url.host.endsWith('.googlevideo.com')) {
        continue;
      }
      if (agent is String && agent.isNotEmpty) _mediaAgent[url] = agent;
      final bitrate = format?['bitrate'];
      yield (
        url: url,
        bitrate: bitrate is int && bitrate > 0 ? bitrate : 1 << 31,
      );
    }
  }

  /// Gunakan urutan kualitas dan pemeriksaan media yang sama untuk semua sumber.
  Future<Uri?> _selectAudio(
    Map<dynamic, dynamic>? data,
    AudioQuality quality,
    String profile, {
    String? streamingToken,
  }) async {
    final agent = profile == 'InnerTubeX' && data != null
        ? data['userAgent']
        : null;
    final formats = _asList(data?['adaptiveFormats']) ?? const [];
    final audio = <({Uri url, int bitrate, bool aac})>[];
    for (final entry in formats) {
      final format = _asMap(entry);
      final mime = format?['mimeType'];
      final raw = format?['url'];
      if (mime is! String || !mime.startsWith('audio/') || raw is! String) {
        continue;
      }
      final uri = Uri.tryParse(raw);
      if (uri == null ||
          uri.scheme != 'https' ||
          !uri.host.endsWith('.googlevideo.com')) {
        continue;
      }
      final mediaUri = streamingToken == null
          ? uri
          : uri.replace(
              queryParameters: <String, String>{
                ...uri.queryParameters,
                'pot': streamingToken,
              },
            );
      if (agent is String && agent.isNotEmpty) _mediaAgent[mediaUri] = agent;
      audio.add((
        url: mediaUri,
        bitrate: format?['bitrate'] as int? ?? 0,
        aac: mime.startsWith('audio/mp4'),
      ));
    }
    audio.sort((a, b) {
      if (quality == AudioQuality.auto && a.aac != b.aac) {
        return a.aac ? -1 : 1;
      }
      return quality == AudioQuality.hemat
          ? a.bitrate.compareTo(b.bitrate)
          : b.bitrate.compareTo(a.bitrate);
    });
    final direct = await _firstUsable(audio.map((s) => s.url));
    debugPrint(
      '[YouTubeMusicService] Player $profile formats '
      '${audio.length}, usable=${direct != null}',
    );
    if (direct != null) return direct;
    final raw = data?['hlsManifestUrl'];
    final hls = raw is String ? Uri.tryParse(raw) : null;
    if (hls == null ||
        hls.scheme != 'https' ||
        hls.host != 'manifest.googlevideo.com' ||
        !hls.path.endsWith('.m3u8')) {
      return null;
    }
    if (agent is String && agent.isNotEmpty) _mediaAgent[hls] = agent;
    return await _streamUsable(hls, playlist: true) ? hls : null;
  }

  Future<Uri?> _firstUsable(Iterable<Uri> urls) async {
    // Batasi waktu semua format agar koneksi lambat tidak menghabiskan
    // seluruh waktu resolusi sebelum sumber cadangan mendapat giliran.
    const budget = Duration(seconds: 24);
    final elapsed = Stopwatch()..start();
    final seen = <Uri>{};
    for (final uri in urls) {
      if (_disposed) return null;
      final remaining = budget - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      if (!_expiry(uri).isAfter(DateTime.now())) continue;
      if (!seen.add(uri)) continue;
      if (await _streamUsable(uri, remaining: remaining)) return uri;
    }
    return null;
  }

  /// Jangan teruskan cookie atau otorisasi akun ke server media.
  static Map<String, String> mediaHeaders(Uri url) {
    final agent = _mediaAgent[url];
    if (agent != null) return {'User-Agent': agent};
    if (url.queryParameters['c'] == 'VISIONOS') {
      return const {'User-Agent': _visionAgent};
    }
    if (url.queryParameters['c'] == 'WEB_REMIX' ||
        url.host == 'manifest.googlevideo.com') {
      return const {
        'User-Agent': _browserUserAgent,
        'Origin': youtubeMusicOrigin,
        'Referer': '$youtubeMusicOrigin/',
      };
    }
    return const {'User-Agent': _playerUserAgent};
  }

  /// Mengurutkan kandidat stream sesuai preferensi kualitas [quality].
  ///
  /// Semua kandidat tetap melewati uji akses (`_streamUsable`) di pemanggil;
  /// urutan hanya menentukan format mana yang dicoba lebih dulu.
  static List<StreamInfo> _orderCandidates(
    StreamManifest manifest,
    AudioQuality quality,
  ) {
    final List<AudioStreamInfo> audioOnly = manifest.audioOnly.toList();
    final List<MuxedStreamInfo> muxed = manifest.muxed.toList();
    switch (quality) {
      case AudioQuality.best:
        // Bitrate tertinggi dulu tanpa memandang codec, lalu muxed.
        audioOnly.sort(
          (AudioStreamInfo a, AudioStreamInfo b) =>
              b.bitrate.compareTo(a.bitrate),
        );
        muxed.sort(
          (MuxedStreamInfo a, MuxedStreamInfo b) =>
              b.bitrate.compareTo(a.bitrate),
        );
        return <StreamInfo>[...audioOnly, ...muxed];
      case AudioQuality.hemat:
        // Bitrate terendah dulu untuk menghemat kuota data.
        audioOnly.sort(
          (AudioStreamInfo a, AudioStreamInfo b) =>
              a.bitrate.compareTo(b.bitrate),
        );
        muxed.sort(
          (MuxedStreamInfo a, MuxedStreamInfo b) =>
              a.bitrate.compareTo(b.bitrate),
        );
        return <StreamInfo>[...audioOnly, ...muxed];
      case AudioQuality.auto:
        // AAC/M4A (itag 140 / mp4) untuk presisi seeking Media3, lalu
        // audio-only lain (Opus/WebM), terakhir muxed MP4.
        final List<AudioStreamInfo> aac =
            audioOnly
                .where(
                  (AudioStreamInfo s) =>
                      s.container.name.toLowerCase() == 'mp4' ||
                      s.audioCodec.toLowerCase().contains('mp4a') ||
                      s.tag == 140,
                )
                .toList()
              ..sort(
                (AudioStreamInfo a, AudioStreamInfo b) =>
                    b.bitrate.compareTo(a.bitrate),
              );
        final List<AudioStreamInfo> other =
            audioOnly.where((AudioStreamInfo s) => !aac.contains(s)).toList()
              ..sort(
                (AudioStreamInfo a, AudioStreamInfo b) =>
                    b.bitrate.compareTo(a.bitrate),
              );
        muxed.sort(
          (MuxedStreamInfo a, MuxedStreamInfo b) =>
              b.bitrate.compareTo(a.bitrate),
        );
        return <StreamInfo>[...aac, ...other, ...muxed];
    }
  }

  /// Melakukan pencarian lagu langsung dari YouTube tanpa perantara server.
  ///
  /// Saat sesi YouTube Music aktif, pencarian dikirim ke innertube
  /// music.youtube.com (klien WEB_REMIX, bercookie) agar hasil
  /// terpersonalisasi; setiap kegagalan (status bukan 200, respons tak
  /// terbaca, atau exception) jatuh kembali ke jalur anonim www.youtube.com
  /// di bawah. Tanpa sesi, perilaku sama persis dengan jalur anonim lama.
  ///
  /// Memakai innertube API secara langsung dengan parsing defensif. Parser
  /// search bawaan youtube_explode masih crash pada beberapa bentuk respons
  /// (int.parse "Streamed ..." dan getT pada viewCountText berbentuk runs).
  Future<List<MusicItem>> search(String query) async {
    final String q = query.trim();
    if (_disposed || q.isEmpty) return const <MusicItem>[];

    try {
      final YoutubeSession? session = await _sessionProvider?.call();
      if (session != null) {
        final List<MusicItem>? signedIn = await _searchSignedIn(q, session);
        if (signedIn != null) return signedIn;
        // Gagal → lanjut ke pencarian anonim di bawah.
      }
    } catch (e) {
      debugPrint('[YouTubeMusicService] Sesi pencarian gagal: $e');
    }

    try {
      final body = jsonEncode(<String, dynamic>{
        'context': <String, dynamic>{
          'client': <String, dynamic>{
            'clientName': 'WEB',
            'clientVersion': '2.20250331.00.00',
            'browserName': 'Chrome',
            'browserVersion': '120.0.0.0',
            'clientFormFactor': 'UNKNOWN_FORM_FACTOR',
            'hl': 'en',
            'gl': 'US',
          },
        },
        'query': q,
      });
      const headers = <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'user-agent': _browserUserAgent,
      };
      final Uri plainUri = Uri.parse('$_searchEndpoint?prettyPrint=false');
      http.Response response = await _http
          .post(plainUri, headers: headers, body: body)
          .timeout(const Duration(seconds: 20));
      // YouTube kadang meminta API key untuk client tanpa cookie setelah
      // beberapa request dari jaringan emulator. Pertahankan request pertama
      // tanpa key, lalu retry dengan key player publik bila dibalas 403.
      if (response.statusCode == 403) {
        final Uri keyedUri = plainUri.replace(
          queryParameters: <String, String>{
            ...plainUri.queryParameters,
            'key': _androidPlayerKey,
          },
        );
        response = await _http
            .post(keyedUri, headers: headers, body: body)
            .timeout(const Duration(seconds: 20));
      }

      if (response.statusCode != 200) {
        throw StateError('status ${response.statusCode}');
      }

      final dynamic root = jsonDecode(utf8.decode(response.bodyBytes));
      final visitor = _asMap(_asMap(root)?['responseContext'])?['visitorData'];
      if (visitor is String && visitor.isNotEmpty) _visitor = visitor;
      final List<MusicItem> items = <MusicItem>[];
      _collectVideoRenderers(root, items);
      return items;
    } catch (e) {
      debugPrint('[YouTubeMusicService] Pencarian "$query" gagal: $e');
      return const <MusicItem>[];
    }
  }

  /// Pencarian terotorisasi via music.youtube.com (WEB_REMIX + cookie).
  ///
  /// Mengembalikan `null` bila gagal atau hasil kosong agar pemanggil jatuh
  /// ke jalur anonim; query sah yang berhasil diparse tidak mungkin nihil.
  Future<List<MusicItem>?> _searchSignedIn(
    String query,
    YoutubeSession session,
  ) async {
    try {
      final http.Response response = await _postMusicInnertube(
        'search',
        <String, dynamic>{'query': query},
        session: session,
      );
      if (response.statusCode != 200) {
        debugPrint(
          '[YouTubeMusicService] Pencarian sesi masuk ditolak: '
          'HTTP ${response.statusCode}',
        );
        return null;
      }
      final dynamic root = jsonDecode(utf8.decode(response.bodyBytes));
      final List<MusicItem> items = <MusicItem>[];
      _collectMusicRenderers(root, items);
      if (items.isEmpty) return null;
      return items.take(_maxSearchResults).toList(growable: false);
    } catch (e) {
      debugPrint('[YouTubeMusicService] Pencarian sesi masuk gagal: $e');
      return null;
    }
  }

  /// Menelusuri seluruh pohon respons innertube dan mengumpulkan setiap
  /// videoRenderer yang valid. Tidak bergantung pada struktur sarang tertentu.
  static void _collectVideoRenderers(dynamic node, List<MusicItem> out) {
    if (out.length >= _maxSearchResults) return;
    if (node is Map<dynamic, dynamic>) {
      final dynamic renderer = node['videoRenderer'];
      if (renderer is Map<dynamic, dynamic>) {
        final MusicItem? item = _musicItemFromRenderer(renderer);
        if (item != null) out.add(item);
      }
      for (final dynamic child in node.values) {
        _collectVideoRenderers(child, out);
        if (out.length >= _maxSearchResults) return;
      }
    } else if (node is List<dynamic>) {
      for (final dynamic child in node) {
        _collectVideoRenderers(child, out);
        if (out.length >= _maxSearchResults) return;
      }
    }
  }

  /// Memetakan videoRenderer innertube menjadi MusicItem tanpa operasi yang
  /// bisa melempar exception (tanpa int.parse, tanpa cast keras).
  static MusicItem? _musicItemFromRenderer(Map<dynamic, dynamic> renderer) {
    final String? videoId = _plainText(renderer['videoId']);
    if (videoId == null || videoId.isEmpty) return null;

    final String title = _runsText(renderer['title']) ?? '';
    if (title.isEmpty) return null;

    final String author =
        _runsText(renderer['ownerText']) ??
        _runsText(renderer['longBylineText']) ??
        '';

    String? duration = _runsText(renderer['lengthText']);
    if (duration != null && (duration.isEmpty || duration == 'LIVE')) {
      duration = null;
    }

    String thumbnail = '';
    final dynamic thumbnails =
        (renderer['thumbnail'] as Map<dynamic, dynamic>?)?['thumbnails'];
    if (thumbnails is List<dynamic> && thumbnails.isNotEmpty) {
      final dynamic last = thumbnails.last;
      if (last is Map<dynamic, dynamic>) {
        final dynamic url = last['url'];
        if (url is String && url.isNotEmpty) {
          thumbnail = url.startsWith('//') ? 'https:$url' : url;
        }
      }
    }

    return MusicItem(
      type: 'song',
      title: title,
      artist: author,
      subtitle: author,
      thumbnail: thumbnail,
      videoId: videoId,
      duration: duration,
    );
  }

  static String? _plainText(dynamic value) => value is String ? value : null;

  /// Mengambil teks dari node `{runs: [{text: ...}]}` atau `{simpleText: ...}`;
  /// mengembalikan null bila bentuknya tidak dikenal.
  static String? _runsText(dynamic node) {
    if (node is! Map<dynamic, dynamic>) return null;
    final dynamic runs = node['runs'];
    if (runs is List<dynamic> && runs.isNotEmpty) {
      final dynamic first = runs.first;
      if (first is Map<dynamic, dynamic>) {
        final dynamic text = first['text'];
        if (text is String) return text;
      }
    }
    final dynamic simple = node['simpleText'];
    return simple is String ? simple : null;
  }

  /// Periksa tipe dan data pertama, karena halaman galat juga bisa berstatus 200.
  Future<bool> _streamUsable(
    Uri url, {
    bool playlist = false,
    Duration remaining = const Duration(seconds: 17),
  }) async {
    if (_disposed) return false;
    final elapsed = Stopwatch()..start();
    final itag = int.tryParse(url.queryParameters['itag'] ?? '');
    var stage = 'menunggu respons';
    void logProbe(String result) {
      debugPrint(
        '[YouTubeMusicService] Probe itag=${itag ?? '-'} '
        'tahap=$stage waktu=${elapsed.elapsedMilliseconds}ms $result',
      );
    }

    Duration limit(int seconds) {
      final left = remaining - elapsed.elapsed;
      if (left <= Duration.zero) throw TimeoutException('Waktu habis');
      final phase = Duration(seconds: seconds);
      return left < phase ? left : phase;
    }

    final abort = Completer<void>();
    final request = http.AbortableRequest(
      'GET',
      url,
      abortTrigger: abort.future,
    )..headers.addAll(mediaHeaders(url));
    // Samakan dengan GET pertama ExoPlayer, tanpa perantara localhost.
    try {
      final response = await _http.send(request).timeout(limit(12));
      stage = 'memeriksa respons';
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      final validType =
          playlist ||
          type.isEmpty ||
          type.startsWith('audio/') ||
          type.startsWith('video/') ||
          type.startsWith('application/octet-stream');
      if (response.statusCode < 200 ||
          response.statusCode >= 300 ||
          !validType) {
        logProbe('HTTP ${response.statusCode} tipeValid=$validType');
        await response.stream.listen(null).cancel();
        return false;
      }
      stage = 'membaca audio';
      final bytes = await response.stream.first.timeout(limit(5));
      logProbe('HTTP ${response.statusCode} byte=${bytes.length}');
      return bytes.isNotEmpty;
    } on TimeoutException {
      logProbe('timeout');
      return false;
    } on io.SocketException catch (error) {
      final dns = error.message.toLowerCase().contains('host lookup');
      logProbe('${dns ? 'DNS' : 'koneksi'} errno=${error.osError?.errorCode}');
      return false;
    } on StateError {
      logProbe('respons kosong');
      return false;
    } catch (error) {
      logProbe('gagal=${error.runtimeType}');
      return false;
    } finally {
      abort.complete();
    }
  }

  /// Mengambil daftar lagu populer/trending langsung dari YouTube untuk feed beranda.
  Future<List<MusicItem>> getTrending() async {
    return search('Top Music Hits 2026');
  }

  /// Mengirim POST `account/account_menu` untuk [session] (atau sesi aktif).
  ///
  /// Mengembalikan `null` bila layanan sudah ditutup atau request gagal.
  Future<http.Response?> _postAccountMenu({YoutubeSession? session}) async {
    if (_disposed) return null;
    try {
      return await _postMusicInnertube(
        'account/account_menu',
        const <String, dynamic>{},
        session: session,
      );
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal memanggil account_menu: $e');
      return null;
    }
  }

  /// Memvalidasi sesi YouTube Music lewat status HTTP `account_menu`.
  ///
  /// Validasi berbasis status (HTTP 200 = sesi aktif) dan tidak bergantung
  /// pada isi respons, sehingga perubahan bentuk JSON dari Google tidak
  /// membuat cookie yang masih valid ditolak.
  Future<bool> validateSession({YoutubeSession? session}) async {
    final http.Response? response = await _postAccountMenu(session: session);
    if (response == null) return false;
    if (response.statusCode != 200) {
      // Diagnostik aman: hanya kode status, tanpa isi respons atau header.
      debugPrint(
        '[YouTubeMusicService] Validasi sesi ditolak: '
        'HTTP ${response.statusCode}',
      );
      return false;
    }
    return true;
  }

  /// Mengambil nama akun YouTube Music yang sedang masuk.
  ///
  /// [session] opsional dipakai untuk permintaan kandidat sesi. Nama akun
  /// hanya pelengkap tampilan; kegagalan membacanya bukan tanda sesi
  /// invalid. Mengembalikan `null` bila gagal atau belum masuk.
  Future<String?> fetchAccountName({YoutubeSession? session}) async {
    final AccountInfo? info = await fetchAccountInfo(session: session);
    if (info == null || info.name.isEmpty) return null;
    return info.name;
  }

  /// Mengambil informasi profil akun YouTube Music yang sedang masuk.
  ///
  /// Memakai respons `account_menu` yang sama dengan [fetchAccountName]:
  /// nama dari logika penelusuran yang sama, email dari
  /// `accountItemRenderer.email`, dan avatar dari thumbnail foto akun
  /// (thumbnail terbesar yang dipilih). Field yang tidak ditemukan
  /// bernilai `null`; metode ini tidak pernah melempar exception dan
  /// mengembalikan `null` bila request gagal atau status bukan 200.
  Future<AccountInfo?> fetchAccountInfo({YoutubeSession? session}) async {
    final http.Response? response = await _postAccountMenu(session: session);
    if (response == null || response.statusCode != 200) return null;
    try {
      final dynamic root = jsonDecode(utf8.decode(response.bodyBytes));
      return AccountInfo(
        name: _findAccountName(root) ?? '',
        email: _findAccountEmail(root),
        avatarUrl: _findAccountAvatarUrl(root),
      );
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal membaca info akun: $e');
      return null;
    }
  }

  /// Mengambil daftar video yang disukai dari akun YouTube Music.
  ///
  /// Daftar kosong dikembalikan bila gagal atau belum masuk — fitur ini
  /// opsional dan tidak boleh membuat UI error.
  Future<List<MusicItem>> fetchLiked() =>
      _fetchAccountBrowse('FEmusic_liked_videos');

  /// Mengambil riwayat putar dari akun YouTube Music.
  Future<List<MusicItem>> fetchHistory() =>
      _fetchAccountBrowse('FEmusic_history');

  /// Menyukai video memakai endpoint `like/like`.
  ///
  /// Mengembalikan `true` bila server menerima request.
  Future<bool> likeVideo(String videoId) async {
    final String id = videoId.trim();
    if (_disposed || id.isEmpty) return false;
    try {
      final http.Response response = await _postMusicInnertube(
        'like/like',
        <String, dynamic>{
          'target': <String, dynamic>{'videoId': id},
          'action': 'like/like',
        },
      );
      return response.statusCode == 200;
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal menyukai $id: $e');
      return false;
    }
  }

  /// Membuat playlist pribadi baru memakai endpoint `playlist/create`.
  Future<bool> createPlaylist(String title) async {
    final String cleanTitle = title.trim();
    if (_disposed || cleanTitle.isEmpty) return false;
    try {
      final http.Response response = await _postMusicInnertube(
        'playlist/create',
        <String, dynamic>{'title': cleanTitle, 'privacyStatus': 'PRIVATE'},
      );
      return response.statusCode == 200;
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal membuat playlist: $e');
      return false;
    }
  }

  /// Mengirim POST innertube YouTube Music dengan header sesi bila ada.
  ///
  /// Tanpa sesi aktif, request tetap dikirim sebagai pengguna anonim tanpa
  /// Cookie/Authorization. Header mengikuti pola BitChord (Innertube.kt):
  /// SAPISIDHASH per request, X-YouTube-Client-Name 67 (WEB_REMIX), serta
  /// X-Goog-Visitor-Id/AuthUser/PageId dari ytcfg.
  Future<http.Response> _postMusicInnertube(
    String endpoint,
    Map<String, dynamic> payload, {
    YoutubeSession? session,
  }) async {
    final YoutubeSession? active = endpoint == 'player'
        ? session
        : session ?? await _sessionProvider?.call();
    final visitor = active?.visitorData ?? _visitor;
    final int timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final String? sapisid = active == null
        ? null
        : YoutubeSession.sapisidFromCookie(active.cookie);
    final Uri uri = Uri.parse('$_musicInnertubeBase$endpoint').replace(
      queryParameters: <String, String>{'prettyPrint': 'false', 'hl': _musicHl},
    );
    final Map<String, dynamic> body = <String, dynamic>{
      'context': <String, dynamic>{
        'client': <String, dynamic>{
          'clientName': _remixClientName,
          'clientVersion': active?.clientVersion ?? _fallbackRemixClientVersion,
          if (endpoint == 'player' && visitor != null) 'visitorData': visitor,
          'hl': _musicHl,
          'gl': _musicGl,
        },
        if (active != null && active.dataSyncId.isNotEmpty)
          'user': <String, dynamic>{
            // DATASYNC_ID dari ytcfg berformat "<id>||<timestamp>".
            // Google menjawab HTTP 500 bila nilai lengkap (dengan "||")
            // dikirim sebagai onBehalfOfUser — hanya bagian sebelum "||"
            // yang valid (mengikuti perilaku klien web/BitChord).
            'onBehalfOfUser': active.dataSyncId.split('||').first,
          },
      },
      ...payload,
    };
    final Map<String, String> headers = <String, String>{
      'content-type': 'application/json; charset=utf-8',
      'user-agent': _browserUserAgent,
      'x-origin': youtubeMusicOrigin,
      'origin': youtubeMusicOrigin,
      'referer': '$youtubeMusicOrigin/',
      'x-youtube-client-name': '67',
      'x-youtube-client-version':
          active?.clientVersion ?? _fallbackRemixClientVersion,
      'x-goog-visitor-id': ?visitor,
      if (active != null) ...<String, String>{
        // BitChord selalu mengirim indeks akun; "0" adalah default yang
        // aman bila probe ytcfg gagal membaca SESSION_INDEX.
        'x-goog-authuser': active.authUser.isNotEmpty ? active.authUser : '0',
        if (active.pageId != null && active.pageId!.isNotEmpty)
          'x-goog-pageid': active.pageId!,
        'cookie': active.cookie,
        if (sapisid != null)
          'authorization':
              'SAPISIDHASH ${timestamp}_${sapisidHash(sapisid, youtubeMusicOrigin, timestamp)}',
      },
    };
    return _http
        .post(uri, headers: headers, body: jsonEncode(body))
        .timeout(_musicRequestTimeout);
  }

  /// Mengambil isi koleksi akun (disukai/riwayat) lewat endpoint browse.
  Future<List<MusicItem>> _fetchAccountBrowse(String browseId) async {
    if (_disposed) return const <MusicItem>[];
    try {
      final http.Response response = await _postMusicInnertube(
        'browse',
        <String, dynamic>{'browseId': browseId},
      );
      if (response.statusCode != 200) return const <MusicItem>[];
      final dynamic root = jsonDecode(utf8.decode(response.bodyBytes));
      final List<MusicItem> items = <MusicItem>[];
      _collectMusicRenderers(root, items);
      return items;
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal mengambil $browseId: $e');
      return const <MusicItem>[];
    }
  }

  /// Mengambil rak-rak beranda personal YouTube Music (browse FEmusic_home).
  ///
  /// Hanya aktif saat sesi masuk; mengembalikan daftar kosong bila belum
  /// masuk, request gagal, atau respons tidak dikenali. Fitur ini opsional
  /// dan tidak boleh membuat layar Home error.
  Future<List<MusicSection>> fetchHomeSections() async {
    if (_disposed) return const <MusicSection>[];
    try {
      final YoutubeSession? session = await _sessionProvider?.call();
      if (session == null) return const <MusicSection>[];
      final http.Response response = await _postMusicInnertube(
        'browse',
        <String, dynamic>{'browseId': _homeBrowseId},
        session: session,
      );
      if (response.statusCode != 200) {
        debugPrint(
          '[YouTubeMusicService] Beranda ditolak: HTTP ${response.statusCode}',
        );
        return const <MusicSection>[];
      }
      final dynamic root = jsonDecode(utf8.decode(response.bodyBytes));
      return _parseHomeSections(root);
    } catch (e) {
      debugPrint('[YouTubeMusicService] Gagal mengambil beranda: $e');
      return const <MusicSection>[];
    }
  }

  /// Memarsek respons browse FEmusic_home menjadi rak-rak berjudul.
  ///
  /// Jalur renderer (pola BitChord): contents.singleColumnBrowseResults
  /// Renderer.tabs[0].tabRenderer.content.sectionListRenderer.contents[].
  /// Tiap entri berupa musicCarouselShelfRenderer (kartu dua baris) atau
  /// musicShelfRenderer (baris responsif). Bentuk tak dikenal dan rak kosong
  /// dilewati; jumlah rak dan item per rak dibatasi agar feed ringan.
  static List<MusicSection> _parseHomeSections(dynamic root) {
    final Map<dynamic, dynamic>? rootMap = _asMap(root);
    final Map<dynamic, dynamic>? contents = _asMap(rootMap?['contents']);
    final Map<dynamic, dynamic>? singleColumn = _asMap(
      contents?['singleColumnBrowseResultsRenderer'],
    );
    final List<dynamic>? tabs = _asList(singleColumn?['tabs']);
    if (tabs == null || tabs.isEmpty) return const <MusicSection>[];
    final Map<dynamic, dynamic>? tabRenderer = _asMap(
      _asMap(tabs.first)?['tabRenderer'],
    );
    final Map<dynamic, dynamic>? sectionList = _asMap(
      _asMap(tabRenderer?['content'])?['sectionListRenderer'],
    );
    final List<dynamic>? shelfNodes = _asList(sectionList?['contents']);
    if (shelfNodes == null) return const <MusicSection>[];

    final List<MusicSection> shelves = <MusicSection>[];
    for (final dynamic node in shelfNodes) {
      if (shelves.length >= _maxHomeShelves) break;
      final Map<dynamic, dynamic>? shelfMap = _asMap(node);
      if (shelfMap == null) continue;
      final Map<dynamic, dynamic>? carousel = _asMap(
        shelfMap['musicCarouselShelfRenderer'],
      );
      final Map<dynamic, dynamic>? plain = _asMap(
        shelfMap['musicShelfRenderer'],
      );
      final Map<dynamic, dynamic>? shelf = carousel ?? plain;
      if (shelf == null) continue;

      // Judul rak: header carousel (musicCarouselShelfBasicHeaderRenderer)
      // atau field title langsung pada musicShelfRenderer.
      String title = carousel != null
          ? _runsText(
                  _asMap(
                    _asMap(
                      carousel['header'],
                    )?['musicCarouselShelfBasicHeaderRenderer'],
                  )?['title'],
                ) ??
                ''
          : _runsText(plain!['title']) ?? '';
      if (title.trim().isEmpty) title = _homeDefaultShelfTitle;

      final List<dynamic>? itemNodes = _asList(shelf['contents']);
      if (itemNodes == null || itemNodes.isEmpty) continue;
      final List<MusicItem> items = <MusicItem>[];
      for (final dynamic itemNode in itemNodes) {
        if (items.length >= _maxHomeItemsPerShelf) break;
        final Map<dynamic, dynamic>? itemMap = _asMap(itemNode);
        if (itemMap == null) continue;
        final Map<dynamic, dynamic>? twoRow = _asMap(
          itemMap['musicTwoRowItemRenderer'],
        );
        final Map<dynamic, dynamic>? responsive = _asMap(
          itemMap['musicResponsiveListItemRenderer'],
        );
        MusicItem? item;
        if (twoRow != null) {
          item = _musicItemFromTwoRow(twoRow);
        } else if (responsive != null) {
          item = _musicItemFromResponsive(responsive);
        }
        if (item != null) items.add(item);
      }
      if (items.isEmpty) continue;
      shelves.add(MusicSection(title: title, items: items));
    }
    return shelves;
  }

  /// Menelusuri pohon respons account_menu dan mengambil nama akun pertama.
  static String? _findAccountName(dynamic node) {
    if (node is Map<dynamic, dynamic>) {
      final String? name = _runsText(node['accountName']);
      if (name != null && name.isNotEmpty) return name;
      for (final dynamic child in node.values) {
        final String? found = _findAccountName(child);
        if (found != null) return found;
      }
    } else if (node is List<dynamic>) {
      for (final dynamic child in node) {
        final String? found = _findAccountName(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Menelusuri pohon respons account_menu dan mengambil email akun
  /// pertama dari `accountItemRenderer.email` (simpleText atau runs).
  static String? _findAccountEmail(dynamic node) {
    if (node is Map<dynamic, dynamic>) {
      final dynamic item = node['accountItemRenderer'];
      if (item is Map<dynamic, dynamic>) {
        final String? email = _runsText(item['email']);
        if (email != null && email.isNotEmpty) return email;
      }
      for (final dynamic child in node.values) {
        final String? found = _findAccountEmail(child);
        if (found != null) return found;
      }
    } else if (node is List<dynamic>) {
      for (final dynamic child in node) {
        final String? found = _findAccountEmail(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Menelusuri pohon respons account_menu dan mengambil URL foto akun
  /// dari `accountPhoto`/`avatar` dengan thumbnail terbesar.
  static String? _findAccountAvatarUrl(dynamic node) {
    if (node is Map<dynamic, dynamic>) {
      final String? fromPhoto = _largestThumbnailUrl(
        node['accountPhoto']?['thumbnails'],
      );
      if (fromPhoto != null) return fromPhoto;
      final String? fromAvatar = _largestThumbnailUrl(
        node['avatar']?['thumbnails'],
      );
      if (fromAvatar != null) return fromAvatar;
      for (final dynamic child in node.values) {
        final String? found = _findAccountAvatarUrl(child);
        if (found != null) return found;
      }
    } else if (node is List<dynamic>) {
      for (final dynamic child in node) {
        final String? found = _findAccountAvatarUrl(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Memilih URL thumbnail terbesar dari daftar `{url, width, height}`,
  /// mengikuti orientasi `//` milik Google menjadi `https:`.
  static String? _largestThumbnailUrl(dynamic thumbnails) {
    if (thumbnails is! List<dynamic> || thumbnails.isEmpty) return null;
    String? bestUrl;
    int bestWidth = -1;
    for (final dynamic entry in thumbnails) {
      if (entry is! Map<dynamic, dynamic>) continue;
      final dynamic url = entry['url'];
      if (url is! String || url.isEmpty) continue;
      final dynamic width = entry['width'];
      final int parsedWidth = width is int
          ? width
          : int.tryParse('$width') ?? 0;
      if (parsedWidth > bestWidth) {
        bestWidth = parsedWidth;
        bestUrl = url.startsWith('//') ? 'https:$url' : url;
      }
    }
    return bestUrl;
  }

  /// Menelusuri seluruh pohon respons innertube dan mengumpulkan renderer
  /// musik (musicTwoRowItemRenderer / musicResponsiveListItemRenderer).
  static void _collectMusicRenderers(dynamic node, List<MusicItem> out) {
    if (out.length >= _maxLibraryResults) return;
    if (node is Map<dynamic, dynamic>) {
      final dynamic twoRow = node['musicTwoRowItemRenderer'];
      if (twoRow is Map<dynamic, dynamic>) {
        final MusicItem? item = _musicItemFromTwoRow(twoRow);
        if (item != null) out.add(item);
      }
      final dynamic responsive = node['musicResponsiveListItemRenderer'];
      if (responsive is Map<dynamic, dynamic>) {
        final MusicItem? item = _musicItemFromResponsive(responsive);
        if (item != null) out.add(item);
      }
      for (final dynamic child in node.values) {
        _collectMusicRenderers(child, out);
        if (out.length >= _maxLibraryResults) return;
      }
    } else if (node is List<dynamic>) {
      for (final dynamic child in node) {
        _collectMusicRenderers(child, out);
        if (out.length >= _maxLibraryResults) return;
      }
    }
  }

  /// Memetakan musicTwoRowItemRenderer (kartu grid) menjadi MusicItem.
  ///
  /// Kartu dapat berupa trek (watchEndpoint.videoId) atau koleksi
  /// (browseEndpoint.browseId: playlist/album/artis). Awalan `MPED<videoId>`
  /// menandai trek riwayat yang belum masuk katalog: videoId diambil dari
  /// awalan tersebut dan browseId dibuang (pola BitChord). Kartu tanpa
  /// browseId ber-videoId dengan artur melebar dianggap video.
  static MusicItem? _musicItemFromTwoRow(Map<dynamic, dynamic> renderer) {
    final Map<dynamic, dynamic>? navigation = _asMap(
      renderer['navigationEndpoint'],
    );
    String? videoId = _plainText(
      _asMap(navigation?['watchEndpoint'])?['videoId'],
    );
    String? browseId = _plainText(
      _asMap(navigation?['browseEndpoint'])?['browseId'],
    );
    if (browseId != null && browseId.startsWith('MPED')) {
      videoId ??= browseId.substring(4);
      browseId = null;
    }
    final String title = _runsText(renderer['title']) ?? '';
    if (title.isEmpty) return null;
    final bool hasVideo = videoId != null && videoId.isNotEmpty;
    final bool hasBrowse = browseId != null && browseId.isNotEmpty;
    if (!hasVideo && !hasBrowse) return null;
    final String artist = _runsText(renderer['subtitle']) ?? '';
    final String type = hasVideo
        ? (!hasBrowse && _isWidescreenCard(renderer) ? 'video' : 'song')
        : _collectionType(browseId!);
    return MusicItem(
      type: type,
      title: title,
      artist: artist,
      subtitle: artist.isNotEmpty ? artist : null,
      thumbnail: _musicThumbnailUrl(renderer['thumbnailRenderer']),
      videoId: hasVideo ? videoId : null,
      browseId: hasBrowse ? browseId : null,
    );
  }

  /// Memetakan musicResponsiveListItemRenderer (baris daftar) menjadi
  /// MusicItem. Baris dengan videoId adalah trek ('song'); baris yang hanya
  /// membawa browseId dipetakan sebagai koleksi (playlist/album/artis).
  static MusicItem? _musicItemFromResponsive(Map<dynamic, dynamic> renderer) {
    String? videoId = _plainText(
      _asMap(renderer['playlistItemData'])?['videoId'],
    );
    final String? browseId = _plainText(
      _asMap(
        _asMap(renderer['navigationEndpoint'])?['browseEndpoint'],
      )?['browseId'],
    );
    final List<dynamic>? columns = _asList(renderer['flexColumns']);
    String title = '';
    String artist = '';
    if (columns != null && columns.isNotEmpty) {
      final Map<dynamic, dynamic>? titleText = _flexColumnText(columns.first);
      title = _runsText(titleText) ?? '';
      videoId ??= _videoIdFromRuns(titleText);
      if (columns.length > 1) {
        artist = _runsText(_flexColumnText(columns[1])) ?? '';
      }
    }
    if (title.isEmpty) return null;
    final bool hasVideo = videoId != null && videoId.isNotEmpty;
    final bool hasBrowse = browseId != null && browseId.isNotEmpty;
    if (!hasVideo && !hasBrowse) return null;
    String? duration;
    final List<dynamic>? fixedColumns = _asList(renderer['fixedColumns']);
    if (fixedColumns != null && fixedColumns.isNotEmpty) {
      final Map<dynamic, dynamic>? fixedText = _asMap(
        _asMap(
          fixedColumns.first,
        )?['musicResponsiveListItemFixedColumnRenderer']?['text'],
      );
      final String? fixed = _runsText(fixedText);
      if (fixed != null && fixed.isNotEmpty) duration = fixed;
    }
    return MusicItem(
      type: hasVideo ? 'song' : _collectionType(browseId!),
      title: title,
      artist: artist,
      subtitle: artist.isNotEmpty ? artist : null,
      thumbnail: _musicThumbnailUrl(renderer['thumbnail']),
      videoId: hasVideo ? videoId : null,
      browseId: hasVideo ? null : browseId,
      duration: duration,
    );
  }

  /// Mengambil node teks dari satu kolom responsif innertube.
  static Map<dynamic, dynamic>? _flexColumnText(dynamic column) => _asMap(
    _asMap(
      _asMap(column)?['musicResponsiveListItemFlexColumnRenderer'],
    )?['text'],
  );

  /// Mengambil videoId dari run pertama (`navigationEndpoint.watchEndpoint`).
  static String? _videoIdFromRuns(dynamic textNode) {
    final List<dynamic>? runs = _asList(_asMap(textNode)?['runs']);
    if (runs == null || runs.isEmpty) return null;
    return _plainText(
      _asMap(
        _asMap(_asMap(runs.first)?['navigationEndpoint'])?['watchEndpoint'],
      )?['videoId'],
    );
  }

  /// Mengambil URL thumbnail terbesar dari node thumbnail innertube.
  static String? _musicThumbnailUrl(dynamic node) {
    final List<dynamic>? thumbnails = _asList(
      _asMap(
        _asMap(_asMap(node)?['musicThumbnailRenderer'])?['thumbnail'],
      )?['thumbnails'],
    );
    if (thumbnails == null || thumbnails.isEmpty) return null;
    final String? url = _plainText(_asMap(thumbnails.last)?['url']);
    if (url == null || url.isEmpty) return null;
    return url.startsWith('//') ? 'https:$url' : url;
  }

  /// Melempar nilai ke peta bila memungkinkan; selain itu `null`.
  static Map<dynamic, dynamic>? _asMap(dynamic value) =>
      value is Map<dynamic, dynamic> ? value : null;

  /// Melempar nilai ke daftar bila memungkinkan; selain itu `null`.
  static List<dynamic>? _asList(dynamic value) =>
      value is List<dynamic> ? value : null;

  /// Menentukan tipe koleksi dari awalan browseId YouTube Music (pola
  /// BitChord): MPRE/OLAK5uy_ → album, UC → artis, selain itu (VL, RD…,
  /// campuran/radio) diasumsikan playlist.
  static String _collectionType(String browseId) {
    if (browseId.startsWith('MPRE') || browseId.startsWith('OLAK5uy_')) {
      return 'album';
    }
    if (browseId.startsWith('UC')) return 'artist';
    return 'playlist';
  }

  /// True bila kartu dua baris tampak seperti video: aspek 16:9 atau
  /// thumbnail terbesarnya melebar (tidak persegi).
  static bool _isWidescreenCard(Map<dynamic, dynamic> renderer) {
    final dynamic aspectRatio = renderer['aspectRatio'];
    if (aspectRatio is String && aspectRatio.contains('16_9')) return true;
    final List<dynamic>? thumbnails = _asList(
      _asMap(
        _asMap(
          _asMap(renderer['thumbnailRenderer'])?['musicThumbnailRenderer'],
        )?['thumbnail'],
      )?['thumbnails'],
    );
    if (thumbnails == null || thumbnails.isEmpty) return false;
    final Map<dynamic, dynamic>? last = _asMap(thumbnails.last);
    final int? width = _intOf(last?['width']);
    final int? height = _intOf(last?['height']);
    if (width == null || height == null || height <= 0) return false;
    return width > height;
  }

  /// Membaca bilangan bulat dari nilai int atau string angka.
  static int? _intOf(dynamic value) =>
      value is int ? value : int.tryParse('$value');

  /// Mengambil koleksi lagu untuk album, playlist, atau artis secara mandiri.
  ///
  /// Bila [browseId] merupakan playlist ID (mis. diawali `VL`, `PL`, `RD`), trek
  /// diambil langsung dari playlist YouTube (dibatasi 50 trek untuk efisiensi memori).
  /// Bila gagal atau bukan playlist ID, dilakukan pencarian lagu relevan via [title] / [browseId].
  Future<List<MusicSection>> browse(
    String browseId, {
    String? title,
    String? type,
    int limit = 50,
  }) async {
    if (_disposed || browseId.trim().isEmpty) return const <MusicSection>[];

    final String cleanId = browseId.startsWith('VL')
        ? browseId.substring(2)
        : browseId.trim();

    // 1. Coba ambil dari YouTube playlist bila ID valid.
    try {
      final Stream<Video> videoStream = _yt.playlists.getVideos(cleanId);
      final List<MusicItem> items = <MusicItem>[];
      await for (final Video video in videoStream.take(limit)) {
        items.add(_videoToItem(video));
      }
      if (items.isNotEmpty) {
        return <MusicSection>[
          MusicSection(
            title: title != null && title.isNotEmpty ? title : 'Daftar Lagu',
            items: items,
          ),
        ];
      }
    } catch (_) {
      // Abaikan galat dan lanjutkan ke fallback pencarian judul/artis.
    }

    // 2. Fallback: cari lagu berdasarkan nama judul / artis / album.
    final String query = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : cleanId;
    final List<MusicItem> searchResults = await search(query);
    if (searchResults.isNotEmpty) {
      return <MusicSection>[
        MusicSection(
          title: title != null && title.isNotEmpty ? title : 'Daftar Lagu',
          items: searchResults,
        ),
      ];
    }

    return const <MusicSection>[];
  }

  /// Mengambil saran lagu terkait (radio YouTube) untuk satu video agar
  /// antrean selalu berisi lagu berikutnya secara otomatis.
  ///
  /// Kegagalan jaringan atau video tanpa saran mengembalikan daftar kosong —
  /// sifat radio bersifat opsional dan tidak boleh mengganggu pemutaran.
  Future<List<MusicItem>> fetchRadio(
    String videoId, {
    int limit = 50,
    Set<String> exclude = const <String>{},
  }) async {
    if (_disposed || videoId.trim().isEmpty) return const <MusicItem>[];
    try {
      final Video seed = await _yt.videos.get(videoId.trim());
      RelatedVideosList? related = await _yt.videos.getRelatedVideos(seed);
      if (related == null) return const <MusicItem>[];
      final List<MusicItem> items = <MusicItem>[];
      final Set<String> seen = <String>{...exclude};
      // Telusuri halaman saran sampai limit terpenuhi (maks. 6 halaman).
      for (
        var page = 0;
        page < 6 && related != null && items.length < limit;
        page++
      ) {
        for (final Video video in related) {
          if (items.length >= limit) break;
          final MusicItem item = _videoToItem(video);
          if (!item.isPlayable || seen.contains(item.videoId)) continue;
          seen.add(item.videoId!);
          items.add(item);
        }
        if (items.length < limit) {
          related = await related.nextPage();
        }
      }
      return items;
    } catch (_) {
      return const <MusicItem>[];
    }
  }

  /// Memetakan satu video YouTube menjadi item musik yang dapat diputar.
  MusicItem _videoToItem(Video video) {
    final String thumbnail = video.thumbnails.highResUrl.isNotEmpty
        ? video.thumbnails.highResUrl
        : video.thumbnails.standardResUrl;
    return MusicItem(
      type: 'song',
      title: video.title,
      artist: video.author,
      subtitle: video.author,
      thumbnail: thumbnail,
      videoId: video.id.value,
      duration: _formatDuration(video.duration),
    );
  }

  static String? _formatDuration(Duration? duration) {
    if (duration == null || duration <= Duration.zero) return null;
    final int total = duration.inSeconds;
    final int h = total ~/ 3600;
    final int m = (total % 3600) ~/ 60;
    final int s = total % 60;
    final String mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    final String ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  /// Menutup koneksi klien.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pending.clear();
    _loginRequired.clear();
    _streamCache.clear();
    _yt.close();
    _http.close();
  }
}
