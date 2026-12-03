const int kWakeSettingsAuditLimit = 100;

Map<String, Object?> buildWakeSettingsAuditEntry({
  required int observedAtMs,
  required String source,
  required bool beforeEnabled,
  required int beforeMinutes,
  required bool afterEnabled,
  required int afterMinutes,
  required String localDeviceId,
  String? accountName,
  int? remoteUpdatedAt,
  String? remoteDeviceId,
  String? remoteActor,
}) => {
  'schemaVersion': 1,
  'observedAtMs': observedAtMs,
  'source': source,
  'before': {'enabled': beforeEnabled, 'minutes': beforeMinutes},
  'after': {'enabled': afterEnabled, 'minutes': afterMinutes},
  'localDeviceId': localDeviceId,
  if (accountName != null && accountName.isNotEmpty) 'accountName': accountName,
  if (remoteUpdatedAt != null) 'remoteUpdatedAt': remoteUpdatedAt,
  'attribution': remoteDeviceId != null || remoteActor != null
      ? 'provided-by-cloud'
      : source == 'cloud-sync'
      ? 'not-provided-by-cloud'
      : 'local-action',
  if (remoteDeviceId != null && remoteDeviceId.isNotEmpty)
    'changedByDeviceId': remoteDeviceId,
  if (remoteActor != null && remoteActor.isNotEmpty)
    'changedByActor': remoteActor,
};

List<Map<String, Object?>> appendWakeSettingsAuditEntry(
  Iterable<Map<String, Object?>> existing,
  Map<String, Object?> entry, {
  int limit = kWakeSettingsAuditLimit,
}) {
  final safeLimit = limit.clamp(1, kWakeSettingsAuditLimit);
  final items = existing.toList(growable: false);
  for (final item in items) {
    final oldAfter = item['after'];
    final newAfter = entry['after'];
    if (item['observedAtMs'] == entry['observedAtMs'] &&
        item['source'] == entry['source'] &&
        oldAfter is Map &&
        newAfter is Map &&
        oldAfter['enabled'] == newAfter['enabled'] &&
        oldAfter['minutes'] == newAfter['minutes']) {
      final retained = items.length > safeLimit
          ? items.sublist(items.length - safeLimit)
          : items;
      return List<Map<String, Object?>>.unmodifiable(retained);
    }
  }
  final result = List<Map<String, Object?>>.from(items);
  result.add(Map<String, Object?>.from(entry));
  if (result.length > safeLimit) {
    result.removeRange(0, result.length - safeLimit);
  }
  return List<Map<String, Object?>>.unmodifiable(result);
}
