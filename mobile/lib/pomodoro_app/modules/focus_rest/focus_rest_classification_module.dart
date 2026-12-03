import 'package:flutter/widgets.dart';

import '../../models/focus_rest_schedule.dart';
import '../../services/focus_rest_schedule_service.dart';
import '../../widgets/focus_rest_schedule_card.dart';
import 'focus_rest_module_contract.dart';

/// Runtime organ: domain persistence remains in SettingsService, outside the
/// replaceable module. Replacing this object never clears user choices.
class FocusRestClassificationModule implements EvolutionFeatureModule, FocusRestClassificationPort {
  FocusRestClassificationModule({FocusRestScheduleService? service})
      : _service = service ?? FocusRestScheduleService.instance;

  static const moduleVersion = '1.0.0';
  static const sourceRevision = 'focus-rest-classification-contract-1';
  final FocusRestScheduleService _service;
  bool _initialized = false;

  @override
  String get moduleId => FocusRestModuleManifest.moduleIdValue;
  @override
  int get contractVersion => FocusRestModuleManifest.contractVersionValue;
  @override
  String get version => moduleVersion;
  @override
  String get fingerprint => FocusRestModuleManifest.fingerprint(version, sourceRevision);
  @override
  bool get initialized => _initialized;
  @override
  Widget buildSettingsCard() => FocusRestScheduleCard(service: _service);

  @override
  Future<void> initialize() async {
    if (_initialized) return;
    // Validate that persisted state remains readable before exposing the port.
    await _service.load();
    _initialized = true;
  }

  @override
  Future<void> dispose() async {
    _initialized = false;
  }

  @override
  Future<FocusRestConfig> load() async {
    _requireInitialized();
    return _service.load();
  }

  @override
  Future<FocusRestConfig> refresh() async {
    _requireInitialized();
    return _service.refresh();
  }

  @override
  FocusRestScheduleService get persistenceService => _service;

  @override
  Map<String, Object?> snapshotState() => <String, Object?>{
    'moduleId': moduleId,
    'contractVersion': contractVersion,
    'version': version,
    'fingerprint': fingerprint,
    'initialized': _initialized,
  };

  @override
  Future<void> restoreState(Map<String, Object?> snapshot) async {
    if (snapshot['moduleId'] != moduleId ||
        snapshot['contractVersion'] != contractVersion ||
        snapshot['fingerprint'] != fingerprint) {
      throw const FormatException('Incompatible FocusFense module snapshot');
    }
    if (snapshot['initialized'] == true) await initialize();
  }

  void _requireInitialized() {
    if (!_initialized) throw StateError('FocusFense classification module is not initialized');
  }
}
