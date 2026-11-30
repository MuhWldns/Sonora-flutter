import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../data/audio_cache_service.dart';
import '../data/music_models.dart';
import '../data/settings_store.dart';
import '../data/sonora_api.dart';
import '../data/youtube_music_service.dart';

/// Audio handler that bridges the Sonora API to [just_audio] and exposes the
/// standard [AudioHandler] surface consumed by the UI.
///
/// Ownership: the handler owns a single [AudioPlayer] playlist. Native
/// auto-advance between queue items is delegated to that playlist; the handler
/// never advances the queue manually.
///
/// Concurrency: all queue mutations run through a single serialized future
/// chain so that rapid [playItems] requests cannot interleave. The most
/// recently requested queue always wins, and a superseded request becomes a
/// no-op instead of racing the winner.
///
/// Errors: playback failures are captured from just_audio's error stream,
/// published to [error] for the UI, and reflected on [playbackState] (which
/// carries no error processing state of its own). Fire-and-forget calls
/// swallow [PlayerInterruptedException] (expected when a newer request
/// supersedes an in-flight one) but never let other failures escape unhandled.
/// Antarmuka pemutar audio Sonora yang dikonsumsi oleh lapisan UI.
abstract interface class SonoraPlaybackHandler implements AudioHandler {
  ValueListenable<String?> get error;
  Stream<Duration> get positionStream;
  Duration get position;
  /// Android equalizer exposed for the settings UI, or `null` when the
  /// platform does not support it.
  AndroidEqualizer? get equalizer;
  Future<void> playItems(List<MusicItem> items, {int startIndex = 0});
  Future<void> appendSuggestions(List<MusicItem> items, {String? afterVideoId});
  Future<void> moveQueueItem(int from, int to);
  @override
  Future<void> removeQueueItemAt(int index);
}

class SonoraAudioHandler extends BaseAudioHandler
    with SeekHandler
    implements SonoraPlaybackHandler {
  SonoraAudioHandler({
    SonoraApi? api,
    YouTubeMusicService? ytService,
    this.settings,
  }) : _yt = ytService ?? YouTubeMusicService() {
    final (AudioPlayer player, AndroidEqualizer? equalizer) =
        _createPlayerWithEffects();
    _player = player;
    _equalizer = equalizer;
    _sub = _player.sequenceStateStream.listen(_onSequenceChanged);
    _stateSub = _player.playbackEventStream.listen(_onPlaybackEvent);
    _durationSub = _player.durationStream.listen(_onDuration);
    _positionSub = _player.positionStream.listen(_onPosition);
    _errorSub = _player.errorStream.listen(_onPlayerError);
    _applyStoredEqualizer();
  }

  final YouTubeMusicService _yt;
  final SettingsStore? settings;
  late final AudioPlayer _player;
  late final AndroidEqualizer? _equalizer;

  StreamSubscription<SequenceState>? _sub;
  StreamSubscription<PlaybackEvent>? _stateSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<PlayerException>? _errorSub;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;

  PlaybackEvent? _lastEvent;
  Duration? _lastDuration;

  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();

  /// Last playback failure, or `null` when there is no error to show.
  @override
  final ValueNotifier<String?> error = ValueNotifier<String?>(null);

  /// Signature of the queue currently applied, used to ignore duplicate
  /// requests and to detect superseded requests.
  List<String> _signature = const <String>[];

  /// Number of consecutive playback errors during auto-advance.
  int _consecutiveErrors = 0;

  /// Serializes queue mutations so the latest request always wins.
  Future<void> _operations = Future<void>.value();

  /// Monotonic request counter. Each [playItems] call captures the next value;
  /// any operation whose captured value no longer matches has been superseded
  /// and must not load or start playback.
  int _generation = 0;

  bool _disposed = false;

  /// The repeat mode last requested by the UI, republished on playbackState.
  AudioServiceRepeatMode _repeatMode = AudioServiceRepeatMode.none;

  /// The most recent position reported by the player.
  @override
  Duration get position => _player.position;

  /// Position updates for the seek bar.
  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  AndroidEqualizer? get equalizer => _equalizer;

  /// Builds the [AudioPlayer] together with its Android audio effects.
  ///
  /// The equalizer must be part of the [AudioPipeline] passed to the
  /// [AudioPlayer] constructor, so both are created as a pair here. The
  /// equalizer is only created on real Android devices; elsewhere it stays
  /// `null` and playback works without effects.
  static (AudioPlayer, AndroidEqualizer?) _createPlayerWithEffects() {
    AndroidEqualizer? equalizer;
    if (!kIsWeb) {
      try {
        if (Platform.isAndroid) equalizer = AndroidEqualizer();
      } catch (_) {
        equalizer = null;
      }
    }
    final AudioPlayer player = AudioPlayer(
      audioPipeline: equalizer == null
          ? null
          : AudioPipeline(androidAudioEffects: <AndroidEqualizer>[equalizer]),
    );
    return (player, equalizer);
  }

  /// Configures the audio session and starts the background service.
  ///
  /// Safe to call on Android and web. Android is the primary target; the web
  /// implementation is provided for smoke testing.
  static Future<SonoraAudioHandler> initialize(
    SonoraApi api, {
    YouTubeMusicService? ytService,
    SettingsStore? settings,
  }) async {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
    final handler = await AudioService.init<SonoraAudioHandler>(
      builder: () =>
          SonoraAudioHandler(api: api, ytService: ytService, settings: settings),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.example.sonora_flutter.playback',
        androidNotificationChannelName: 'Sonora playback',
        androidNotificationChannelDescription:
            'Playback controls for the Sonora music player',
        androidNotificationIcon: 'drawable/ic_stat_sonora',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: false,
        androidNotificationClickStartsActivity: true,
        androidShowNotificationBadge: false,
        preloadArtwork: true,
      ),
    );
    await handler._configureSession(session);
    return handler;
  }

  Future<void> _configureSession(AudioSession session) async {
    _interruptionSub = session.interruptionEventStream.listen((event) {
      if (event.begin) {
        switch (event.type) {
          case AudioInterruptionType.duck:
            _runGuarded(() => _player.setVolume(0.5));
          case AudioInterruptionType.pause:
          case AudioInterruptionType.unknown:
            _runGuarded(pause);
        }
      } else {
        _runGuarded(() => _player.setVolume(1.0));
      }
    });
    _noisySub = session.becomingNoisyEventStream.listen((_) {
      _runGuarded(pause);
    });
  }

  /// Applies the equalizer preferences stored in [SettingsStore] once.
  ///
  /// Safe to call before any playback: just_audio keeps the requested band
  /// gains and pushes them to the platform when the pipeline activates.
  void _applyStoredEqualizer() {
    final AndroidEqualizer? equalizer = _equalizer;
    final SettingsStore? store = settings;
    if (equalizer == null || store == null) return;
    unawaited(
      equalizer.parameters
          .then((AndroidEqualizerParameters parameters) async {
        await equalizer.setEnabled(store.equalizerEnabled);
        final List<int> gains = store.equalizerBands;
        for (var i = 0; i < parameters.bands.length && i < gains.length; i++) {
          await parameters.bands[i].setGain(gains[i].toDouble());
        }
      }).catchError((Object _) {
        // The equalizer is optional; platform failures are ignored.
      }),
    );
  }

  /// Replaces the queue with [items] and starts playback at [startIndex].
  ///
  /// Unplayable items are filtered out; the identity of the requested start
  /// item is preserved by looking it up in the filtered list. Repeated calls
  /// with an identical queue are idempotent and simply (re)start playback.
  @override
  Future<void> playItems(List<MusicItem> items, {int startIndex = 0}) {
    final generation = ++_generation;
    return _enqueue(() async {
      if (_disposed || generation != _generation) return;
      final playable = items.where((item) => item.isPlayable).toList();
      if (playable.isEmpty) {
        _publishError('No playable tracks were provided.');
        return;
      }
      final requested = (startIndex >= 0 && startIndex < items.length)
          ? items[startIndex]
          : null;
      var index = requested == null
          ? 0
          : playable.indexWhere(
              (item) => _sameTrack(item, requested),
            );
      if (index < 0) index = 0;

      final signature = playable.map(_trackKey).toList();
      if (!listEquals(signature, _signature)) {
        final loaded = await _applyQueue(playable, signature, index);
        if (!loaded) return;
      } else if (_player.sequenceState.currentIndex != index) {
        // Same queue, different selected item: jump without reloading streams.
        try {
          await _player.seek(Duration.zero, index: index);
        } on PlayerInterruptedException {
          return;
        } on PlayerException catch (exception) {
          _publishError(_describe(exception));
          return;
        }
      }
      // A newer request may have arrived while loading; if so, it owns playback.
      if (_disposed || generation != _generation) return;
      _consecutiveErrors = 0;
      error.value = null;
      _publishPlaybackState();
      _startPlayback();
    });
  }

  /// Memuat lagu pertama secara langsung lalu mengisi sisanya di latar
  /// belakang. Dengan begitu audio mulai secepat mungkin tanpa menunggu
  /// resolusi seluruh antrean.
  Future<bool> _applyQueue(
    List<MusicItem> playable,
    List<String> signature,
    int startIndex,
  ) async {
    final int safeIndex = startIndex.clamp(0, playable.length - 1);

    // 1. Resolve lagu pertama saja — ini yang menentukan seberapa cepat audio mulai.
    final MusicItem firstItem = playable[safeIndex];
    Uri? firstUri;
    try {
      firstUri = await _yt.resolveStreamUri(
        firstItem.videoId!,
        quality: settings?.audioQuality ?? AudioQuality.auto,
      );
    } catch (_) {}
    if (firstUri == null) {
      _publishError('Lagu ini tidak dapat diputar saat ini.');
      return false;
    }

    // 2. Set hanya lagu pertama ke player — audio bisa langsung mulai.
    try {
      await _player.setAudioSource(
        _audioSourceFor(firstItem, firstUri),
        initialPosition: Duration.zero,
      );
    } on PlayerInterruptedException {
      return false;
    } on PlayerException catch (exception) {
      _publishError(_describe(exception));
      return false;
    } catch (exception) {
      _publishError(exception.toString());
      return false;
    }
    _signature = <String>[_trackKey(firstItem)];
    _publishQueue();
    _publishMediaItem();
    _pruneCacheIfNeeded();

    // 3. Isi sisa antrean di latar belakang — tidak menghalangi playback.
    unawaited(_fillRemainingQueue(playable, safeIndex));
    return true;
  }

  /// Mengisi sisa antrean di latar belakang setelah lagu pertama mulai.
  Future<void> _fillRemainingQueue(
    List<MusicItem> playable,
    int firstIndex,
  ) async {
    final List<(int, MusicItem)> remaining = <(int, MusicItem)>[];
    for (var i = 0; i < playable.length; i++) {
      if (i != firstIndex) remaining.add((i, playable[i]));
    }
    if (remaining.isEmpty) return;

    // Resolusi paralel terbatas (8 worker) agar tidak membanjiri YouTube.
    final List<AudioSource?> resolved = List<AudioSource?>.filled(
      remaining.length,
      null,
    );
    int cursor = 0;
    Future<void> worker() async {
      while (cursor < remaining.length) {
        final int i = cursor++;
        final (int originalIndex, MusicItem item) = remaining[i];
        final String? videoId = item.videoId;
        if (videoId == null || videoId.isEmpty) continue;
        try {
          final Uri? uri = await _yt.resolveStreamUri(
            videoId,
            quality: settings?.audioQuality ?? AudioQuality.auto,
          );
          if (uri != null) resolved[i] = _audioSourceFor(item, uri);
        } catch (_) {
          // Lewati lagu yang gagal diresolve.
        }
      }
    }
    await Future.wait(<Future<void>>[
      for (var w = 0; w < 8; w++) worker(),
    ]);

    if (_disposed) return;

    // Susun sumber sesuai urutan asli, sisipkan setelah lagu pertama.
    final List<AudioSource> sources = <AudioSource>[];
    for (final AudioSource? source in resolved) {
      if (source != null) sources.add(source);
    }
    if (sources.isEmpty) return;
    try {
      await _player.addAudioSources(sources);
      // Perbarui signature agar konsisten dengan native playlist.
      _signature = playable.map(_trackKey).toList();
      _publishQueue();
    } on PlayerInterruptedException {
      // Antrean baru menggantikan yang lama; biarkan yang terbaru menang.
    }
  }

  void _pruneCacheIfNeeded() {
    final int limitMb = settings?.cacheLimitMb ?? 500;
    if (limitMb > 0) {
      unawaited(AudioCacheService.pruneCache(maxBytes: limitMb * 1024 * 1024));
    }
  }

  /// Membangun sumber audio untuk satu lagu dengan header seperti klien YouTube.
  AudioSource _audioSourceFor(MusicItem item, Uri uri) => AudioSource.uri(
    uri,
    tag: item,
    headers: const <String, String>{
      'User-Agent':
          'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
    },
  );

  /// Menambahkan saran radio ke ekor antrean tanpa memutus lagu yang sedang
  /// diputar (AutoPlay). Lagu yang gagal diselesaikan URI-nya dilewati.
  ///
  /// Diserialisasi lewat [_enqueue] dan menunggu pemuatan awal selesai agar
  /// tidak berbenturan dengan prepare lagu pertama — benturan itulah yang
  /// membuat lagu lambat mulai dan antrean tampak kosong di UI.
  @override
  Future<void> appendSuggestions(List<MusicItem> items, {String? afterVideoId}) {
    return _enqueue(() async {
      if (_disposed || items.isEmpty) return;
      // Antrean bisa berganti selama saran diambil; lewati bila ekor antrean
      // bukan lagi lagu yang menjadi seed saran ini.
      if (afterVideoId != null) {
        final sequence = _player.sequence;
        final Object? lastTag = sequence.isNotEmpty ? sequence.last.tag : null;
        final String? lastVideoId = lastTag is MusicItem ? lastTag.videoId : null;
        if (lastVideoId != afterVideoId) return;
      }
      if (_player.playerState.processingState == ProcessingState.loading) {
        try {
          await _player.playerStateStream
              .firstWhere(
                (PlayerState state) =>
                    state.processingState != ProcessingState.loading,
              )
              .timeout(const Duration(seconds: 8));
        } catch (_) {
          return;
        }
      }
      if (_disposed) return;
      // Resolusi URI dijalankan paralel terbatas agar puluhan saran tidak
      // diselesaikan satu per satu.
      final List<AudioSource?> resolved = List<AudioSource?>.filled(
        items.length,
        null,
      );
      int cursor = 0;
      Future<void> worker() async {
        while (cursor < items.length) {
          final int i = cursor++;
          final String? videoId = items[i].videoId;
          if (videoId == null || videoId.isEmpty) continue;
          try {
            final Uri? uri = await _yt.resolveStreamUri(
              videoId,
              quality: settings?.audioQuality ?? AudioQuality.auto,
            );
            if (uri != null) resolved[i] = _audioSourceFor(items[i], uri);
          } catch (_) {
            // Lewati saran yang tidak dapat diselesaikan.
          }
        }
      }
      await Future.wait(<Future<void>>[
        for (var w = 0; w < 8; w++) worker(),
      ]);
      final List<AudioSource> sources = resolved
          .whereType<AudioSource>()
          .toList();
      if (_disposed || sources.isEmpty) return;
      try {
        await _player.addAudioSources(sources);
        _publishQueue();
      } on PlayerInterruptedException {
        // Antrean baru menggantikan yang lama; biarkan yang terbaru menang.
      }
    });
  }

  /// Memindahkan item antrean memakai operasi playlist native sehingga lagu
  /// yang sedang diputar tidak berhenti dan tidak mengulang dari awal.
  @override
  Future<void> moveQueueItem(int from, int to) {
    return _enqueue(() async {
      if (_disposed) return;
      final int count = _player.sequence.length;
      if (from < 0 || from >= count || count < 2) return;
      final int target = to.clamp(0, count - 1);
      if (target == from) return;
      final AudioSource source = _player.sequence[from];
      try {
        await _player.removeAudioSourceAt(from);
        await _player.insertAudioSource(target, source);
      } on PlayerInterruptedException {
        return;
      }
      if (_signature.length == count && from < _signature.length) {
        final String key = _signature.removeAt(from);
        _signature.insert(target.clamp(0, _signature.length), key);
      }
      _publishQueue();
    });
  }

  /// Menghapus satu item antrean tanpa memuat ulang seluruh playlist.
  @override
  Future<void> removeQueueItemAt(int index) {
    return _enqueue(() async {
      if (_disposed) return;
      final int count = _player.sequence.length;
      if (index < 0 || index >= count || count <= 1) return;
      try {
        await _player.removeAudioSourceAt(index);
      } on PlayerInterruptedException {
        return;
      }
      if (_signature.length == count && index < _signature.length) {
        _signature.removeAt(index);
      }
      _publishQueue();
    });
  }

  /// Starts playback without awaiting its lifetime.
  ///
  /// [AudioPlayer.play]'s future completes only when playback later pauses,
  /// stops, or reaches the end, so awaiting it would stall the operation chain
  /// for an entire track. Failures are published instead of escaping.
  void _startPlayback() {
    if (_disposed) return;
    unawaited(
      _player.play().catchError((Object cause) {
        if (cause is PlayerInterruptedException) return;
        _publishError(
          cause is PlayerException ? _describe(cause) : cause.toString(),
        );
      }),
    );
  }

  /// Serializes [operation] behind any in-flight queue mutation.
  ///
  /// The returned future never completes with an error: unexpected failures
  /// are published to [error] instead of escaping to an un-awaited caller.
  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _operations.then((_) => operation());
    _operations = next.catchError((Object _) {});
    return next.catchError((Object cause) {
      _publishError(cause.toString());
    });
  }

  /// Runs [operation] without letting errors escape, recording them instead.
  void _runGuarded(Future<void> Function() operation) {
    unawaited(
      operation().catchError((Object cause, StackTrace stackTrace) {
        _publishError(cause.toString());
      }),
    );
  }

  void _onSequenceChanged(SequenceState _) {
    if (_disposed) return;
    _publishQueue();
    _publishMediaItem();
  }

  void _onPlaybackEvent(PlaybackEvent event) {
    _lastEvent = event;
    if (_disposed) return;
    if (_player.playing && _player.processingState == ProcessingState.ready) {
      _consecutiveErrors = 0;
    }
    _publishPlaybackState();
  }

  void _onDuration(Duration? duration) {
    if (_disposed || duration == _lastDuration) return;
    _lastDuration = duration;
    // Republish the current item so the seek bar receives the real duration
    // once the stream has been probed.
    _publishMediaItem();
  }

  void _onPosition(Duration position) {
    if (_disposed || _positionController.isClosed) return;
    if (position.inSeconds > 2) {
      _consecutiveErrors = 0;
    }
    _positionController.add(position);
  }

  void _onPlayerError(PlayerException exception) {
    _publishError(_describe(exception));
    _consecutiveErrors++;
    if (_consecutiveErrors <= 3 && _player.hasNext) {
      Future<void>.delayed(const Duration(milliseconds: 1200), () {
        if (!_disposed && _player.hasNext) {
          unawaited(skipToNext());
        }
      });
    } else {
      _consecutiveErrors = 0;
    }
  }

  void _publishPlaybackState() {
    if (_disposed) return;
    final event = _lastEvent;
    final state = _player.playerState;
    final message = error.value;
    final inError = message != null;
    playbackState.add(
      PlaybackState(
        processingState: inError
            ? AudioProcessingState.idle
            : _mapProcessing(state.processingState),
        playing: inError ? false : state.playing,
        controls: <MediaControl>[
          MediaControl.skipToPrevious,
          if (state.playing && !inError) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        androidCompactActionIndices: const <int>[0, 1, 2],
        systemActions: const <MediaAction>{
          MediaAction.seek,
        },
        updatePosition: event?.updatePosition ?? _player.position,
        bufferedPosition: event?.bufferedPosition ?? Duration.zero,
        speed: _player.speed,
        // just_audio has no ProcessingState.error and its PlaybackEvent error
        // fields are unreachable; playback failures are carried by the error
        // notifier and reflected on the controls instead.
        errorCode: inError ? 1 : null,
        errorMessage: message,
        repeatMode: _repeatMode,
        shuffleMode: _player.shuffleModeEnabled
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        queueIndex: event?.currentIndex ?? _player.currentIndex,
      ),
    );
  }

  AudioProcessingState _mapProcessing(ProcessingState state) {
    switch (state) {
      case ProcessingState.idle:
        return AudioProcessingState.idle;
      case ProcessingState.loading:
        return AudioProcessingState.loading;
      case ProcessingState.buffering:
        return AudioProcessingState.buffering;
      case ProcessingState.ready:
        return AudioProcessingState.ready;
      case ProcessingState.completed:
        return AudioProcessingState.completed;
    }
  }

  void _publishQueue() {
    if (_disposed) return;
    final items = <MediaItem>[];
    for (final source in _player.sequenceState.sequence) {
      final item = _mediaItemFor(source);
      if (item != null) items.add(item);
    }
    queue.add(List<MediaItem>.unmodifiable(items));
  }

  void _publishMediaItem() {
    if (_disposed) return;
    mediaItem.add(_mediaItemFor(_player.sequenceState.currentSource));
  }

  MediaItem? _mediaItemFor(IndexedAudioSource? source) {
    final item = source?.tag;
    if (item is! MusicItem || item.videoId == null) return null;
    // Canonical track identity is its videoId, decoupling player queue from
    // external proxy configuration.
    final id = item.videoId!;
    final thumbnail = item.thumbnail;
    return MediaItem(
      id: id,
      title: item.title,
      artist: item.artist.isEmpty ? null : item.artist,
      artUri: (thumbnail != null && thumbnail.isNotEmpty)
          ? Uri.tryParse(thumbnail)
          : null,
      // Use the real probed duration when available; the source listing often
      // has none, and the seek bar needs a duration to render.
      duration: _player.duration ?? _parseDuration(item.duration),
      extras: <String, dynamic>{'videoId': item.videoId},
    );
  }

  void _publishError(String message) {
    if (_disposed) return;
    error.value = message;
    // Re-broadcast so the error code/message and controls update.
    _publishPlaybackState();
  }

  bool _sameTrack(MusicItem a, MusicItem b) {
    final aId = a.videoId;
    final bId = b.videoId;
    if (aId != null && bId != null) return aId == bId;
    return identical(a, b);
  }

  String _trackKey(MusicItem item) => item.videoId ?? item.title;

  String _describe(PlayerException exception) {
    final message = exception.message ?? '';
    final code = '${exception.code}';
    if (message.contains('500') || code.contains('500')) {
      return 'Lagu ini tidak dapat diputar saat ini (format audio dibatasi oleh YouTube).';
    }
    if (message.contains('403') || code.contains('403')) {
      return 'Akses pemutaran dibatasi oleh YouTube (403 Forbidden).';
    }
    if (message.contains('404') || code.contains('404')) {
      return 'Audio tidak ditemukan atau telah dihapus (404 Not Found).';
    }
    if (message.contains('HttpDataSource') ||
        message.contains('SocketException') ||
        message.contains('Connection refused') ||
        message.contains('timed out')) {
      return 'Gagal memuat audio. Periksa koneksi internet Anda.';
    }
    return message.isNotEmpty ? message : 'Gagal memutar lagu (Error $code)';
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    if (_disposed) return;
    await _player.setShuffleModeEnabled(
      shuffleMode == AudioServiceShuffleMode.all,
    );
    _publishPlaybackState();
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    if (_disposed) return;
    _repeatMode = repeatMode;
    await _player.setLoopMode(switch (repeatMode) {
      AudioServiceRepeatMode.none => LoopMode.off,
      AudioServiceRepeatMode.one => LoopMode.one,
      AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => LoopMode.all,
    });
    _publishPlaybackState();
  }

  @override
  Future<void> play() async {
    // AudioPlayer.play()'s future completes only at pause/stop/end, so it must
    // not be awaited; _startPlayback reports failures via the error notifier.
    error.value = null;
    _startPlayback();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    await _player.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_disposed) return;
    error.value = null;
    await _player.seek(position);
  }

  @override
  Future<void> skipToNext() async {
    if (_disposed) return;
    if (_player.hasNext) {
      error.value = null;
      await _player.seekToNext();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_disposed) return;
    if (_player.hasPrevious) {
      error.value = null;
      await _player.seekToPrevious();
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (_disposed) return;
    final sequence = _player.sequenceState.sequence;
    if (index < 0 || index >= sequence.length) return;
    error.value = null;
    await _player.seek(Duration.zero, index: index);
  }

  @override
  Future<void> stop() async {
    if (_disposed) return;
    // Invalidate any queued or in-flight playItems so a pending load cannot
    // start playback after the user has stopped.
    _generation++;
    await _player.stop();
    // Drop the applied queue so a later proxy change is never reused with
    // stale stream URLs; the next playItems rebuilds everything.
    _signature = const <String>[];
    queue.add(const <MediaItem>[]);
    mediaItem.add(null);
    await super.stop();
  }

  /// Releases the player, subscriptions, and streams.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sub?.cancel();
    await _stateSub?.cancel();
    await _durationSub?.cancel();
    await _positionSub?.cancel();
    await _errorSub?.cancel();
    await _interruptionSub?.cancel();
    await _noisySub?.cancel();
    await _player.dispose();
    await _positionController.close();
    _yt.dispose();
    error.dispose();
  }

  static Duration? _parseDuration(String? value) {
    if (value == null) return null;
    final parts = value.split(':');
    if (parts.length < 2 || parts.length > 3) return null;
    final seconds = <int>[];
    for (final part in parts) {
      final parsed = int.tryParse(part.trim());
      if (parsed == null || parsed < 0) return null;
      seconds.add(parsed);
    }
    Duration duration = Duration.zero;
    for (final part in seconds) {
      duration = duration * 60 + Duration(seconds: part);
    }
    return duration;
  }
}
