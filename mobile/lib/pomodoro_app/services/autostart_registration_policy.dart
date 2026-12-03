/// Exact task action used by Windows auto-start and its readback check.
class AutostartTaskAction {
  const AutostartTaskAction({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
  });

  final String executable;
  final String arguments;
  final String workingDirectory;

  factory AutostartTaskAction.direct(String executable) {
    final int separator = executable.lastIndexOf(String.fromCharCode(92));
    return AutostartTaskAction(
      executable: executable,
      arguments: '',
      workingDirectory: separator < 0 ? '' : executable.substring(0, separator),
    );
  }

  factory AutostartTaskAction.recovery({
    required String powershellExecutable,
    required String installRoot,
    required String bootstrapScript,
  }) => AutostartTaskAction(
    executable: powershellExecutable,
    arguments:
        '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass '
        '-File "$bootstrapScript" -InstallRoot "$installRoot"',
    workingDirectory: installRoot,
  );

  bool matches({
    required String registeredExecutable,
    required String registeredArguments,
    required String registeredWorkingDirectory,
  }) =>
      _normalizePath(registeredExecutable) == _normalizePath(executable) &&
      _normalizePath(registeredArguments) == _normalizePath(arguments) &&
      _normalizePath(registeredWorkingDirectory) ==
          _normalizePath(workingDirectory);

  static String _normalizePath(String value) =>
      value.replaceAll('/', String.fromCharCode(92)).trim().toLowerCase();
}

/// Result of reconciling the two supported Windows logon routes.
class AutostartRegistrationResult {
  const AutostartRegistrationResult({
    required this.scheduledTaskReady,
    required this.runKeyFallbackReady,
    required this.runKeyFallbackRemoved,
  });

  final bool scheduledTaskReady;
  final bool runKeyFallbackReady;
  final bool runKeyFallbackRemoved;

  bool get available => scheduledTaskReady || runKeyFallbackReady;
}

/// Keeps an already-correct task untouched, and preserves a Run-key fallback
/// until a replacement scheduled task has been confirmed.
Future<AutostartRegistrationResult> reconcileAutostartEnabled({
  required Future<bool> Function() isScheduledTaskCurrent,
  required Future<bool> Function() registerRunKeyFallback,
  required Future<bool> Function() registerScheduledTask,
  required Future<bool> Function() removeRunKeyFallback,
}) async {
  Future<bool> attempt(Future<bool> Function() action) async {
    try {
      return await action();
    } catch (_) {
      return false;
    }
  }

  var taskReady = await attempt(isScheduledTaskCurrent);
  var fallbackReady = false;
  if (taskReady) {
    final fallbackRemoved = await attempt(removeRunKeyFallback);
    return AutostartRegistrationResult(
      scheduledTaskReady: true,
      runKeyFallbackReady: false,
      runKeyFallbackRemoved: fallbackRemoved,
    );
  }

  fallbackReady = await attempt(registerRunKeyFallback);
  taskReady = await attempt(registerScheduledTask);
  var fallbackRemoved = false;
  if (taskReady) {
    fallbackRemoved = await attempt(removeRunKeyFallback);
  }
  return AutostartRegistrationResult(
    scheduledTaskReady: taskReady,
    runKeyFallbackReady: fallbackReady,
    runKeyFallbackRemoved: fallbackRemoved,
  );
}
