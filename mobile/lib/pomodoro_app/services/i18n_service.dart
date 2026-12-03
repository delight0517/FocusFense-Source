/// Extensible multi-language i18n service.
///
/// Keeps all existing `t(ko, en)` call sites working with zero migration
/// friction while supporting any number of additional languages via JSON
/// translation catalogs (`assets/l10n/<code>.json`) and optional runtime
/// overrides in `%LOCALAPPDATA%\VintagePomodoro\l10n\<code>.json`.
///
/// To add a new language:
/// 1. Add the enum value to [AppLanguage] and its metadata in [AppLanguageX].
/// 2. Add `assets/l10n/<code>.json` mapping Korean (or English) source strings
///    to translated strings.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;

enum AppLanguage { ko, en, ja, zh, es }

extension AppLanguageX on AppLanguage {
  String get code => name;

  String get nativeLabel {
    switch (this) {
      case AppLanguage.ko:
        return '한국어';
      case AppLanguage.en:
        return 'English';
      case AppLanguage.ja:
        return '日本語';
      case AppLanguage.zh:
        return '中文';
      case AppLanguage.es:
        return 'Español';
    }
  }

  static AppLanguage fromCode(String? raw, {AppLanguage fallback = AppLanguage.ko}) {
    final String norm = (raw ?? '').trim().toLowerCase();
    for (final AppLanguage lang in AppLanguage.values) {
      if (norm == lang.code || norm.startsWith('${lang.code}-') || norm.startsWith('${lang.code}_')) {
        return lang;
      }
    }
    return fallback;
  }
}

class I18n {
  I18n._();

  static AppLanguage current = AppLanguage.ko;
  static final Map<String, Map<String, String>> _catalogs = <String, Map<String, String>>{};

  /// Registers or merges translations for [languageCode] in memory.
  static void registerTranslations(String languageCode, Map<String, String> entries) {
    final Map<String, String> target =
        _catalogs.putIfAbsent(languageCode.toLowerCase(), () => <String, String>{});
    target.addAll(entries);
  }

  /// Loads `assets/l10n/<code>.json` (and any user override file under
  /// `%LOCALAPPDATA%\VintagePomodoro\l10n\<code>.json`) once per language.
  static Future<void> ensureLoaded(String languageCode) async {
    final String code = languageCode.toLowerCase();
    if (code == 'ko' || code == 'en') return;
    if (_catalogs.containsKey(code)) return;

    final Map<String, String> merged = <String, String>{};
    try {
      final String raw = await rootBundle.loadString('assets/l10n/$code.json');
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((Object? k, Object? v) {
          if (k is String && v is String && v.isNotEmpty) {
            merged[k] = v;
          }
        });
      }
    } catch (_) {
      // Asset optional; falls back gracefully to English.
    }

    try {
      final String? lad = Platform.environment['LOCALAPPDATA'];
      if (lad != null && lad.isNotEmpty) {
        final File overrideFile = File('$lad\\VintagePomodoro\\l10n\\$code.json');
        if (await overrideFile.exists()) {
          final Object? decoded = jsonDecode(await overrideFile.readAsString());
          if (decoded is Map) {
            decoded.forEach((Object? k, Object? v) {
              if (k is String && v is String && v.isNotEmpty) {
                merged[k] = v;
              }
            });
          }
        }
      }
    } catch (_) {}

    _catalogs[code] = merged;
  }

  static String lookup(String ko, String en, {Map<String, String>? extra}) {
    if (current == AppLanguage.ko) return ko;
    if (current == AppLanguage.en) return en;

    final String code = current.code;
    final String? inline = extra?[code];
    if (inline != null && inline.isNotEmpty) return inline;

    final Map<String, String>? table = _catalogs[code];
    if (table != null) {
      final String? byKo = table[ko];
      if (byKo != null && byKo.isNotEmpty) return byKo;
      final String? byEn = table[en];
      if (byEn != null && byEn.isNotEmpty) return byEn;
    }
    return en;
  }
}

/// Returns the localized string for [I18n.current].
/// Supports all languages via [I18n.lookup] with automatic English fallback.
String t(String ko, String en, {Map<String, String>? extra}) =>
    I18n.lookup(ko, en, extra: extra);
