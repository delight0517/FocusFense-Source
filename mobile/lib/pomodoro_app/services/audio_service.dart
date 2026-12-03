import 'package:audioplayers/audioplayers.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_logger.dart';

/// Plays break background music. Three sources (picked in Settings):
/// - `local`: a user-chosen mp3/wav file, looped in-app via `audioplayers`.
/// - `youtube`: opens a YouTube playlist in the default browser with
///   autoplay+shuffle so break music varies instead of always the same
///   loop. Flutter Windows desktop has no first-party embeddable YouTube
///   player, so this intentionally hands off to the browser rather than
///   trying to embed a WebView — see BLUEPRINT.md implementation notes.
/// - `spotify`: opens the given Spotify playlist/URL similarly. Spotify's
///   web player requires a user gesture to actually start audio in most
///   browser contexts, so unlike YouTube this may just open to a paused
///   state — documented limitation, not a bug.
/// No-ops silently on any failure so a bad/missing source never blocks the
/// break flow.
class AudioService {
  AudioService._();
  static final AudioService instance = AudioService._();

  final AudioPlayer _player = AudioPlayer();

  Future<void> playBreakMusic({
    required String? filePath,
    required bool enabled,
    required double volume,
  }) async {
    if (!enabled || filePath == null || filePath.isEmpty) return;
    try {
      await _player.setReleaseMode(ReleaseMode.loop);
      await _player.setVolume(volume.clamp(0.0, 1.0));
      await _player.play(DeviceFileSource(filePath));
    } catch (e) {
      AppLogger.instance.warn('audio: failed to play break music "$filePath": $e');
    }
  }

  /// Extracts a YouTube playlist ID whether the user pasted a raw ID or a
  /// full playlist/watch URL (`...?list=PL...`).
  String? _extractYoutubePlaylistId(String input) {
    final String trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final RegExpMatch? m = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)').firstMatch(trimmed);
    if (m != null) return m.group(1);
    // No `list=` param found — assume the user pasted a bare playlist ID.
    return RegExp(r'^[a-zA-Z0-9_-]{10,}$').hasMatch(trimmed) ? trimmed : null;
  }

  Future<void> playYoutubePlaylistShuffled(String playlistInput) async {
    final String? id = _extractYoutubePlaylistId(playlistInput);
    if (id == null) {
      AppLogger.instance.warn('audio: could not parse YouTube playlist from "$playlistInput"');
      return;
    }
    final Uri uri = Uri.parse('https://www.youtube.com/embed/videoseries?list=$id&autoplay=1&shuffle=1');
    try {
      final bool ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) AppLogger.instance.warn('audio: launchUrl returned false for youtube playlist $id');
    } catch (e) {
      AppLogger.instance.warn('audio: failed to open YouTube playlist $id: $e');
    }
  }

  Future<void> playSpotifyPlaylist(String urlOrUri) async {
    final String trimmed = urlOrUri.trim();
    if (trimmed.isEmpty) return;
    final Uri? uri = Uri.tryParse(trimmed);
    if (uri == null) {
      AppLogger.instance.warn('audio: invalid Spotify URL "$trimmed"');
      return;
    }
    try {
      final bool ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) AppLogger.instance.warn('audio: launchUrl returned false for spotify $trimmed');
    } catch (e) {
      AppLogger.instance.warn('audio: failed to open Spotify playlist: $e');
    }
  }

  Future<void> stop() async {
    try {
      await _player.stop();
    } catch (_) {
      /* best-effort */
    }
    // Note: YouTube/Spotify playback happens in an external browser/app
    // window we don't control, so it cannot be programmatically stopped
    // from here — the user closes that tab/window themselves. Documented
    // limitation, called out in Settings copy.
  }

  Future<void> setVolume(double volume) async {
    try {
      await _player.setVolume(volume.clamp(0.0, 1.0));
    } catch (_) {}
  }
}
