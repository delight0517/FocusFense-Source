import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';
import 'module_update_guard.dart';

/// The installer publishes an immutable version directory and its file hashes.
/// The application voluntarily exits; the helper only waits, never kills it.
class InstalledUpdateService {
  InstalledUpdateService({
    String? installRoot,
    String? currentExe,
    Future<void> Function(File, String)? replaceJournal,
  }) : root =
           installRoot ??
           p.join(
             Platform.environment['LOCALAPPDATA'] ?? '',
             'Programs',
             'VintagePomodoro',
           ),
       currentExe = currentExe ?? Platform.resolvedExecutable,
       _replaceJournal = replaceJournal;
  final String root;
  final String currentExe;
  final Future<void> Function(File, String)? _replaceJournal;
  File get manifest => File(p.join(root, 'update-ready.json'));
  File get journal => File(p.join(root, 'update-status.json'));
  bool _applying = false;

  static List<int>? version(String text) {
    final match = RegExp(
      r'^(\d+)\.(\d+)\.(\d+)\+(\d+)(?:-|$)',
    ).firstMatch(text);
    return match == null
        ? null
        : [for (var i = 1; i <= 4; i++) int.parse(match.group(i)!)];
  }

  static bool newer(String next, String current) {
    final a = version(next), b = version(current);
    if (a == null || b == null) return false;
    for (var i = 0; i < 4; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  Future<Map<String, dynamic>?> candidate({
    bool verifyFiles = false,
    bool allowCurrent = false,
  }) async {
    if (!await manifest.exists()) return null;
    if ((await manifest.length()) > 2000000)
      throw const FormatException('Update manifest too large');
    final value = Map<String, dynamic>.from(
      jsonDecode((await manifest.readAsString()).replaceFirst('\ufeff', ''))
          as Map,
    );
    if (value['schemaVersion'] != 1 ||
        value['files'] is! List ||
        (value['files'] as List).isEmpty ||
        (value['files'] as List).length > 5000) {
      throw const FormatException('Invalid update manifest');
    }
    final build = '${value['buildId']}';
    if (!RegExp(r'^\d+\.\d+\.\d+\+\d+-[a-f0-9]{12}$').hasMatch(build))
      throw const FormatException('Invalid update build');
    final versions = await Directory(
      p.join(root, 'versions'),
    ).resolveSymbolicLinks();
    final folder = await Directory(
      p.join(versions, build),
    ).resolveSymbolicLinks();
    if (!p.isWithin(versions, folder) || p.dirname(folder) != versions)
      throw const FormatException('Update outside version store');
    final target = await File(
      p.join(folder, 'vintage_pomodoro.exe'),
    ).resolveSymbolicLinks();
    if (!p.isWithin(folder, target))
      throw const FormatException('Invalid update executable');
    final current = p.basename(p.dirname(currentExe));
    if (!allowCurrent &&
        (!newer(build, current) || p.equals(target, currentExe)))
      return null;
    value['target'] = target;
    if (verifyFiles) {
      final expected = <String>{};
      for (final raw in value['files'] as List) {
        if (raw is! Map) throw const FormatException('Invalid file entry');
        final name = '${raw['path']}'.replaceAll('\\', '/');
        if (name.isEmpty ||
            p.posix.isAbsolute(name) ||
            name.contains(':') ||
            name.split('/').any((s) => s == '..' || s == '.' || s.isEmpty) ||
            !expected.add(name.toLowerCase())) {
          throw const FormatException('Unsafe or duplicate update path');
        }
        final file = File(p.joinAll([folder, ...name.split('/')]));
        final resolved = await file.resolveSymbolicLinks();
        if (!p.isWithin(folder, resolved) ||
            await FileSystemEntity.isLink(file.path) ||
            '${raw['sha256']}'.toLowerCase() !=
                (await sha256.bind(file.openRead()).first).toString()) {
          throw FormatException('Update hash mismatch: $name');
        }
      }
      final actual = <String>{};
      await for (final entry in Directory(
        folder,
      ).list(recursive: true, followLinks: false)) {
        if (entry is Link)
          throw const FormatException('Update links are not permitted');
        if (entry is File)
          actual.add(
            p
                .relative(entry.path, from: folder)
                .replaceAll('\\', '/')
                .toLowerCase(),
          );
      }
      if (expected.length != actual.length || !expected.containsAll(actual))
        throw const FormatException('Incomplete update inventory');
    }
    return value;
  }

  Future<void> writeStatus(Map<String, dynamic> value) async {
    final tmp = File('${journal.path}.$pid.tmp');
    await tmp.writeAsString(jsonEncode(value), flush: true);
    // Windows can briefly deny replacement while the helper reads readiness.
    // Keep the old valid JSON intact and retry only transient access/sharing
    // failures. Never delete the journal or weaken its access controls.
    for (var attempt = 0; ; attempt++) {
      try {
        if (_replaceJournal != null) {
          await _replaceJournal(tmp, journal.path);
        } else {
          await tmp.rename(journal.path);
        }
        return;
      } on FileSystemException catch (error) {
        final transient = [5, 32, 33].contains(error.osError?.errorCode);
        if (!transient || attempt >= 29) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  Future<bool> apply({
    required Future<Map<String, Object?>> Function() capture,
    required Future<void> Function() exitApplication,
    bool Function()? canExit,
  }) async {
    if (_applying) return false;
    _applying = true;
    try {
      final next = await candidate(verifyFiles: true);
      if (next == null) return false;
      if (ModuleUpdateGuard.instance.hasActiveEdits) return false;
      if (canExit != null && !canExit()) return false;
      final before = await capture(); // throws on a failed session flush
      if (canExit != null && !canExit()) return false;
      final nonce = List.generate(
        24,
        (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await writeStatus({
        'schemaVersion': 1,
        'state': 'prepared',
        'nonce': nonce,
        'buildId': next['buildId'],
        'parentPid': pid,
        'previousExe': currentExe,
        'before': before,
        'requestedAt': DateTime.now().toUtc().toIso8601String(),
      });
      await Process.start(
        next['target'] as String,
        ['--update-wait=$nonce'],
        workingDirectory: p.dirname(next['target'] as String),
        mode: ProcessStartMode.detached,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (!await journal.exists()) continue;
        final state = jsonDecode(await journal.readAsString()) as Map;
        if (state['nonce'] == nonce && state['state'] == 'waitingForExit') {
          if (canExit != null && !canExit()) {
            await writeStatus({
              ...state,
              'state': 'cancelled',
              'cancelReason': 'active-lock-or-session',
            });
            return false;
          }
          if (ModuleUpdateGuard.instance.hasActiveEdits) {
            throw StateError(
              'Process update deferred: a modal editor opened during preparation',
            );
          }
          // Refresh the persisted timer/lock snapshot at the last moment.
          // A session may have advanced while the helper was preparing; the
          // new process must restore the state that existed at exit, not the
          // earlier state captured before the helper launched.
          final latest = await capture();
          if (canExit != null && !canExit()) {
            await writeStatus({
              ...state,
              'state': 'cancelled',
              'cancelReason': 'handoff-state-changed',
            });
            return false;
          }
          final waiting = Map<String, dynamic>.from(
            jsonDecode(await journal.readAsString()) as Map,
          );
          if (waiting['nonce'] != nonce ||
              waiting['state'] != 'waitingForExit') {
            throw StateError('Update handoff changed before final snapshot');
          }
          await writeStatus({
            ...waiting,
            'before': latest,
            'snapshotCapturedAt': DateTime.now().toUtc().toIso8601String(),
          });
          try {
            await exitApplication();
          } catch (_) {
            if (canExit != null && !canExit()) {
              await writeStatus({
                ...state,
                'state': 'cancelled',
                'cancelReason': 'active-lock-or-session',
              });
              return false;
            }
            rethrow;
          }
          return true;
        }
      }
      throw StateError(
        'Update helper did not become ready; current app kept running',
      );
    } finally {
      _applying = false;
    }
  }

  /// Runs in the new bundle before Flutter/single-instance initialization.
  /// Only a journal created by the old app can authorize this helper.
  static Future<bool> runHelper(List<String> args) async {
    final request = args
        .where((s) => s.startsWith('--update-wait='))
        .firstOrNull;
    if (request == null) return false;
    if (!Platform.isWindows) throw UnsupportedError('Windows updater');
    final service = InstalledUpdateService();
    final nonce = request.substring('--update-wait='.length);
    final state = Map<String, dynamic>.from(
      jsonDecode(await service.journal.readAsString()) as Map,
    );
    final next = await service.candidate(verifyFiles: true, allowCurrent: true);
    if (next == null ||
        state['nonce'] != nonce ||
        state['state'] != 'prepared' ||
        state['buildId'] != next['buildId'] ||
        !p.equals(next['target'] as String, Platform.resolvedExecutable) ||
        state['parentPid'] is! int ||
        state['parentPid'] == pid)
      throw StateError('Invalid update handoff');
    final handle = OpenProcess(0x00100000, 0, state['parentPid'] as int);
    if (handle == 0)
      throw StateError(
        'Cannot observe updater parent; current app must remain running',
      );
    try {
      await service.writeStatus({
        ...state,
        'state': 'waitingForExit',
        'helperPid': pid,
      });
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      var waitResult = WaitForSingleObject(handle, 0);
      while (waitResult == 0x00000102) {
        if (DateTime.now().isAfter(deadline))
          throw StateError('Update parent did not exit voluntarily');
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (await service.journal.exists()) {
          final latest =
              jsonDecode(await service.journal.readAsString()) as Map;
          if (latest['nonce'] != nonce) {
            throw StateError('Update handoff journal changed unexpectedly');
          }
          if (latest['state'] == 'cancelled') return true;
          if (latest['state'] != 'waitingForExit') {
            throw StateError('Update handoff was cancelled before exit');
          }
        }
        waitResult = WaitForSingleObject(handle, 0);
      }
      if (waitResult != 0) throw StateError('Cannot verify parent exit');
    } finally {
      CloseHandle(handle);
    }
    final verified = await service.candidate(
      verifyFiles: true,
      allowCurrent: true,
    );
    if (verified == null || verified['buildId'] != next['buildId']) {
      throw StateError('Update candidate changed during handoff');
    }
    // The parent writes its final timer/lock snapshot immediately before it
    // exits. `state` above is only the initial prepared journal and can be
    // stale (or have no snapshot timestamp), so carry forward the latest
    // verified journal instead of overwriting that handoff here.
    final latest = Map<String, dynamic>.from(
      jsonDecode(await service.journal.readAsString()) as Map,
    );
    if (latest['nonce'] != nonce ||
        latest['state'] != 'waitingForExit' ||
        latest['before'] is! Map ||
        latest['snapshotCapturedAt'] is! String) {
      throw StateError('Final update handoff snapshot is missing');
    }
    await service.writeStatus({...latest, 'state': 'launching'});
    final child = await Process.start(
      next['target'] as String,
      ['--update-receipt=$nonce'],
      workingDirectory: p.dirname(next['target'] as String),
      mode: ProcessStartMode.detached,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (!await service.journal.exists()) continue;
      final receipt = jsonDecode(await service.journal.readAsString()) as Map;
      if (receipt['nonce'] == nonce && receipt['state'] == 'applied')
        return true;
      if (receipt['nonce'] == nonce && receipt['state'] == 'restoreFailed') {
        final latestReceipt = Map<String, dynamic>.from(
          jsonDecode(await service.journal.readAsString()) as Map,
        );
        await service.writeStatus({
          ...latestReceipt,
          'state': 'failed',
          'newPid': child.pid,
          'error': 'New application did not restore the persisted lock state',
          'lockRestore': {
            'strict': receipt['strictLockRestored'],
            'media': receipt['mediaLockRestored'],
            'scheduled': receipt['scheduledLockRestored'],
            'wake': receipt['wakeLockRestored'],
          },
        });
        return true;
      }
    }
    final latestReceipt = Map<String, dynamic>.from(
      jsonDecode(await service.journal.readAsString()) as Map,
    );
    await service.writeStatus({
      ...latestReceipt,
      'state': 'failed',
      'newPid': child.pid,
      'error':
          'New application did not acknowledge readiness; user data was not rolled back',
    });
    return true;
  }

  /// Returns the exact final snapshot for this verified update child. The
  /// snapshot is consumed before readiness is acknowledged.
  Future<Map<String, dynamic>?> restoreSnapshot(List<String> args) async {
    final request = args
        .where((s) => s.startsWith('--update-receipt='))
        .firstOrNull;
    if (request == null || !await journal.exists()) return null;
    final value = Map<String, dynamic>.from(
      jsonDecode(await journal.readAsString()) as Map,
    );
    if (value['nonce'] != request.substring('--update-receipt='.length) ||
        value['state'] != 'launching' ||
        value['newPid'] != null ||
        value['before'] is! Map ||
        value['snapshotCapturedAt'] is! String) {
      throw StateError('Invalid timer restore receipt');
    }
    return Map<String, dynamic>.from(value['before'] as Map)
      ..['snapshotCapturedAt'] = value['snapshotCapturedAt'];
  }

  Future<void> acknowledge(
    List<String> args,
    Map<String, Object?> state,
  ) async {
    final request = args
        .where((s) => s.startsWith('--update-receipt='))
        .firstOrNull;
    if (request == null || !await journal.exists()) return;
    final value = Map<String, dynamic>.from(
      jsonDecode(await journal.readAsString()) as Map,
    );
    final next = await candidate(allowCurrent: true);
    final lateTimeoutReceipt =
        next != null &&
        value['state'] == 'failed' &&
        value['newPid'] == pid &&
        value['buildId'] == next['buildId'];
    if (next == null ||
        value['nonce'] != request.substring('--update-receipt='.length) ||
        !p.equals(currentExe, next['target'] as String) ||
        (value['state'] != 'launching' && !lateTimeoutReceipt))
      return;
    final before = value['before'] as Map;
    final int snapshotAt =
        DateTime.tryParse(
          value['snapshotCapturedAt'] as String? ?? '',
        )?.millisecondsSinceEpoch ??
        0;
    final int beforeRemaining =
        (before['remainingSeconds'] as num?)?.toInt() ?? 0;
    final bool sessionMatches =
        before['sessionId'] == state['sessionId'] &&
        before['phase'] == state['phase'];
    final bool pausedMatches =
        before['paused'] == state['paused'] &&
        (before['idlePaused'] != true || state['idlePaused'] == true);
    final int expectedRemaining = before['paused'] == true
        ? beforeRemaining
        : (beforeRemaining -
                  (DateTime.now().millisecondsSinceEpoch - snapshotAt) ~/ 1000)
              .clamp(0, beforeRemaining);
    final int actualRemaining =
        (state['remainingSeconds'] as num?)?.toInt() ?? -1;
    final bool naturalBoundary =
        expectedRemaining == 0 &&
        before['paused'] != true &&
        ((before['phase'] == 'focusRunning' &&
                state['phase'] == 'breakRunning') ||
            (before['phase'] == 'breakRunning' && state['phase'] == 'idle'));
    final bool timerRestored =
        snapshotAt > 0 &&
        ((sessionMatches &&
                pausedMatches &&
                (actualRemaining - expectedRemaining).abs() <= 2) ||
            naturalBoundary);
    final bool strictLockEndedNaturally =
        state['phase'] == 'idle' &&
        before['paused'] != true &&
        snapshotAt > 0 &&
        beforeRemaining >= 0 &&
        DateTime.now().millisecondsSinceEpoch >=
            snapshotAt + beforeRemaining * 1000;
    final bool strictLockRestored =
        before['strictLockRequired'] != true ||
        ((state['keyboardLockInstalled'] == true &&
                state['phase'] == 'breakRunning') ||
            strictLockEndedNaturally);
    final bool mediaLockRestored =
        before['mediaLockRequired'] != true || state['mediaLockActive'] == true;
    final bool scheduledLockRestored =
        before['scheduledLockActive'] != true ||
        ((state['scheduledLockActive'] == true &&
            state['keyboardLockInstalled'] == true &&
            state['scheduledLockGeneration'] ==
                before['scheduledLockGeneration']));
    final bool wakeLockRestored =
        before['wakeLockRequired'] != true ||
        ((state['wakeLockRequired'] == true &&
            state['wakeLockUntil'] == before['wakeLockUntil'] &&
            state['keyboardLockInstalled'] == true &&
            state['phase'] == 'breakRunning' &&
            state['blockReasonLabel'] == before['blockReasonLabel']));
    if (!timerRestored ||
        !strictLockRestored ||
        !mediaLockRestored ||
        !scheduledLockRestored ||
        !wakeLockRestored) {
      await writeStatus({
        ...value,
        'state': 'restoreFailed',
        'newPid': pid,
        'strictLockRestored': strictLockRestored,
        'mediaLockRestored': mediaLockRestored,
        'scheduledLockRestored': scheduledLockRestored,
        'wakeLockRestored': wakeLockRestored,
        'timerRestored': timerRestored,
        'expectedRemainingSeconds': expectedRemaining,
        'actualRemainingSeconds': actualRemaining,
      });
      return;
    }
    // The helper can time out while Flutter is still completing startup.
    // Accept a late receipt only from the exact child process and build.
    await writeStatus({
      ...value,
      'state': 'applied',
      'newPid': pid,
      'readyAt': DateTime.now().toUtc().toIso8601String(),
      'after': state,
      'sessionMatches': sessionMatches,
      'timerRestored': timerRestored,
      'strictLockRestored': strictLockRestored,
      'mediaLockRestored': mediaLockRestored,
      'scheduledLockRestored': scheduledLockRestored,
      'wakeLockRestored': wakeLockRestored,
    });
  }
}
