/// Returns the incoming shared-setting fields that are newer than the local
/// value for that field. Contract v3 uses independent timestamps per key;
/// snapshots without those timestamps retain the legacy bundle-level gate,
/// but cannot replace a differing value that already exists locally because
/// the bundle clock cannot identify which field was actually edited.
Map<String, int> newerSharedSettingStamps({
  required Object? rawSnapshot,
  required Iterable<String> sharedKeys,
  required Map<String, int> localUpdatedAtByKey,
  Map<String, String> localValuesByKey = const <String, String>{},
  required int localBundleUpdatedAt,
  bool preferIncomingOnAccountRestore = false,
}) {
  if (rawSnapshot is! Map) return const <String, int>{};
  final Map<String, Object?> snapshot = rawSnapshot.cast<String, Object?>();
  final int bundleStamp = _validStamp(snapshot['updatedAt']) ?? 0;
  final Object? rawVersion = snapshot['contractVersion'];
  final int contractVersion =
      rawVersion is num &&
          rawVersion.isFinite &&
          rawVersion == rawVersion.toInt()
      ? rawVersion.toInt()
      : 1;
  final Object? rawStamps = snapshot['updatedAtByKey'];
  final Map<String, Object?> stamps = rawStamps is Map
      ? rawStamps.cast<String, Object?>()
      : const <String, Object?>{};
  // V3 explicitly promises per-key clocks. Falling back to its bundle clock
  // for a missing or malformed field clock can replay an unrelated edit.
  final bool requireFieldStamp = contractVersion >= 3;
  if (stamps.isEmpty && bundleStamp <= localBundleUpdatedAt) {
    return const <String, int>{};
  }

  final Map<String, int> accepted = <String, int>{};
  for (final String key in sharedKeys) {
    if (snapshot[key] == null) continue;
    final int? fieldStamp = _validStamp(stamps[key]);
    if (requireFieldStamp && fieldStamp == null) continue;
    final String? localValue = localValuesByKey[key];
    final int incoming = fieldStamp ?? bundleStamp;
    // Home durations are persistent defaults. Signing in must not replay an
    // older Mac/account default over a deliberate local edit. A genuinely
    // newer per-field edit still converges through the ordinary merge below.
    final bool existingDuration = localValue != null &&
        (key == 'focus_duration_sec' || key == 'break_duration_sec');
    if (preferIncomingOnAccountRestore && !existingDuration) {
      if (incoming > 0) accepted[key] = incoming;
      continue;
    }
    if (contractVersion < 3 &&
        localValue != null &&
        localValue != _wireValueToStoredValue(snapshot[key] as Object)) {
      // A v1/v2 bundle clock only says that some setting changed. Preserve
      // differing stored values and let the caller journal the conflict.
      continue;
    }
    final int localStamp =
        localUpdatedAtByKey[key] ??
        (contractVersion >= 3 && !localValuesByKey.containsKey(key)
            ? 0
            : localBundleUpdatedAt);
    if (incoming > localStamp) {
      accepted[key] = incoming;
    }
  }
  return accepted;
}

int? _validStamp(Object? value) {
  if (value is! num ||
      !value.isFinite ||
      value <= 0 ||
      value != value.toInt()) {
    return null;
  }
  return value.toInt();
}

/// Captures values that will be replaced by an accepted remote field update.
/// Records are local-only recovery data; callers must not include credentials
/// or device-local settings in [sharedKeys].
List<Map<String, Object?>> sharedSettingConflicts({
  required Object? rawSnapshot,
  required Iterable<String> sharedKeys,
  required Map<String, int> acceptedStamps,
  required Map<String, String> localValuesByKey,
  required Map<String, int> localUpdatedAtByKey,
  required int localBundleUpdatedAt,
  required int detectedAt,
  Set<String>? validIncomingKeys,
  bool preferIncomingOnAccountRestore = false,
}) {
  if (rawSnapshot is! Map) return const <Map<String, Object?>>[];
  final Map<String, Object?> snapshot = rawSnapshot.cast<String, Object?>();
  final int bundleStamp = _validStamp(snapshot['updatedAt']) ?? 0;
  final Object? rawVersion = snapshot['contractVersion'];
  final int contractVersion =
      rawVersion is num &&
          rawVersion.isFinite &&
          rawVersion == rawVersion.toInt()
      ? rawVersion.toInt()
      : 1;
  final Object? rawStamps = snapshot['updatedAtByKey'];
  final Map<String, Object?> stamps = rawStamps is Map
      ? rawStamps.cast<String, Object?>()
      : const <String, Object?>{};
  final bool requireFieldStamp = contractVersion >= 3;
  final List<Map<String, Object?>> conflicts = <Map<String, Object?>>[];
  for (final String key in sharedKeys) {
    if (validIncomingKeys != null && !validIncomingKeys.contains(key)) {
      continue;
    }
    final int? incomingStamp =
        acceptedStamps[key] ??
        (requireFieldStamp
            ? _validStamp(stamps[key])
            : bundleStamp > 0
            ? bundleStamp
            : null);
    final String? localValue = localValuesByKey[key];
    final Object? incomingValue = snapshot[key];
    final int localStamp = localUpdatedAtByKey[key] ?? localBundleUpdatedAt;
    if (incomingStamp == null ||
        (!preferIncomingOnAccountRestore && incomingStamp < localStamp) ||
        localValue == null ||
        incomingValue == null ||
        incomingValue is Map ||
        incomingValue is List ||
        localValue == _wireValueToStoredValue(incomingValue)) {
      continue;
    }
    conflicts.add(<String, Object?>{
      'key': key,
      'localValue': localValue,
      'incomingValue': _wireValueToStoredValue(incomingValue),
      'localUpdatedAt': localUpdatedAtByKey[key] ?? 0,
      'incomingUpdatedAt': incomingStamp,
      'detectedAt': detectedAt,
    });
  }
  return conflicts;
}

String _wireValueToStoredValue(Object value) {
  if (value is bool) return value ? '1' : '0';
  if (value is num) return '$value';
  return '$value';
}
