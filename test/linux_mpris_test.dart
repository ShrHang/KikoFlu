import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/playback_repeat_mode.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/settings_provider.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';
import 'package:kikoeru_flutter/src/services/linux_mpris_artwork.dart';
import 'package:kikoeru_flutter/src/services/linux_mpris_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _root = 'org.mpris.MediaPlayer2';
const _player = '$_root.Player';
const _track = AudioTrack(
  id: 'private-id',
  title: 'Title',
  url: 'https://example.test/audio?token=secret',
  artworkUrl: 'https://example.test/cover?token=secret',
  artist: 'Artist',
  album: 'Album',
);

class _Audio extends Fake implements AudioPlayerService {
  @override
  AudioTrack? currentTrack = _track;
  @override
  int trackGeneration = 1;
  @override
  bool isSwitchingTrack = false;
  @override
  bool hasNext = true;
  @override
  bool hasPrevious = false;
  @override
  bool playing = false;
  @override
  Duration position = const Duration(seconds: 2);
  @override
  Duration? duration = const Duration(seconds: 10);
  @override
  PlayerState get playerState => PlayerState(playing, ProcessingState.ready);
  @override
  List<AudioTrack> get queue => [_track, _track];
  @override
  Stream<AudioTrack?> get currentTrackStream => const Stream.empty();
  @override
  Stream<List<AudioTrack>> get queueStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<bool> get trackLoadingStream => const Stream.empty();
  @override
  Future<void> updateHapticsSettings({
    required bool enabled,
    required double intensity,
  }) async {}
  @override
  Future<void> updatePrivacySettings({
    required bool enabled,
    required bool blurCover,
    required bool maskTitle,
    required String customTitle,
  }) async {}
  @override
  Future<void> setRepeatMode(PlaybackRepeatMode mode) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setSpeed(double speed) async {}
}

class _Controller extends AudioPlayerController {
  _Controller(this.audio, Ref ref) : super(audio, ref);
  final _Audio audio;
  final seeks = <Duration>[];
  final skips = <bool>[];

  @override
  Future<void> stop() async => audio.playing = false;
  @override
  Future<void> play() async => audio.playing = true;
  @override
  Future<void> seek(Duration position) async => audio.position = position;
  @override
  Future<void> seekAndPersist(Duration position) async => seeks.add(position);
  @override
  Future<void> skipToNext({bool playAfterSkip = true}) async =>
      skips.add(playAfterSkip);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late _Audio audio;
  late _Controller controller;
  late LinuxMprisService service;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    audio = _Audio();
    container = ProviderContainer(
      overrides: [
        audioPlayerServiceProvider.overrideWithValue(audio),
        audioPlayerControllerProvider.overrideWith(
          (ref) => controller = _Controller(audio, ref),
        ),
      ],
    );
    addTearDown(container.dispose);
    // Exercise the exported object directly without touching the desktop bus.
    service = container.read(linuxMprisServiceProvider);
  });

  Future<Map<String, DBusValue>> properties([
    String interface = _player,
  ]) async => (await service.getAllProperties(
    interface,
  )).returnValues.single.asStringVariantDict();

  Future<Map<String, DBusValue>> metadata() async =>
      (await properties())['Metadata']!.asStringVariantDict();

  Future<DBusMethodResponse> call(
    String name, [
    List<DBusValue> args = const [],
  ]) => service.handleMethodCall(
    DBusMethodCall(sender: null, interface: _player, name: name, values: args),
  );

  test(
    'exports only safe fields, hides work identity and clears stale metadata',
    () async {
      expect(
        (await properties(_root))['DesktopEntry'],
        const DBusString('com.meteor.kikoflu'),
      );
      final original = await metadata();
      expect(original['mpris:trackid'], isA<DBusObjectPath>());
      expect(original['mpris:length'], const DBusInt64(10000000));
      expect(original['xesam:artist'], DBusArray.string(['Artist']));
      expect(original['xesam:album'], const DBusString('Album'));
      expect(original.toString(), isNot(matches('private|token|secret|https')));
      final privacy = container.read(privacyModeSettingsProvider.notifier);
      await privacy.setCustomTitle('Masked');
      await privacy.setMaskTitle(true);
      await privacy.setEnabled(true);
      expect(await metadata(), {
        'mpris:trackid': original['mpris:trackid'],
        'mpris:length': original['mpris:length'],
        'xesam:title': const DBusString('Masked'),
      });
      await privacy.setEnabled(false);
      expect(await metadata(), original);
      audio.isSwitchingTrack = true;
      expect(await metadata(), isEmpty);
      audio.isSwitchingTrack = false;
      audio.currentTrack = null;
      expect(await metadata(), isEmpty);
      final empty = await properties();
      for (final key in [
        'CanPlay',
        'CanPause',
        'CanSeek',
        'CanGoNext',
        'CanGoPrevious',
      ]) {
        expect(empty[key], const DBusBoolean(false));
      }
      expect(empty['Position'], const DBusInt64(0));
      expect(empty['PlaybackStatus'], const DBusString('Stopped'));
    },
  );

  test(
    'artwork is anonymous, revoked on masking and never restored by a stale blur',
    () async {
      final art = LinuxMprisArtwork();
      addTearDown(art.clear);
      final source = File('assets/icons/app_icon_login.png').absolute.uri;
      final localTrack = _track.copyWith(artworkUrl: source.toString());
      final loaded = Completer<void>();
      art.update(localTrack, false, loaded.complete);
      await loaded.future.timeout(const Duration(seconds: 5));
      final published = art.uriFor(localTrack, false)!;
      expect(published.scheme, 'file');
      expect(published.path, isNot(contains('app_icon_login')));
      expect(await File.fromUri(published).exists(), isTrue);

      art.update(localTrack, true, () => fail('published stale artwork'));
      expect(art.uriFor(localTrack, false), isNull);
      expect(art.uriFor(localTrack, true), isNull);
      await art.clear();
      await pumpEventQueue();
      expect(art.uriFor(localTrack, true), isNull);
      expect(await File.fromUri(published).exists(), isFalse);
    },
  );

  test('Stop keeps the track, and Play starts it at zero', () async {
    audio.playing = true;
    await call('Stop');
    final stopped = await properties();
    expect(stopped['PlaybackStatus'], const DBusString('Stopped'));
    expect(stopped['Position'], const DBusInt64(0));
    expect(stopped['CanPlay'], const DBusBoolean(true));
    await call('Next');
    expect(controller.skips, [false]);
    await call('Play');
    expect(audio.position, Duration.zero);
    expect(audio.playing, isTrue);
  });

  test(
    'seek uses microseconds, respects generation, length and queue boundaries',
    () async {
      final id = (await metadata())['mpris:trackid']!;
      await call('Seek', [const DBusInt64(-3000000)]);
      await call('Seek', [const DBusInt64(123)]);
      await call('SetPosition', [id, const DBusInt64(3000000)]);
      await call('SetPosition', [id, const DBusInt64(10000001)]);
      audio.trackGeneration++;
      expect((await metadata())['mpris:trackid'], isNot(id));
      await call('SetPosition', [id, const DBusInt64(4000000)]);
      await call('Seek', [const DBusInt64(0x7fffffffffffffff)]);
      audio.playing = true;
      await call('Next');
      audio.hasNext = false;
      await call('Next');
      expect(controller.skips, [false, true]);
      audio.duration = null;
      expect((await properties())['CanSeek'], const DBusBoolean(false));
      await call('Seek', [const DBusInt64(500)]);
      expect(controller.seeks, [
        Duration.zero,
        const Duration(microseconds: 2000123),
        const Duration(seconds: 3),
      ]);
    },
  );

  test(
    'desktop settings flow through the UI controller and validate signatures',
    () async {
      Future<DBusMethodResponse> set(String key, DBusValue value) =>
          service.setProperty(_player, key, value);
      await set('LoopStatus', const DBusString('Playlist'));
      await set('Shuffle', const DBusBoolean(true));
      expect((await properties())['LoopStatus'], const DBusString('None'));
      await set('LoopStatus', const DBusString('None'));
      expect(
        container.read(audioPlayerControllerProvider).repeatMode,
        PlaybackRepeatMode.shuffle,
      );
      await set('LoopStatus', const DBusString('Track'));
      expect((await properties())['Shuffle'], const DBusBoolean(false));
      await set('Volume', const DBusDouble(-2));
      await set('Rate', const DBusDouble(1.5));
      expect(container.read(audioPlayerControllerProvider).volume, 0);
      expect(container.read(audioPlayerControllerProvider).speed, 1.5);
      expect(
        await set('Volume', const DBusDouble(double.nan)),
        isA<DBusMethodErrorResponse>(),
      );
      expect(
        await set('Rate', const DBusDouble(3)),
        isA<DBusMethodErrorResponse>(),
      );
      expect(
        await set('Rate', const DBusString('1')),
        isA<DBusMethodErrorResponse>(),
      );
      expect(
        await set('Position', const DBusInt64(1)),
        isA<DBusMethodErrorResponse>(),
      );
      expect(await call('Seek'), isA<DBusMethodErrorResponse>());
      expect(
        await call('OpenUri', [const DBusString('file:///a')]),
        isA<DBusMethodErrorResponse>(),
      );
    },
  );
}
