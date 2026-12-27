import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:path/path.dart' as p;

import '../models/audio_track.dart';
import '../utils/image_blur_util.dart';
import '../utils/local_file_url.dart';

/// Never share the original URL, download path or embedded image metadata.
/// Only read local files and the same cover cache as the mini player.
class LinuxMprisArtwork {
  AudioTrack? _track;
  bool _blur = false;
  int _generation = 0;
  Directory? _directory;
  Uri? _uri;

  Uri? uriFor(AudioTrack track, bool blur) =>
      identical(track, _track) && blur == _blur ? _uri : null;

  void update(AudioTrack? track, bool blur, void Function() notify) {
    if (identical(_track, track) && _blur == blur) return;
    unawaited(clear());
    _track = track;
    _blur = blur;
    if (track?.artworkUrl != null) {
      unawaited(_load(track!, blur, _generation, notify));
    }
  }

  Future<void> clear() async {
    ++_generation;
    _track = null;
    _uri = null;
    final previous = _directory;
    _directory = null;
    if (previous != null) await _remove(previous);
  }

  Future<void> _remove(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // The desktop may have already cleared the runtime directory.
    }
  }

  Future<void> _load(
    AudioTrack track,
    bool blur,
    int generation,
    void Function() notify,
  ) async {
    Directory? directory;
    try {
      var path = await _localPath(track);
      if (path == null || generation != _generation) return;
      if (blur) {
        // Only blur a local image. Never fall back to the original on failure.
        final blurred = await ImageBlurUtil.blurNetworkImageToFile(
          LocalFileUrl.fromPath(path),
        );
        path = LocalFileUrl.pathFromUrl(blurred);
        if (path == null || generation != _generation) return;
      }
      final data = await _thumbnail(File(path));
      if (data == null || generation != _generation) return;
      final runtime = Platform.environment['XDG_RUNTIME_DIR'];
      final parent = runtime != null
          ? Directory(runtime)
          : Directory.systemTemp;
      directory = await parent.createTemp('kikoflu-');
      final file = File(p.join(directory.path, 'cover.png'));
      await file.writeAsBytes(data.buffer.asUint8List());
      if (generation != _generation) return;
      _uri = file.uri;
      _directory = directory;
      directory = null;
      notify();
    } catch (_) {
      // A missing, invalid or uncached cover leaves the artwork field absent.
    } finally {
      if (directory != null) await _remove(directory);
    }
  }

  Future<String?> _localPath(AudioTrack track) async {
    final url = track.artworkUrl!;
    final local = LocalFileUrl.pathFromUrl(url);
    if (local != null) return local;
    final key = track.workId == null ? url : 'work_cover_${track.workId}';
    final cached = await CachedNetworkImageProvider.defaultCacheManager
        .getFileFromCache(key);
    return cached?.originalUrl == url ? cached?.file.path : null;
  }

  Future<ByteData?> _thumbnail(File file) async {
    final codec = await ui.instantiateImageCodec(
      await file.readAsBytes(),
      targetWidth: 384,
      allowUpscaling: false,
    );
    try {
      final frame = await codec.getNextFrame();
      try {
        return await frame.image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }
}
