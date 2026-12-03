import 'package:flutter/widgets.dart';

/// Keeps process updates from closing modal editors before their user exits.
/// Presentation-only reloads do not replace these routes and need no restart.
class ModuleUpdateGuard extends NavigatorObserver {
  ModuleUpdateGuard();
  static final instance = ModuleUpdateGuard();
  final Set<Route<dynamic>> _modalRoutes = {};
  final Map<int, String> _activeOperations = {};
  int _nextOperationId = 0;

  bool get hasBlockingWork =>
      _modalRoutes.isNotEmpty || _activeOperations.isNotEmpty;

  /// Kept for existing update callers; this covers every blocking edit/job.
  bool get hasActiveEdits => hasBlockingWork;

  Map<String, Object?> get status => {
    'modalRouteCount': _modalRoutes.length,
    'activeOperationCount': _activeOperations.length,
    'activeOperations': _activeOperations.values.toSet().toList()..sort(),
    'processUpdateBlocked': hasBlockingWork,
  };

  /// Marks asynchronous writes, provider requests, or jobs as stateful work
  /// that must finish before a process update can proceed.
  ModuleUpdateLease acquire(String kind) {
    if (!RegExp(r'^[A-Za-z0-9._:-]{1,64}$').hasMatch(kind)) {
      throw ArgumentError.value(kind, 'kind', 'Invalid operation kind');
    }
    final id = ++_nextOperationId;
    _activeOperations[id] = kind;
    return ModuleUpdateLease._(() => _activeOperations.remove(id));
  }

  Future<T> runGuarded<T>(String kind, Future<T> Function() operation) async {
    final lease = acquire(kind);
    try {
      return await operation();
    } finally {
      lease.release();
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) _modalRoutes.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _modalRoutes.remove(route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _modalRoutes.remove(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _modalRoutes.remove(oldRoute);
    if (newRoute is PopupRoute) _modalRoutes.add(newRoute);
  }
}

class ModuleUpdateLease {
  ModuleUpdateLease._(this._onRelease);
  final void Function() _onRelease;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _onRelease();
  }
}
