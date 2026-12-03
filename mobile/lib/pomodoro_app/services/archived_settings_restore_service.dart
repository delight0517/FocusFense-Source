import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'settings_service.dart';
import 'session_repository.dart';

/// Reads timer preferences from Vintage Pomodoro's own uninstall archives.
/// The archive is never modified; only the four allowlisted preferences are
/// surfaced to the caller.
class ArchivedSettingsRestoreService {
  ArchivedSettingsRestoreService._();
  static final ArchivedSettingsRestoreService instance =
      ArchivedSettingsRestoreService._();

  static const List<String> _allowedKeys = <String>[
    SettingsService.kFocusDurationSec,
    SettingsService.kBreakDurationSec,
    SettingsService.kBreakLockComputerEnabled,
    SettingsService.kBreakPauseEnabled,
  ];

  Future<ArchivedTimerSettings?> findLatest() async {
    if (!Platform.isWindows) return null;
    final String? localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.isEmpty) return null;
    if (await FileSystemEntity.type(localAppData, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    final Directory root = Directory(
      '$localAppData${Platform.pathSeparator}VintagePomodoroUninstall'
      '${Platform.pathSeparator}backups',
    );
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }

    final List<File> databases = await _findArchivedDatabases(root);
    final List<ArchivedTimerSettings> candidates = <ArchivedTimerSettings>[];
    for (final File file in databases) {
      final ArchivedTimerSettings? settings = await _readCandidate(file);
      if (settings != null) candidates.add(settings);
    }
    if (candidates.isEmpty) return null;
    candidates.sort((ArchivedTimerSettings a, ArchivedTimerSettings b) {
      final int completeness = b.values.length.compareTo(a.values.length);
      return completeness != 0
          ? completeness
          : b.archivedAt.compareTo(a.archivedAt);
    });
    return candidates.first;
  }

  Future<List<File>> _findArchivedDatabases(Directory root) async {
    final List<File> found = <File>[];
    final List<Directory> pending = <Directory>[root];
    while (pending.isNotEmpty) {
      final Directory current = pending.removeLast();
      try {
        await for (final FileSystemEntity entity in current.list(
          followLinks: false,
        )) {
          final FileSystemEntityType type = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (type == FileSystemEntityType.directory) {
            pending.add(Directory(entity.path));
          } else if (type == FileSystemEntityType.file &&
              entity.uri.pathSegments.last.toLowerCase() ==
                  'vintage_pomodoro.db') {
            found.add(File(entity.path));
          }
        }
      } on FileSystemException {
        // Skip an inaccessible partial root without following links.
      }
    }
    return found;
  }

  Future<ArchivedTimerSettings?> _readCandidate(File file) async {
    Database? db;
    try {
      db = await databaseFactoryFfi.openDatabase(
        file.path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      final List<Map<String, Object?>> rows = await db.query(
        'settings',
        columns: <String>['key', 'value'],
        where: 'key IN (?, ?, ?, ?)',
        whereArgs: _allowedKeys,
      );
      final Map<String, String> raw = <String, String>{
        for (final Map<String, Object?> row in rows)
          if (row['key'] is String && row['value'] is String)
            row['key']! as String: row['value']! as String,
      };
      final Map<String, Object> values = <String, Object>{};
      final int? focus = int.tryParse(
        raw[SettingsService.kFocusDurationSec] ?? '',
      );
      final int? rest = int.tryParse(
        raw[SettingsService.kBreakDurationSec] ?? '',
      );
      if (focus != null && focus >= 5 * 60 && focus <= 180 * 60) {
        values[SettingsService.kFocusDurationSec] = focus;
      }
      if (rest != null && rest >= 60 && rest <= 60 * 60) {
        values[SettingsService.kBreakDurationSec] = rest;
      }
      for (final String key in <String>[
        SettingsService.kBreakLockComputerEnabled,
        SettingsService.kBreakPauseEnabled,
      ]) {
        final String? value = raw[key];
        if (value == '0' ||
            value == '1' ||
            value == 'true' ||
            value == 'false') {
          values[key] = value == '1' || value == 'true';
        }
      }
      if (!values.containsKey(SettingsService.kFocusDurationSec) ||
          !values.containsKey(SettingsService.kBreakDurationSec)) {
        return null;
      }
      return ArchivedTimerSettings(
        archivePath: file.path,
        archivedAt: await file.lastModified(),
        values: values,
      );
    } on Object {
      // A partial or unrelated archive is not eligible for recovery.
      return null;
    } finally {
      try {
        await db?.close();
      } on Object {
        // The read-only result is discarded if SQLite cannot close cleanly.
      }
    }
  }

  /// Imports only absent keys. A local value written after the preview always
  /// wins, even if the user confirms an older archive afterwards.
  Future<Map<String, Object>> restoreMissing(
    ArchivedTimerSettings candidate,
  ) async {
    final SettingsService settings = SettingsService.instance;
    final SessionRepository repository = SessionRepository.instance;
    final Map<String, Object> restored = <String, Object>{};
    for (final MapEntry<String, Object> entry in candidate.values.entries) {
      if (await repository.getSetting(entry.key) != null) continue;
      final Object value = entry.value;
      if (value is int) {
        await settings.setInt(entry.key, value);
      } else if (value is bool) {
        await settings.setBool(entry.key, value);
      }
      restored[entry.key] = value;
    }
    return restored;
  }
}

class ArchivedTimerSettings {
  const ArchivedTimerSettings({
    required this.archivePath,
    required this.archivedAt,
    required this.values,
  });

  final String archivePath;
  final DateTime archivedAt;
  final Map<String, Object> values;
}
