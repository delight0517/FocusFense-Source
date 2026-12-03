import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'module_update_guard.dart';

/// Data-only organ. It never owns timer state, credentials, or activity clocks.
class GameRestPolicyModule {
  GameRestPolicyModule({File? source, bool Function()? blocked})
    : source = source ?? File(canonicalPath),
      _blocked = blocked ?? (() => ModuleUpdateGuard.instance.hasBlockingWork);
  static final instance = GameRestPolicyModule();
  static const canonicalPath =
      r'C:\Users\delig\Documents\Codex\2026-11-01\new-chat-5\work\ff-full-delta-candidate\runtime_modules\game_rest\current.json';
  final File source;
  final bool Function() _blocked;
  GameRestPolicy profile = const GameRestPolicy();
  String? hash, lastError, _candidateHash;
  Timer? _timer;
  int generation = 0, _epoch = 0, _controlEpoch = 0;
  Future<void> _controlPending = Future<void>.value();
  bool _reading = false;
  Map<String, Object?> get status => {
    'moduleId': 'game-rest-policy',
    'contractVersion': 1,
    'version': profile.version,
    'revision': profile.revision,
    'sourceHash': hash ?? 'builtin',
    'generation': generation,
    'watching': _timer != null,
    'lastError': lastError,
    'reloadKind': 'validated-data-policy',
  };
  void init() {
    if (_timer != null) return;
    ++_epoch;
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(poll()),
    );
    unawaited(poll());
  }

  void _stopPolling() {
    ++_epoch;
    _candidateHash = null;
    _timer?.cancel();
    _timer = null;
  }

  void stop() {
    ++_controlEpoch;
    _stopPolling();
  }

  Future<void> restoreWatching(Future<bool> Function() read) async {
    final epoch = ++_controlEpoch;
    final enabled = await read();
    if (epoch == _controlEpoch && enabled) init();
  }

  Future<void> configureWatching(
    bool enabled,
    Future<void> Function(bool) persist,
  ) async {
    final epoch = ++_controlEpoch;
    if (!enabled) _stopPolling();
    final next = _controlPending.then((_) async {
      if (epoch != _controlEpoch) return;
      await persist(enabled);
      if (epoch != _controlEpoch) return;
      if (enabled) init();
    });
    _controlPending = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        lastError = error.toString();
      },
    );
    await next;
    if (!enabled) {
      while (_reading) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }
  }

  Future<void> dispose() async {
    stop();
    while (_reading) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  @visibleForTesting
  Future<void> poll() async {
    if (_reading || _timer == null || _blocked()) return;
    final epoch = _epoch;
    _reading = true;
    try {
      // Reject symlink/junction routes and oversized or non-regular candidates.
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
              FileSystemEntityType.file ||
          p.normalize(await source.resolveSymbolicLinks()).toLowerCase() !=
              p.normalize(source.absolute.path).toLowerCase() ||
          await source.length() > 4096) {
        throw const FormatException(
          'Unsafe or missing game-rest policy source',
        );
      }
      final bytes = await source.readAsBytes();
      if (bytes.length > 4096) {
        throw const FormatException('Oversized game-rest policy');
      }
      final digest = sha256.convert(bytes).toString();
      if (digest == hash) return;
      if (_candidateHash != digest) {
        _candidateHash = digest;
        return;
      }
      final candidate = GameRestPolicy.decode(jsonDecode(utf8.decode(bytes)));
      if (hash != null && candidate.revision <= profile.revision) {
        throw const FormatException('Stale game-rest policy revision');
      }
      if (epoch != _epoch || _timer == null || _blocked()) return;
      profile = candidate;
      hash = digest;
      generation++;
      lastError = null;
      _candidateHash = null;
    } catch (error) {
      if (epoch == _epoch && _timer != null) lastError = error.toString();
    } finally {
      _reading = false;
    }
  }
}

class GameRestPolicy {
  const GameRestPolicy({
    this.version = '1.0.0',
    this.revision = 1,
    this.maxObservationAgeSeconds = 15,
  });
  final String version;
  final int revision, maxObservationAgeSeconds;
  static GameRestPolicy decode(Object? raw) {
    if (raw is! Map ||
        raw['moduleId'] != 'game-rest-policy' ||
        raw['contractVersion'] != 1 ||
        raw['automaticLimitedGameRest'] != true ||
        raw.keys.any(
          (k) => !{
            'moduleId',
            'contractVersion',
            'version',
            'revision',
            'automaticLimitedGameRest',
            'maxObservationAgeSeconds',
          }.contains(k),
        ) ||
        raw['version'] is! String ||
        !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(raw['version'] as String) ||
        raw['revision'] is! int ||
        (raw['revision'] as int) < 1 ||
        raw['maxObservationAgeSeconds'] is! int ||
        (raw['maxObservationAgeSeconds'] as int) < 5 ||
        (raw['maxObservationAgeSeconds'] as int) > 15) {
      throw const FormatException('Unsupported game-rest policy contract');
    }
    return GameRestPolicy(
      version: raw['version'] as String,
      revision: raw['revision'] as int,
      maxObservationAgeSeconds: raw['maxObservationAgeSeconds'] as int,
    );
  }
}
