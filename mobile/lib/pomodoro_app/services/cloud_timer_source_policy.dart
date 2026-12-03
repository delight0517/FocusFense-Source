bool isMacCloudPeer({required String platform, required String name}) {
  final String normalizedPlatform = platform.toLowerCase();
  final String normalizedName = name.toLowerCase();
  return normalizedPlatform.contains('mac') ||
      normalizedPlatform.contains('darwin') ||
      normalizedName.contains('mac');
}

/// A pause/stop is a timer edit too. Older running snapshots must not undo it.
bool newerLocalTimerEditWinsConflict(Object? localSnapshot, Object? conflictState) {
  if (localSnapshot is! Map || conflictState is! Map) return false;
  final remote = conflictState['snapshot'];
  if (remote is! Map) return false;
  final localTimer = localSnapshot['timer'];
  final remoteTimer = remote['timer'];
  if (localTimer is! Map || remoteTimer is! Map) return false;
  if (!const ['focus', 'break', 'idle'].contains(localTimer['mode']) ||
      localTimer['running'] is! bool) return false;
  final localStamp = localTimer['updatedAt'];
  final remoteStamp = remoteTimer['updatedAt'];
  bool valid(Object? value) => value is num && value.isFinite &&
      value > 0 && value == value.toInt();
  return valid(localStamp) && valid(remoteStamp) &&
      (localStamp as num) > (remoteStamp as num);
}

bool mayApplyCloudTimerSnapshot({
  required String remoteDeviceId,
  required String localDeviceId,
  required bool peerInventoryLoaded,
}) {
  return peerInventoryLoaded &&
      remoteDeviceId.isNotEmpty &&
      remoteDeviceId != localDeviceId;
}
