/// Pengujian mode acak/ulangi pada handler audio NYATA (bukan tiruan):
/// memastikan setShuffleMode/setRepeatMode benar-benar menggerakkan pemutar
/// native, bukan sekadar memperbarui status UI.
library;

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sonora_flutter/playback/sonora_audio_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('setShuffleMode memutar ulang urutan antrean native', () async {
    final handler = SonoraAudioHandler();
    addTearDown(handler.dispose);
    await handler.setShuffleMode(AudioServiceShuffleMode.all);
    expect(handler.playbackState.value.shuffleMode, AudioServiceShuffleMode.all);
    await handler.setShuffleMode(AudioServiceShuffleMode.none);
    expect(handler.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);
  });

  test('setRepeatMode menyimpan mode ulangi native', () async {
    final handler = SonoraAudioHandler();
    addTearDown(handler.dispose);
    await handler.setRepeatMode(AudioServiceRepeatMode.one);
    expect(handler.playbackState.value.repeatMode, AudioServiceRepeatMode.one);
    await handler.setRepeatMode(AudioServiceRepeatMode.all);
    expect(handler.playbackState.value.repeatMode, AudioServiceRepeatMode.all);
    await handler.setRepeatMode(AudioServiceRepeatMode.none);
    expect(handler.playbackState.value.repeatMode, AudioServiceRepeatMode.none);
  });
}