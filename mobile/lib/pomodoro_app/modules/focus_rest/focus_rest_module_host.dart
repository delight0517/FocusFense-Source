import 'package:flutter/widgets.dart';

import '../../services/module_update_guard.dart';
import '../../services/game_rest_policy_module.dart';
import '../../services/focus_rest_schedule_service.dart';
import 'focus_rest_classification_module.dart';
import 'focus_rest_module_contract.dart';

/// Composition root and transactional replacement owner for this feature.
/// Flutter Windows AOT code is compile-bound; replacement is exercised with
/// source candidates and the installed binary changes through safe updater.
class FocusRestModuleHost extends ChangeNotifier {
  FocusRestModuleHost({FocusRestClassificationModule? initial})
      : _active = initial ?? FocusRestClassificationModule();

  static final instance = FocusRestModuleHost();
  EvolutionFeatureModule _active;
  int _generation = 0;
  String? _lastError;
  bool _initialized = false;

  FocusRestClassificationPort get port {
    final active = _active;
    return active as FocusRestClassificationPort;
  }
  Widget buildSettingsCard() => port.buildSettingsCard();
  FocusRestScheduleService get portService => port.persistenceService;
  EvolutionFeatureModule get active => _active;
  int get generation => _generation;
  String? get lastError => _lastError;
  bool get initialized => _initialized;

  Map<String, Object?> get status => <String, Object?>{
    'moduleId': _active.moduleId,
    'contractVersion': _active.contractVersion,
    'version': _active.version,
    'fingerprint': _active.fingerprint,
    'generation': _generation,
    'initialized': _initialized,
    'reloadKind': 'compiled-feature-module',
    'lastError': _lastError,
    'gameRestPolicy': GameRestPolicyModule.instance.status,
  };

  Future<void> initialize() async {
    if (_initialized) return;
    await _active.initialize();
    _initialized = true;
    notifyListeners();
  }

  Future<void> replace(
    FocusRestModuleCandidate candidate, {
    String? canonicalRoot,
  }) async {
    final manifest = candidate.manifest;
    if (ModuleUpdateGuard.instance.hasBlockingWork) {
      throw StateError('focus_rest_module_blocked_by_active_work');
    }
    if (!_initialized ||
        manifest.moduleId != _active.moduleId ||
        manifest.contractVersion != _active.contractVersion ||
        candidate.module.moduleId != manifest.moduleId ||
        candidate.module.contractVersion != manifest.contractVersion ||
        manifest.version != candidate.module.version ||
        manifest.sourceFingerprint != candidate.module.fingerprint ||
        manifest.baseFingerprint != _active.fingerprint ||
        manifest.hostGeneration != _generation ||
        (canonicalRoot != null && manifest.sourceRoot != canonicalRoot)) {
      throw const FormatException('Stale or incompatible FocusFense module candidate');
    }

    final previous = _active;
    final previousSnapshot = previous.snapshotState();
    try {
      await candidate.module.restoreState(previousSnapshot);
      if (!candidate.module.initialized) await candidate.module.initialize();
      if (ModuleUpdateGuard.instance.hasBlockingWork) {
        throw StateError('focus_rest_module_blocked_during_apply');
      }
      _active = candidate.module;
      _generation++;
      await previous.dispose();
      _lastError = null;
      notifyListeners();
    } catch (error) {
      try {
        await candidate.module.dispose();
      } catch (_) {}
      _active = previous;
      try {
        if (!previous.initialized) await previous.restoreState(previousSnapshot);
      } catch (rollbackError) {
        _lastError = 'apply=$error; rollback=$rollbackError';
        notifyListeners();
        rethrow;
      }
      _lastError = error.toString();
      notifyListeners();
      rethrow;
    }
  }
}
