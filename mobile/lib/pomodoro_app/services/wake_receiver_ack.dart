/// Builds and merges the Windows receiver's proof that it persisted a shared
/// wake cycle locally. Server read-after-write must still be checked by caller.
Map<String, Object?> wakeReceiverAck({
  required String owner,
  required String receiverDeviceId,
  required String sourceDeviceId,
  required String sourceEventId,
  required String cycleId,
  required num sourceRevision,
  required int wakeAt,
  required int canonicalDeadline,
  required int persistedDeadline,
  required int acknowledgedAt,
  required String status,
}) => {
  'schemaVersion': 1,
  'owner': owner,
  'receiverDeviceId': receiverDeviceId,
  'sourceDeviceId': sourceDeviceId,
  'sourceEventId': sourceEventId,
  'cycleId': cycleId,
  'sourceRevision': sourceRevision,
  'wakeAt': wakeAt,
  'canonicalDeadline': canonicalDeadline,
  'persistedDeadline': persistedDeadline,
  'acknowledgedAt': acknowledgedAt,
  'status': status,
};

/// Adds an ACK under this receiver's device ID, preserving other receivers and
/// refusing to replace a newer (or same-revision conflicting) cycle.
Map<String, Object?> mergeWakeReceiverAck(
  Map<String, Object?> document,
  Map<String, Object?> ack,
) {
  final receiverId = ack['receiverDeviceId'];
  if (receiverId is! String || receiverId.isEmpty) return document;
  final rawAcks = document['wakeReceiverAcks'];
  final acks = rawAcks is Map
      ? <String, Object?>{
          for (final entry in rawAcks.entries)
            if (entry.key is String) entry.key as String: entry.value,
        }
      : <String, Object?>{};
  final existing = acks[receiverId];
  if (existing is Map) {
    final existingRevision = existing['sourceRevision'];
    final incomingRevision = ack['sourceRevision'];
    if (existingRevision is num &&
        incomingRevision is num &&
        existingRevision >= incomingRevision) {
      return document;
    }
  }
  acks[receiverId] = Map<String, Object?>.from(ack);
  return <String, Object?>{...document, 'wakeReceiverAcks': acks};
}

bool wakeReceiverAckMatches(
  Map<String, Object?> document,
  Map<String, Object?> expected,
) {
  final receiverId = expected['receiverDeviceId'];
  final acks = document['wakeReceiverAcks'];
  if (receiverId is! String || acks is! Map) return false;
  final actual = acks[receiverId];
  if (actual is! Map) return false;
  for (final entry in expected.entries) {
    // Replaying the same already-persisted revision keeps its original ACK
    // timestamp; all cycle identity/deadline fields must still match exactly.
    if (entry.key == 'acknowledgedAt') {
      if (actual[entry.key] is! num || (actual[entry.key] as num) <= 0) {
        return false;
      }
      continue;
    }
    if (actual[entry.key] != entry.value) return false;
  }
  return true;
}
