import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'window_behavior_policy.dart';

/// Versioned data pack for allowlisted window behavior policy inputs.
///
/// The manifest is never executable. The host owns all code and interprets
/// only [WindowBehaviorPolicy]'s validated values.
class WindowBehaviorPolicyPack {
  const WindowBehaviorPolicyPack({
    required this.version,
    required this.revision,
    required this.policy,
  });

  static const int schemaVersion = 1;
  static const String moduleId = 'window-behavior';

  final String version;
  final int revision;
  final WindowBehaviorPolicy policy;

  factory WindowBehaviorPolicyPack.parse(String text) {
    final Object? decoded = jsonDecode(text);
    if (decoded is! Map ||
        decoded['schemaVersion'] != schemaVersion ||
        decoded['moduleId'] != moduleId) {
      throw const FormatException(
        'Unsupported window behavior module contract',
      );
    }
    const Set<String> allowed = <String>{
      'schemaVersion',
      'moduleId',
      'version',
      'revision',
      'blurReturnDelaySeconds',
      'preserveAiChatOnBlur',
    };
    if (decoded.keys.any(
      (Object? key) => key is! String || !allowed.contains(key),
    )) {
      throw const FormatException('Unknown window behavior module field');
    }
    final Object? rawVersion = decoded['version'];
    final Object? rawRevision = decoded['revision'];
    if (rawVersion is! String ||
        !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(rawVersion) ||
        rawRevision is! int ||
        rawRevision < 1) {
      throw const FormatException(
        'A version and positive integer revision are required',
      );
    }
    return WindowBehaviorPolicyPack(
      version: rawVersion,
      revision: rawRevision,
      policy: WindowBehaviorPolicy.fromJson(<String, Object?>{
        'blurReturnDelaySeconds': decoded['blurReturnDelaySeconds'],
        'preserveAiChatOnBlur': decoded['preserveAiChatOnBlur'],
      }),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'moduleId': moduleId,
    'version': version,
    'revision': revision,
    ...policy.toJson(),
  };

  String get fingerprint =>
      sha256.convert(utf8.encode(jsonEncode(toJson()))).toString();
}

/// Hot-swappable, data-only policy module with bounded parsing and rollback.
class WindowBehaviorPolicyModule extends ChangeNotifier {
  WindowBehaviorPolicyModule({Directory? directory}) : _directory = directory;

  static final WindowBehaviorPolicyModule instance =
      WindowBehaviorPolicyModule();
  static const int maxManifestBytes = 16 * 1024;
  static const Duration fileEventDebounce = Duration(milliseconds: 250);

  Directory? _directory;
  StreamSubscription<FileSystemEvent>? _watcher;
  Timer? _debounce;
  Future<void>? _initializing;
  Future<void> _queue = Future<void>.value();
  bool _disposed = false;
  Future<void> Function()? _beforeApply;
  WindowBehaviorPolicyPack? _active;
  String? _lastError;
  String? _appliedAt;
  String? _pendingVersion;

  /// Optional app-wide guard used to defer a candidate while stateful work runs.
  set beforeApply(Future<void> Function()? value) => _beforeApply = value;

  WindowBehaviorPolicy get policy =>
      _active?.policy ?? const WindowBehaviorPolicy();
  int get revision => _active?.revision ?? 0;
  String get fingerprint => _active?.fingerprint ?? '';

  Map<String, Object?> get status => <String, Object?>{
    'moduleId': WindowBehaviorPolicyPack.moduleId,
    'contractVersion': WindowBehaviorPolicyPack.schemaVersion,
    'version': _active?.version ?? 'uninitialized',
    'revision': revision,
    'fingerprint': fingerprint,
    'windowBehavior': policy.toJson(),
    'appliedAt': _appliedAt,
    'watching': _watcher != null,
    'lastError': _lastError,
    'pendingVersion': _pendingVersion,
    'manifestPath': _directory == null
        ? null
        : p.join(_directory!.path, 'window-behavior.json'),
    'reloadKind': 'data-only-policy',
  };

  Map<String, Object?> snapshotState() => <String, Object?>{
    'contractVersion': WindowBehaviorPolicyPack.schemaVersion,
    'pack': _active?.toJson(),
    'fingerprint': fingerprint,
  };

  Future<void> restoreState(Object? raw) async {
    if (raw is! Map ||
        raw['contractVersion'] != WindowBehaviorPolicyPack.schemaVersion) {
      throw const FormatException('Unsupported window behavior state snapshot');
    }
    final Object? rawPack = raw['pack'];
    if (rawPack is! Map) {
      throw const FormatException('Window behavior state pack is missing');
    }
    final WindowBehaviorPolicyPack candidate = WindowBehaviorPolicyPack.parse(
      jsonEncode(rawPack),
    );
    if (raw['fingerprint'] != candidate.fingerprint) {
      throw const FormatException('Window behavior state fingerprint mismatch');
    }
    await _activate(candidate, persist: false);
  }

  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    try {
      _directory ??= Directory(
        p.join(
          (await getApplicationSupportDirectory()).path,
          'modules',
          'window-behavior',
        ),
      );
      await _directory!.create(recursive: true);
      if (_disposed) return;

      for (final String name in <String>[
        'last-good.json',
        'last-good-1.json',
        'last-good-2.json',
      ]) {
        try {
          await _activate(await _readPack(name), persist: false);
          break;
        } catch (_) {}
      }

      final File manifest = File(
        p.join(_directory!.path, 'window-behavior.json'),
      );
      if (!await manifest.exists()) {
        final WindowBehaviorPolicyPack initial =
            _active ??
            const WindowBehaviorPolicyPack(
              version: 'builtin-1',
              revision: 1,
              policy: WindowBehaviorPolicy(),
            );
        await manifest.writeAsString(jsonEncode(initial.toJson()), flush: true);
      }
      await reload();
      if (_disposed) return;

      _watcher = _directory!
          .watch(recursive: false)
          .listen(
            (FileSystemEvent event) {
              if (p.basename(event.path).startsWith('last-good')) return;
              if (p.basename(event.path) != 'window-behavior.json') return;
              _debounce?.cancel();
              _debounce = Timer(fileEventDebounce, () => unawaited(reload()));
            },
            onError: (Object error) {
              _lastError = 'watch_failed: $error';
              if (!_disposed) notifyListeners();
            },
          );
      if (!_disposed) notifyListeners();
    } catch (error) {
      _lastError = 'init_failed: $error';
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> reload() {
    if (_disposed || _directory == null) return Future<void>.value();
    return _queue = _queue.then((_) => _reload());
  }

  Future<WindowBehaviorPolicyPack> _readPack(String name) async {
    final Directory rootDirectory = _directory!;
    final String root = await rootDirectory.resolveSymbolicLinks();
    final File file = File(p.join(root, name));
    final String resolved = await file.resolveSymbolicLinks();
    if (!p.isWithin(root, resolved) ||
        await FileSystemEntity.isLink(file.path)) {
      throw const FormatException(
        'Window behavior manifest is outside its module directory',
      );
    }
    final List<int> bytes = await file.readAsBytes();
    if (bytes.length > maxManifestBytes) {
      throw const FormatException('Window behavior manifest exceeds 16 KiB');
    }
    return WindowBehaviorPolicyPack.parse(utf8.decode(bytes));
  }

  Future<void> _activate(
    WindowBehaviorPolicyPack candidate, {
    bool persist = true,
    bool checkBeforeApply = false,
  }) async {
    final WindowBehaviorPolicyPack? active = _active;
    if (active != null &&
        (candidate.revision < active.revision ||
            (candidate.revision == active.revision &&
                candidate.fingerprint != active.fingerprint))) {
      throw const FormatException(
        'Revision must increase when window behavior policy changes',
      );
    }
    if (active?.fingerprint == candidate.fingerprint) {
      _lastError = null;
      if (!_disposed) notifyListeners();
      return;
    }
    if (_disposed) return;

    if (persist && checkBeforeApply && _beforeApply != null) {
      try {
        await _beforeApply!();
      } catch (error) {
        _pendingVersion = candidate.version;
        _lastError = 'candidate_deferred: $error';
        if (!_disposed) notifyListeners();
        return;
      }
    }
    if (_disposed) return;
    if (persist) {
      final Directory root = _directory!;
      final File good = File(p.join(root.path, 'last-good.json'));
      if (await good.exists()) {
        final File older = File(p.join(root.path, 'last-good-1.json'));
        final File oldest = File(p.join(root.path, 'last-good-2.json'));
        if (await older.exists()) await older.copy(oldest.path);
        await good.copy(older.path);
      }
      await good.writeAsString(jsonEncode(candidate.toJson()), flush: true);
    }
    if (_disposed) return;
    _active = candidate;
    _lastError = null;
    _pendingVersion = null;
    _appliedAt = DateTime.now().toIso8601String();
    notifyListeners();
  }

  Future<void> _reload() async {
    if (_disposed) return;
    try {
      await _activate(
        await _readPack('window-behavior.json'),
        checkBeforeApply: true,
      );
    } catch (error) {
      if (_active == null) {
        for (final String name in <String>[
          'last-good.json',
          'last-good-1.json',
          'last-good-2.json',
        ]) {
          try {
            await _activate(await _readPack(name), persist: false);
            break;
          } catch (_) {}
        }
      }
      _lastError = 'candidate_rejected: $error';
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    unawaited(_watcher?.cancel());
    _watcher = null;
    super.dispose();
  }
}
