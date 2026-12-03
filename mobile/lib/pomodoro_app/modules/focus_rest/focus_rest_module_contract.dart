import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'package:flutter/widgets.dart';
import '../../models/focus_rest_schedule.dart';
import '../../services/focus_rest_schedule_service.dart';

/// Stable host-facing seam for the FocusFense schedule-classification organ.
abstract interface class FocusRestClassificationPort {
  Future<FocusRestConfig> load();
  Future<FocusRestConfig> refresh();
  FocusRestScheduleService get persistenceService;
  Widget buildSettingsCard();
}

abstract interface class EvolutionFeatureModule {
  String get moduleId;
  int get contractVersion;
  String get version;
  String get fingerprint;
  bool get initialized;
  Future<void> initialize();
  Future<void> dispose();
  Map<String, Object?> snapshotState();
  Future<void> restoreState(Map<String, Object?> snapshot);
}

class FocusRestModuleManifest {
  const FocusRestModuleManifest({
    required this.moduleId,
    required this.contractVersion,
    required this.version,
    required this.sourceRoot,
    required this.sourceFingerprint,
    required this.baseFingerprint,
    required this.hostGeneration,
  });

  static const moduleIdValue = 'focus-rest-classification';
  static const contractVersionValue = 1;

  final String moduleId;
  final int contractVersion;
  final String version;
  final String sourceRoot;
  final String sourceFingerprint;
  final String baseFingerprint;
  final int hostGeneration;

  static String fingerprint(String version, String sourceRevision) =>
      sha256.convert(utf8.encode('$moduleIdValue|$contractVersionValue|$version|$sourceRevision')).toString();
}

class FocusRestModuleCandidate {
  const FocusRestModuleCandidate({required this.manifest, required this.module});
  final FocusRestModuleManifest manifest;
  final EvolutionFeatureModule module;
}
