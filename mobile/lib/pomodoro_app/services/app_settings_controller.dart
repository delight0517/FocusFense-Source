import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'i18n_service.dart';
import 'settings_service.dart';

/// App-wide reactive settings that the shell (MaterialApp themeMode, etc.)
/// needs to rebuild on. Session-scoped/db-backed settings that only a
/// single screen cares about (e.g. widget opacity) are read directly from
/// [SettingsService] by that screen instead of being duplicated here.
class AppSettingsState {
  const AppSettingsState({this.themeMode = ThemeMode.system, this.language = AppLanguage.ko});
  final ThemeMode themeMode;
  final AppLanguage language;

  AppSettingsState copyWith({ThemeMode? themeMode, AppLanguage? language}) => AppSettingsState(
    themeMode: themeMode ?? this.themeMode,
    language: language ?? this.language,
  );
}

class AppSettingsController extends StateNotifier<AppSettingsState> {
  AppSettingsController() : super(const AppSettingsState()) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    final String? mode = await _settings.getString(SettingsService.kThemeMode);
    final String? lang = await _settings.getString(SettingsService.kAppLanguage);
    final AppLanguage resolvedLang = lang == null || lang.isEmpty
        ? _osDefaultLanguage() // fresh install: follow OS locale once
        : _parseLang(lang);
    await I18n.ensureLoaded(resolvedLang.code);
    I18n.current = resolvedLang;
    state = state.copyWith(themeMode: _parse(mode), language: resolvedLang);
  }

  AppLanguage _osDefaultLanguage() {
    final String osLocale = PlatformDispatcher.instance.locale.languageCode.toLowerCase();
    return AppLanguageX.fromCode(osLocale, fallback: AppLanguage.en);
  }

  ThemeMode _parse(String? v) {
    switch (v) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  AppLanguage _parseLang(String v) => AppLanguageX.fromCode(v, fallback: AppLanguage.ko);

  Future<void> setThemeMode(ThemeMode mode) async {
    state = state.copyWith(themeMode: mode);
    final String v = mode == ThemeMode.light ? 'light' : (mode == ThemeMode.dark ? 'dark' : 'system');
    await _settings.setString(SettingsService.kThemeMode, v);
  }

  Future<void> setLanguage(AppLanguage lang) async {
    await I18n.ensureLoaded(lang.code);
    I18n.current = lang;
    state = state.copyWith(language: lang);
    await _settings.setString(SettingsService.kAppLanguage, lang.code);
  }
}

final StateNotifierProvider<AppSettingsController, AppSettingsState> appSettingsProvider =
    StateNotifierProvider<AppSettingsController, AppSettingsState>((Ref ref) => AppSettingsController());

/// Convenience narrow watch — screens that only care about language (not
/// theme) can `ref.watch(appLanguageProvider)` to rebuild on language change
/// without also rebuilding on theme change.
final Provider<AppLanguage> appLanguageProvider =
    Provider<AppLanguage>((Ref ref) => ref.watch(appSettingsProvider).language);
