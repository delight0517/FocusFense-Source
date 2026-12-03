/// Rebuild each CAS attempt from a fresh account document. A credential or
/// account transition invalidates the complete operation, including its result.
Future<Map<String, Object?>> runAccountStateCas({
  required Future<Map<String, Object?>> Function() read,
  required Future<void> Function(Map<String, Object?> next) write,
  required Map<String, Object?> Function(Map<String, Object?> current) changes,
  required bool Function() isCurrent,
  required bool Function(Object error) isConflict,
}) async {
  void requireCurrent() {
    if (!isCurrent()) throw StateError('cloud_account_changed');
  }

  for (var attempt = 0; attempt < 2; attempt++) {
    requireCurrent();
    final current = await read();
    requireCurrent();
    final next = <String, Object?>{...current, ...changes(current)};
    requireCurrent();
    try {
      await write(next);
      requireCurrent();
      return next;
    } catch (error) {
      requireCurrent();
      if (attempt != 0 || !isConflict(error)) rethrow;
    }
  }
  throw StateError('cloud_app_state_update_failed');
}
