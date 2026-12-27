import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:window_manager/window_manager.dart';

import '../models/audio_track.dart';
import '../models/playback_repeat_mode.dart';
import '../providers/audio_provider.dart';
import '../providers/settings_provider.dart';
import 'audio_player_service.dart';
import 'linux_mpris_artwork.dart';
import 'linux_window_service.dart';
import 'log_service.dart';

final linuxMprisServiceProvider = Provider((ref) {
  final service = LinuxMprisService(ref);
  ref.onDispose(service.dispose);
  return service;
});

const _root = 'org.mpris.MediaPlayer2';
const _player = '$_root.Player';
const _path = '/org/mpris/MediaPlayer2';

const _methods = {
  _root: {'Raise': '', 'Quit': ''},
  _player: {
    'Next': '',
    'Previous': '',
    'Play': '',
    'Pause': '',
    'PlayPause': '',
    'Stop': '',
    'Seek': 'x',
    'SetPosition': 'ox',
    'OpenUri': 's',
  },
};
const _writable = {'Rate', 'Volume', 'Shuffle', 'LoopStatus'};
const _loopModes = {
  'None': PlaybackRepeatMode.off,
  'Track': PlaybackRepeatMode.one,
  'Playlist': PlaybackRepeatMode.all,
};

/// Only the main engine owns the session bus name. Playback does not depend
/// on a session bus, a shell, or a particular audio backend.
class LinuxMprisService extends DBusObject {
  LinuxMprisService(this._ref)
    : _audio = _ref.read(audioPlayerServiceProvider),
      _controller = _ref.read(audioPlayerControllerProvider.notifier),
      super(DBusObjectPath(_path)) {
    _ref.listen(audioPlayerControllerProvider, (_, _) => _refresh());
    _ref.listen(privacyModeSettingsProvider, (_, _) => _refresh());
    _ref.listen(currentTrackProvider, (_, _) => _refresh());
    _ref.listen(queueProvider, (_, _) => _refresh());
    _ref.listen(isTrackLoadingProvider, (_, _) => _refresh());
    _ref.listen(durationProvider, (_, _) => _refresh());
  }

  final Ref _ref;
  final AudioPlayerService _audio;
  final AudioPlayerController _controller;
  final _artwork = LinuxMprisArtwork();
  StreamSubscription<Duration>? _seeks;
  Map<String, DBusValue> _last = {};
  bool _active = false;
  bool _disposed = false;
  int? _stoppedGeneration;

  Future<void> start() async {
    try {
      final bus = DBusClient.session();
      await bus.registerObject(this).timeout(const Duration(seconds: 5));
      if (_disposed) return;
      final reply = await bus
          .requestName(
            '$_root.kikoflu',
            flags: {DBusRequestNameFlag.doNotQueue},
          )
          .timeout(const Duration(seconds: 5));
      if (reply != DBusRequestNameReply.primaryOwner || _disposed) {
        await dispose();
        return;
      }
      LinuxWindowService.instance.onClosing = dispose;
      _active = true;
      _seeks = _audio.seekStream.listen((position) {
        if (_track != null) {
          if (_stoppedGeneration != null) {
            _stoppedGeneration = null;
            _refresh();
          }
          unawaited(
            _send(
              emitSignal(_player, 'Seeked', [
                DBusInt64(position.inMicroseconds),
              ]),
            ),
          );
        }
      });
      _refresh();
    } catch (error) {
      LogService.instance.warning(
        '无法注册媒体控制: ${error.runtimeType}',
        tag: 'MPRIS',
      );
      await dispose();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _active = false;
    await _seeks?.cancel();
    await _artwork.clear();
    try {
      await client?.close();
    } catch (_) {
      // The session bus may have already exited.
    }
  }

  Future<void> _send(Future<void> signal) async {
    try {
      await signal;
    } catch (_) {
      await dispose();
    }
  }

  AudioTrack? get _track =>
      _audio.isSwitchingTrack ? null : _audio.currentTrack;
  DBusObjectPath get _trackId =>
      DBusObjectPath('$_path/track/t${_audio.trackGeneration}');

  int? get _length {
    final duration = _audio.duration?.inMicroseconds ?? 0;
    if (duration > 0) return duration;
    final declared = _track?.duration?.inMicroseconds ?? 0;
    return declared > 0 ? declared : null;
  }

  String get _status {
    if (_track == null) return 'Stopped';
    if (!_audio.playing && _stoppedGeneration == _audio.trackGeneration) {
      return 'Stopped';
    }
    return switch (_audio.playerState.processingState) {
      ProcessingState.idle || ProcessingState.completed => 'Stopped',
      _ => _audio.playing ? 'Playing' : 'Paused',
    };
  }

  int get _position {
    if (_status == 'Stopped') return 0;
    final us = _audio.position.inMicroseconds;
    return us.clamp(0, _length ?? 0x7fffffffffffffff);
  }

  DBusDict get _metadata {
    final track = _track;
    if (track == null) return DBusDict.stringVariant({});
    final privacy = _ref.read(privacyModeSettingsProvider);
    final masked = privacy.enabled && privacy.maskTitle;
    return DBusDict.stringVariant({
      'mpris:trackid': _trackId,
      if (_length case final length?) 'mpris:length': DBusInt64(length),
      'xesam:title': DBusString(masked ? privacy.customTitle : track.title),
      if (!masked && (track.artist?.isNotEmpty ?? false))
        'xesam:artist': DBusArray.string([track.artist!]),
      if (!masked && (track.album?.isNotEmpty ?? false))
        'xesam:album': DBusString(track.album!),
      if (_artwork.uriFor(track, privacy.enabled && privacy.blurCover)
          case final uri?)
        'mpris:artUrl': DBusString(uri.toString()),
    });
  }

  static final _identity = <String, DBusValue>{
    'Identity': const DBusString('KikoFlu'),
    'DesktopEntry': const DBusString('com.meteor.kikoflu'),
    'CanQuit': const DBusBoolean(true),
    'CanRaise': const DBusBoolean(true),
    'HasTrackList': const DBusBoolean(false),
    'SupportedUriSchemes': DBusArray.string([]),
    'SupportedMimeTypes': DBusArray.string([]),
  };

  Map<String, DBusValue> get _properties {
    final state = _ref.read(audioPlayerControllerProvider);
    final ready = _track != null;
    return {
      'PlaybackStatus': DBusString(_status),
      'LoopStatus': DBusString(switch (state.repeatMode) {
        PlaybackRepeatMode.one => 'Track',
        PlaybackRepeatMode.all => 'Playlist',
        _ => 'None',
      }),
      'Shuffle': DBusBoolean(state.repeatMode == PlaybackRepeatMode.shuffle),
      'Volume': DBusDouble(state.volume),
      'Rate': DBusDouble(state.speed),
      'MinimumRate': const DBusDouble(0.5),
      'MaximumRate': const DBusDouble(2),
      'Metadata': _metadata,
      'CanGoNext': DBusBoolean(ready && _audio.hasNext),
      'CanGoPrevious': DBusBoolean(ready && _audio.hasPrevious),
      'CanPlay': DBusBoolean(ready),
      'CanPause': DBusBoolean(ready),
      'CanSeek': DBusBoolean(ready && _length != null),
      'CanControl': const DBusBoolean(true),
    };
  }

  void _refresh() {
    if (!_active) return;
    if (_audio.playing) _stoppedGeneration = null;
    final privacy = _ref.read(privacyModeSettingsProvider);
    _artwork.update(_track, privacy.enabled && privacy.blurCover, _refresh);
    final current = _properties;
    final changed = Map.of(current)..removeWhere((k, v) => _last[k] == v);
    _last = current;
    if (changed.isNotEmpty) {
      unawaited(
        _send(emitPropertiesChanged(_player, changedProperties: changed)),
      );
    }
  }

  Map<String, DBusValue>? _values(String interface) => switch (interface) {
    _root => _identity,
    _player => {..._properties, 'Position': DBusInt64(_position)},
    _ => null,
  };

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    final values = _values(interface);
    if (values == null) return DBusMethodErrorResponse.unknownInterface();
    final value = values[name];
    if (value == null) return DBusMethodErrorResponse.unknownProperty();
    return DBusGetPropertyResponse(value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    final values = _values(interface);
    if (values == null) return DBusMethodErrorResponse.unknownInterface();
    return DBusGetAllPropertiesResponse(values);
  }

  @override
  Future<DBusMethodResponse> setProperty(
    String interface,
    String name,
    DBusValue value,
  ) async {
    final values = _values(interface);
    if (values == null) return DBusMethodErrorResponse.unknownInterface();
    if (!values.containsKey(name)) {
      return DBusMethodErrorResponse.unknownProperty();
    }
    if (!_writable.contains(name)) {
      return DBusMethodErrorResponse.propertyReadOnly();
    }
    if (values[name]!.signature != value.signature) {
      return DBusMethodErrorResponse.invalidArgs();
    }

    try {
      switch (name) {
        case 'Volume':
          final volume = value.asDouble();
          if (!volume.isFinite) return DBusMethodErrorResponse.invalidArgs();
          await _controller.setVolume(volume.clamp(0.0, 1.0));
        case 'Rate':
          final rate = value.asDouble();
          if (rate == 0) {
            if (_audio.playing) await _controller.pause();
          } else if (rate >= 0.5 && rate <= 2.0) {
            await _controller.setSpeed(rate);
          } else {
            return DBusMethodErrorResponse.invalidArgs();
          }
        // Repeat and shuffle are mutually exclusive in the app. Enabling
        // either clears the other, disabling an inactive mode is a no-op.
        case 'Shuffle':
          if (value != values[name]) {
            await _controller.setRepeatMode(
              value.asBoolean()
                  ? PlaybackRepeatMode.shuffle
                  : PlaybackRepeatMode.off,
            );
          }
        case 'LoopStatus':
          final mode = _loopModes[value.asString()];
          if (mode == null) return DBusMethodErrorResponse.invalidArgs();
          if (value != values[name]) await _controller.setRepeatMode(mode);
      }
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed();
    }
  }

  Future<void> _skip(bool next) async {
    if (_track == null || !(next ? _audio.hasNext : _audio.hasPrevious)) return;
    final status = _status;
    if (next) {
      await _controller.skipToNext(playAfterSkip: status == 'Playing');
    } else {
      await _controller.skipToPrevious(playAfterSkip: status == 'Playing');
    }
    if (status == 'Stopped' && !_audio.playing) {
      _stoppedGeneration = _audio.trackGeneration;
      _refresh();
    }
  }

  Future<void> _seek(int us, {required bool relative}) async {
    final length = _length;
    if (_track == null || length == null) return;
    if (relative) {
      final position = _position;
      if (us > length - position) return _skip(true);
      us = us < -position ? 0 : position + us;
    }
    if (us < 0 || us > length) return;
    await _controller.seekAndPersist(Duration(microseconds: us));
  }

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    final methods = _methods[methodCall.interface];
    if (methods == null) return DBusMethodErrorResponse.unknownInterface();
    final signature = methods[methodCall.name];
    if (signature == null) return DBusMethodErrorResponse.unknownMethod();
    if (methodCall.signature.value != signature) {
      return DBusMethodErrorResponse.invalidArgs();
    }
    try {
      switch (methodCall.name) {
        case 'Raise':
          await windowManager.focus();
        case 'Quit':
          await windowManager.close();
        case 'OpenUri':
          return DBusMethodErrorResponse.notSupported();
        case 'Next':
        case 'Previous':
          await _skip(methodCall.name == 'Next');
        case 'Play':
        case 'PlayPause':
          if (_track == null) {
            if (methodCall.name == 'PlayPause') {
              return DBusMethodErrorResponse.notSupported();
            }
          } else if (_status != 'Playing') {
            if (_status == 'Stopped') {
              final id = _trackId;
              await _controller.seek(Duration.zero);
              if (id != _trackId) break;
            }
            await _controller.play();
          } else if (methodCall.name == 'PlayPause') {
            await _controller.pause();
          }
        case 'Pause':
          if (_audio.playing) await _controller.pause();
        case 'Stop':
          if (_status != 'Stopped') {
            final generation = _audio.trackGeneration;
            await _controller.stop();
            _stoppedGeneration = generation;
            _refresh();
          }
        case 'Seek':
          await _seek(methodCall.values.single.asInt64(), relative: true);
        case 'SetPosition':
          if (methodCall.values.first == _trackId) {
            await _seek(methodCall.values.last.asInt64(), relative: false);
          }
      }
      return DBusMethodSuccessResponse();
    } catch (_) {
      // Never put backend exceptions (which can include credentials) on the bus.
      return DBusMethodErrorResponse.failed();
    }
  }

  @override
  List<DBusIntrospectInterface> introspect() => [
    for (final entry in _methods.entries)
      DBusIntrospectInterface(
        entry.key,
        methods: [
          for (final method in entry.value.entries)
            DBusIntrospectMethod(
              method.key,
              args: [
                for (final type in method.value.split(''))
                  DBusIntrospectArgument(
                    DBusSignature(type),
                    DBusArgumentDirection.in_,
                  ),
              ],
            ),
        ],
        properties: [
          for (final p in _values(entry.key)!.entries)
            DBusIntrospectProperty(
              p.key,
              p.value.signature,
              access: _writable.contains(p.key)
                  ? DBusPropertyAccess.readwrite
                  : DBusPropertyAccess.read,
              annotations: [
                if (p.key == 'Position')
                  DBusIntrospectAnnotation(
                    'org.freedesktop.DBus.Property.EmitsChangedSignal',
                    'false',
                  ),
              ],
            ),
        ],
        signals: [
          if (entry.key == _player)
            DBusIntrospectSignal(
              'Seeked',
              args: [
                DBusIntrospectArgument(
                  DBusSignature('x'),
                  DBusArgumentDirection.out,
                ),
              ],
            ),
        ],
      ),
  ];
}
