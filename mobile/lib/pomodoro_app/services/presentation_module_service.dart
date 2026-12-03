import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Data-only presentation contract. It never executes downloaded Dart/code.
class PresentationPack {
  const PresentationPack({
    this.version = 'builtin',
    this.revision = 0,
    this.serifFont = 'Georgia',
    this.monoFont = 'Courier New',
    this.serifFontFile,
    this.monoFontFile,
    this.textScale = 1,
    this.density = 0,
    this.light = const {},
    this.dark = const {},
  });

  final String version;
  final int revision;
  final String serifFont;
  final String monoFont;
  final String? serifFontFile;
  final String? monoFontFile;
  final double textScale;
  final double density;
  final Map<String, String> light;
  final Map<String, String> dark;
  static const colorKeys = {
    'bg',
    'bg2',
    'paper',
    'ink',
    'inkSoft',
    'rule',
    'brass',
    'brass2',
    'breakRed',
    'breakRed2',
    'focusGreen',
  };

  factory PresentationPack.parse(String text) {
    final raw = jsonDecode(text);
    if (raw is! Map ||
        raw['schemaVersion'] != 1 ||
        raw['moduleId'] != 'presentation') {
      throw const FormatException('Unsupported presentation module contract');
    }
    const allowed = {
      'schemaVersion',
      'moduleId',
      'version',
      'revision',
      'serifFont',
      'monoFont',
      'serifFontFile',
      'monoFontFile',
      'textScale',
      'density',
      'light',
      'dark',
    };
    if (raw.keys.any((key) => !allowed.contains(key))) {
      throw const FormatException('Unknown presentation field');
    }
    final version = raw['version'];
    final revision = raw['revision'];
    if (version is! String ||
        !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(version) ||
        revision is! int ||
        revision < 1) {
      throw const FormatException(
        'A version and positive integer revision are required',
      );
    }
    String family(String key, String fallback) {
      final value = raw[key] ?? fallback;
      if (value is! String ||
          value.trim().isEmpty ||
          value.length > 100 ||
          value.contains(RegExp(r'[\x00-\x1f]'))) {
        throw FormatException('Invalid $key');
      }
      return value;
    }

    String? fontFile(String key) {
      final value = raw[key];
      if (value == null) return null;
      if (value is! String ||
          !RegExp(r'^fonts/[A-Za-z0-9._-]+\.(ttf|otf)$').hasMatch(value)) {
        throw FormatException(
          '$key must name a local fonts/*.ttf or *.otf file',
        );
      }
      return value;
    }

    double number(String key, double fallback, double min, double max) {
      final value = raw[key] ?? fallback;
      if (value is! num || !value.isFinite || value < min || value > max) {
        throw FormatException('Invalid $key');
      }
      return value.toDouble();
    }

    Map<String, String> colors(String key) {
      final value = raw[key] ?? <String, Object?>{};
      if (value is! Map || value.keys.any((k) => !colorKeys.contains(k))) {
        throw FormatException('Invalid $key color tokens');
      }
      final result = <String, String>{};
      for (final token in colorKeys) {
        if (!value.containsKey(token)) continue;
        final color = value[token];
        if (color is! String || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(color)) {
          throw FormatException('Invalid $key.$token color');
        }
        result[token] = color.toUpperCase();
      }
      return Map.unmodifiable(result);
    }

    return PresentationPack(
      version: version,
      revision: revision,
      serifFont: family('serifFont', 'Georgia'),
      monoFont: family('monoFont', 'Courier New'),
      serifFontFile: fontFile('serifFontFile'),
      monoFontFile: fontFile('monoFontFile'),
      textScale: number('textScale', 1, 0.8, 1.4),
      density: number('density', 0, -2, 2),
      light: colors('light'),
      dark: colors('dark'),
    );
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'moduleId': 'presentation',
    'version': version,
    'revision': revision,
    'serifFont': serifFont,
    'monoFont': monoFont,
    if (serifFontFile != null) 'serifFontFile': serifFontFile,
    if (monoFontFile != null) 'monoFontFile': monoFontFile,
    'textScale': textScale,
    'density': density,
    'light': light,
    'dark': dark,
  };
  String get fingerprint =>
      sha256.convert(utf8.encode(jsonEncode(toJson()))).toString();
}

/// Owns one trusted local presentation module, independently of timer state.
/// A failed candidate leaves the active pack and its version intact.
class PresentationModuleService extends ChangeNotifier {
  PresentationModuleService({Directory? directory}) : _directory = directory;
  static final instance = PresentationModuleService();
  static const maxManifestBytes = 64 * 1024;
  static const maxFontBytes = 5 * 1024 * 1024;
  Directory? _directory;
  StreamSubscription<FileSystemEvent>? _watcher;
  Timer? _debounce;
  Future<void>? _initializing;
  Future<void> _queue = Future.value();
  bool _disposed = false;
  PresentationPack _pack = const PresentationPack();
  String? _error;
  String? _appliedAt;
  String? _serifAlias;
  String? _monoAlias;

  PresentationPack get pack => _pack;
  String get serifFont => _serifAlias ?? _pack.serifFont;
  String get monoFont => _monoAlias ?? _pack.monoFont;
  Map<String, Object?> get status => {
    'moduleId': 'presentation',
    'contractVersion': 1,
    'version': _pack.version,
    'revision': _pack.revision,
    'fingerprint': _pack.fingerprint,
    'appliedAt': _appliedAt,
    'watching': _watcher != null,
    'lastError': _error,
    'manifestPath': _directory == null
        ? null
        : p.join(_directory!.path, 'presentation.json'),
    'reloadKind': 'data-only',
  };

  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    try {
      _directory ??= Directory(
        p.join(
          (await getApplicationSupportDirectory()).path,
          'modules',
          'presentation',
        ),
      );
      await _directory!.create(recursive: true);
      if (_disposed) return;
      // The persisted revision is the baseline across process updates too;
      // restarting must not permit an older/conflicting candidate to win.
      for (final name in [
        'last-good.json',
        'last-good-1.json',
        'last-good-2.json',
      ]) {
        try {
          await _activate(await _readPack(name), persist: false);
          break;
        } catch (_) {}
      }
      final manifest = File(p.join(_directory!.path, 'presentation.json'));
      if (!await manifest.exists()) {
        await manifest.writeAsString(
          jsonEncode(
            (_pack.revision > 0
                    ? _pack
                    : const PresentationPack(version: 'builtin-1', revision: 1))
                .toJson(),
          ),
          flush: true,
        );
      }
      await reload();
      if (_disposed) return;
      _watcher = _directory!
          .watch(recursive: true)
          .listen(
            (event) {
              if (p.basename(event.path).startsWith('last-good')) return;
              _debounce?.cancel();
              _debounce = Timer(
                const Duration(milliseconds: 250),
                () => unawaited(reload()),
              );
            },
            onError: (Object error) {
              _error = 'watch_failed: $error';
              if (!_disposed) notifyListeners();
            },
          );
      notifyListeners();
    } catch (error) {
      _error = 'init_failed: $error';
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> reload() {
    if (_disposed || _directory == null) return Future.value();
    return _queue = _queue.then((_) => _reload());
  }

  Future<PresentationPack> _readPack(String name) async {
    final file = File(p.join(_directory!.path, name));
    final root = await _directory!.resolveSymbolicLinks();
    if (!p.isWithin(root, await file.resolveSymbolicLinks())) {
      throw const FormatException('Manifest is outside module directory');
    }
    return PresentationPack.parse(
      utf8.decode(await _readBounded(file, maxManifestBytes)),
    );
  }

  Future<Uint8List> _readBounded(File file, int limit) async {
    final data = BytesBuilder(copy: false);
    await for (final chunk in file.openRead()) {
      if (data.length + chunk.length > limit) {
        throw FormatException(
          limit == maxManifestBytes
              ? 'Presentation manifest exceeds 64 KiB'
              : 'Font exceeds 5 MiB',
        );
      }
      data.add(chunk);
    }
    return data.takeBytes();
  }

  Future<String?> _loadFont(String? relative, String slot) async {
    if (relative == null) return null;
    final root = await _directory!.resolveSymbolicLinks();
    final file = File(p.join(root, relative));
    final resolved = await file.resolveSymbolicLinks();
    if (!p.isWithin(root, resolved)) {
      throw const FormatException('Font is outside module directory');
    }
    final bytes = await _readBounded(file, maxFontBytes);
    final signature = sha256.convert(bytes).toString();
    final alias = 'presentation_${slot}_$signature';
    final loader = FontLoader(alias)
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
    return alias;
  }

  Future<void> _activate(
    PresentationPack candidate, {
    bool persist = true,
  }) async {
    if (candidate.revision < _pack.revision ||
        (candidate.revision == _pack.revision &&
            candidate.fingerprint != _pack.fingerprint)) {
      throw const FormatException(
        'Revision must increase when presentation content changes',
      );
    }
    if (candidate.fingerprint == _pack.fingerprint) {
      _error = null;
      if (!_disposed) notifyListeners();
      return;
    }
    final serif = await _loadFont(candidate.serifFontFile, 'serif');
    final mono = await _loadFont(candidate.monoFontFile, 'mono');
    if (_disposed) return;
    if (persist) {
      // Save before publishing. A failure leaves the active module unchanged.
      final good = File(p.join(_directory!.path, 'last-good.json'));
      if (await good.exists()) {
        final older = File(p.join(_directory!.path, 'last-good-1.json'));
        if (await older.exists()) {
          await older.copy(p.join(_directory!.path, 'last-good-2.json'));
        }
        await good.copy(older.path);
      }
      await good.writeAsString(jsonEncode(candidate.toJson()), flush: true);
    }
    if (_disposed) return;
    _pack = candidate;
    _serifAlias = serif;
    _monoAlias = mono;
    _appliedAt = DateTime.now().toIso8601String();
    _error = null;
    notifyListeners();
  }

  Future<void> _reload() async {
    if (_disposed) return;
    try {
      await _activate(await _readPack('presentation.json'));
    } catch (error) {
      final rejected = 'candidate_rejected: $error';
      // On restart recover the last verified pack; during live reload retain
      // the existing in-memory pack so the widget tree never loses its state.
      if (_pack.revision == 0) {
        for (final name in [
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
      _error = rejected;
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
