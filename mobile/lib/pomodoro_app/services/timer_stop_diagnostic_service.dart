import 'dart:math' as math;

import 'app_logger.dart';

class TimerStopDiagnosticContext {
  const TimerStopDiagnosticContext({
    required this.phase,
    required this.remainingSec,
    required this.sessionId,
    required this.endProtected,
  });

  final String phase;
  final int remainingSec;
  final String? sessionId;
  final bool endProtected;
}

/// Correlates each visible stop/skip attempt with its confirmation and engine
/// outcome so a missed or refused input can be distinguished from no input.
/// Payloads are deliberately limited to timer state and control-flow metadata.
class TimerStopDiagnosticService {
  TimerStopDiagnosticService._();

  static final TimerStopDiagnosticService instance =
      TimerStopDiagnosticService._();

  static final math.Random _random = math.Random();

  String begin({
    required String action,
    required String phase,
    required int remainingSec,
    required String? sessionId,
    required bool guarded,
    required bool endProtected,
  }) {
    final String id = newId();
    AppLogger.instance.info(
      'timer_stop_diag: id=$id event=input_received action=$action '
      'phase=$phase remainingSec=$remainingSec session=$sessionId '
      'guarded=$guarded endProtected=$endProtected',
    );
    return id;
  }

  String newId() =>
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-'
      '${_random.nextInt(1 << 32).toRadixString(36)}';

  void record(String id, String event, {String detail = ''}) {
    AppLogger.instance.info(
      'timer_stop_diag: id=$id event=$event${detail.isEmpty ? '' : ' $detail'}',
    );
  }
}
