import 'dart:async';

import 'package:flutter/material.dart';

import '../services/i18n_service.dart';
import '../services/notification_service.dart';
import '../services/app_logger.dart';
import '../services/timer_stop_diagnostic_service.dart';

/// Wraps a button's tap handler with an "arm, then confirm" step whenever
/// [guarded] is true — the first tap only arms it (caller re-renders via
/// [builder]'s `armed` flag to show something like "다시 눌러서 중지"), and a
/// second tap within [armDuration] actually runs [onConfirmed]. If
/// [guarded] is false, a single tap runs [onConfirmed] immediately, same as
/// before this existed.
///
/// Built for the strict-lock "우발적 정지" request (2026-08-19): a single
/// misclick on 중지 (focus, about to hand off to a locked break) or on
/// break_view.dart's "시작 메뉴 열기" (which [SystemPowerService.openStartMenu]
/// already documents as "a real, if manual, way to end strict lock") could
/// throw away the last 1-2 minutes of a session the user set strict lock up
/// specifically to protect. Callers only pass `guarded: true` in that
/// narrow window (see call sites) — everywhere else this behaves exactly
/// like the plain button it replaced.
///
/// @incident 2026-08-20: the first ("arm") tap only changed the button's own
/// label — no toast, nothing in the log. User reported "I pressed stop,
/// nothing happened, then break started on its own", which is exactly what
/// a missed/unnoticed arm tap looks like (button re-render is easy to miss
/// if you're not staring at it, and it silently disarms after [armDuration]
/// with no notice either). Now fires the same [NotificationService] toast
/// every other lock-related surprise in this app already uses, both on arm
/// and on the silent disarm, so a first tap is never mistaken for a no-op.
class ConfirmGuardButton extends StatefulWidget {
  const ConfirmGuardButton({
    super.key,
    required this.guarded,
    required this.onConfirmed,
    this.onConfirmedWithDiagnosticId,
    required this.builder,
    this.actionName = 'unspecified',
    this.diagnosticContext,
    this.armDuration = const Duration(seconds: 10),
    this.armedLabel,
  });

  final bool guarded;
  final VoidCallback onConfirmed;
  final void Function(String diagnosticId)? onConfirmedWithDiagnosticId;
  final String actionName;
  final TimerStopDiagnosticContext? diagnosticContext;
  final Widget Function(
    BuildContext context,
    bool armed,
    VoidCallback onPressed,
  )
  builder;
  final Duration armDuration;

  /// Defaults to a bilingual "press again to run" label (see [t] in
  /// _handleTap) when not overridden by the caller.
  final String? armedLabel;

  @override
  State<ConfirmGuardButton> createState() => _ConfirmGuardButtonState();
}

class _ConfirmGuardButtonState extends State<ConfirmGuardButton> {
  bool _armed = false;
  Timer? _armTimer;
  String? _diagnosticId;

  void _handleTap() {
    final TimerStopDiagnosticService diagnostics =
        TimerStopDiagnosticService.instance;
    if (!widget.guarded) {
      final String id = diagnostics.begin(
        action: widget.actionName,
        phase: widget.diagnosticContext?.phase ?? 'ui',
        remainingSec: widget.diagnosticContext?.remainingSec ?? -1,
        sessionId: widget.diagnosticContext?.sessionId,
        guarded: false,
        endProtected: widget.diagnosticContext?.endProtected ?? false,
      );
      _diagnosticId = id;
      AppLogger.instance.info(
        'confirm_guard: action=${widget.actionName} tap accepted (unguarded)',
      );
      diagnostics.record(id, 'confirmation_accepted', detail: 'guarded=false');
      try {
        if (widget.onConfirmedWithDiagnosticId case final callback?) {
          callback(id);
        } else {
          widget.onConfirmed();
        }
        diagnostics.record(id, 'engine_request_dispatched');
      } catch (error) {
        diagnostics.record(id, 'callback_threw', detail: 'errorType=${error.runtimeType}');
        rethrow;
      }
      return;
    }
    if (_armed) {
      _armTimer?.cancel();
      setState(() => _armed = false);
      final String id =
          _diagnosticId ??
          diagnostics.begin(
            action: widget.actionName,
            phase: widget.diagnosticContext?.phase ?? 'ui',
            remainingSec: widget.diagnosticContext?.remainingSec ?? -1,
            sessionId: widget.diagnosticContext?.sessionId,
            guarded: true,
            endProtected: widget.diagnosticContext?.endProtected ?? false,
          );
      _diagnosticId = null;
      diagnostics.record(id, 'confirmation_accepted', detail: 'guarded=true');
      AppLogger.instance.info(
        'confirm_guard: action=${widget.actionName} second tap confirmed',
      );
      try {
        if (widget.onConfirmedWithDiagnosticId case final callback?) {
          callback(id);
        } else {
          widget.onConfirmed();
        }
        diagnostics.record(id, 'engine_request_dispatched');
      } catch (error) {
        diagnostics.record(id, 'callback_threw', detail: 'errorType=${error.runtimeType}');
        rethrow;
      }
      return;
    }
    _armTimer?.cancel();
    setState(() => _armed = true);
    final String id = diagnostics.begin(
      action: widget.actionName,
      phase: widget.diagnosticContext?.phase ?? 'ui',
      remainingSec: widget.diagnosticContext?.remainingSec ?? -1,
      sessionId: widget.diagnosticContext?.sessionId,
      guarded: true,
      endProtected: widget.diagnosticContext?.endProtected ?? false,
    );
    _diagnosticId = id;
    diagnostics.record(
      id,
      'confirmation_armed',
      detail: 'windowSec=${widget.armDuration.inSeconds}',
    );
    AppLogger.instance.info(
      'confirm_guard: action=${widget.actionName} first tap received; '
      'confirmation required '
      '(windowSec=${widget.armDuration.inSeconds})',
    );
    final armedLabel =
        widget.armedLabel ?? t('한 번 더 누르면 실행돼요', 'Press once more to run it');
    NotificationService.instance.show(
      '$armedLabel (${widget.armDuration.inSeconds}${t('초 안에', 's')})',
      t(
        '방금 누른 버튼이 아직 실행되지 않았어요',
        'The button you just pressed hasn\'t run yet',
      ),
    );
    _armTimer = Timer(widget.armDuration, () {
      if (mounted) setState(() => _armed = false);
      diagnostics.record(id, 'confirmation_expired');
      if (_diagnosticId == id) _diagnosticId = null;
      AppLogger.instance.info(
        'confirm_guard: action=${widget.actionName} expired without confirmation',
      );
      NotificationService.instance.show(
        t('확인 시간이 지나 취소됐어요', 'Confirmation window expired, cancelled'),
        t('다시 시도하려면 버튼을 두 번 눌러주세요', 'Press the button twice to try again'),
      );
    });
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _armed, _handleTap);
}
