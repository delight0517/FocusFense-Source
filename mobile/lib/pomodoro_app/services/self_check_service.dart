import '../models/duration_override_rule.dart';
import '../models/scheduled_break_rule.dart';
import 'auto_timer_service.dart';
import 'cloud_account_service.dart';
import 'duration_override_service.dart';
import 'human_input_presence_service.dart';
import 'no_lock_schedule_service.dart';
import 'scheduled_break_service.dart';
import 'settings_service.dart';
import 'six_vpn_bridge_service.dart';

/// One row of [SelfCheckReport] — "지금 이 시간에 실제로 어떤 규칙이 적용되고
/// 있는지" for one feature area.
class SelfCheckItem {
  const SelfCheckItem({required this.label, required this.value, this.ok = true});
  final String label;
  final String value;
  final bool ok;
}

class SelfCheckReport {
  const SelfCheckReport({required this.items, required this.checkedAt});
  final List<SelfCheckItem> items;
  final DateTime checkedAt;
  bool get allOk => items.every((SelfCheckItem i) => i.ok);
}

/// "작업하다가 당연한 부분이 안 되어 있는 걸 나중에서야 발견한다" 재발 방지
/// (2026-08-03 user request) — this session repeatedly needed to grep log
/// files / query the SQLite DB by hand to answer "지금 이 시간엔 실제로 뭐가
/// 적용돼야 하는 거지" (duration override 19:00 vs 16:00 mismatch, auto-timer
/// silently waiting on its 5-minute threshold, etc.). Every one of those was
/// a real, correctly-working feature — the problem was purely that nothing
/// SURFACED "here's what should be true right now" anywhere visible, so a
/// misconfiguration or an expected-but-slow state sat undiscovered until
/// someone happened to ask.
///
/// [run] computes exactly that — "given every schedule/setting, what's
/// supposed to be in effect this very second" — for the Diagnostics tab to
/// show as one glance-able panel. Deliberately read-only/side-effect-free
/// (never changes state, just reports on it) so it's always safe to call.
class SelfCheckService {
  SelfCheckService._();
  static final SelfCheckService instance = SelfCheckService._();

  Future<SelfCheckReport> run() async {
    final DateTime now = DateTime.now();
    final List<SelfCheckItem> items = <SelfCheckItem>[
      await _durationCheck(now),
      await _noLockCheck(),
      await _scheduledBreakCheck(now),
      await _autoTimerCheck(),
      _humanInputCheck(),
      await _blueCloudCheck(),
    ];
    return SelfCheckReport(items: items, checkedAt: now);
  }

  Future<SelfCheckItem> _blueCloudCheck() async {
    final CloudAccountService cloud = CloudAccountService.instance;
    if (!cloud.isLoggedIn) {
      return const SelfCheckItem(label: 'Blue Cloud 동기화', value: '계정 로그인 필요', ok: false);
    }
    if (cloud.lastError != null) {
      return SelfCheckItem(label: 'Blue Cloud 동기화', value: cloud.lastError!, ok: false);
    }
    final DateTime? syncedAt = cloud.lastSyncedAt;
    if (syncedAt == null) {
      return const SelfCheckItem(label: 'Blue Cloud 동기화', value: '아직 서버 왕복 기록 없음', ok: false);
    }
    final Duration age = DateTime.now().difference(syncedAt);
    return SelfCheckItem(
      label: 'Blue Cloud 동기화',
      value: age.inMinutes < 2 ? '연결됨 · ${age.inSeconds}초 전' : '${age.inMinutes}분 전 동기화',
      ok: age < const Duration(minutes: 2),
    );
  }

  Future<SelfCheckItem> _durationCheck(DateTime now) async {
    final DurationOverrideRule? rule = await DurationOverrideService.activeRuleAt(now);
    if (rule != null) {
      return SelfCheckItem(
        label: '집중/휴식 시간',
        value: '커스텀 적용 중 — 집중 ${rule.focusMin}분 / 휴식 ${rule.breakMin}분 '
            '(${_fmtMin(rule.startMinute)}~${rule.endMinute == 0 ? "자정" : _fmtMin(rule.endMinute)})',
      );
    }
    final SettingsService settings = SettingsService.instance;
    final int focusMin = (await settings.getInt(SettingsService.kFocusDurationSec, 25 * 60)) ~/ 60;
    final int breakMin = (await settings.getInt(SettingsService.kBreakDurationSec, 5 * 60)) ~/ 60;
    return SelfCheckItem(label: '집중/휴식 시간', value: '기본값 — 집중 $focusMin분 / 휴식 $breakMin분');
  }

  Future<SelfCheckItem> _noLockCheck() async {
    final bool active = await NoLockScheduleService.isNoLockNow();
    return SelfCheckItem(
      label: '시간대 잠금 예외',
      value: active ? '지금 활성 — OS 잠금/실제 잠금이 이 시간엔 스킵됩니다' : '지금 비활성',
    );
  }

  Future<SelfCheckItem> _scheduledBreakCheck(DateTime now) async {
    final List<ScheduledBreakRule> rules = await ScheduledBreakRuleService().readRules();
    final int nowMin = now.hour * 60 + now.minute;
    final int today = now.weekday - 1;
    final List<String> active = <String>[];
    final List<String> upcoming = <String>[];
    for (final ScheduledBreakRule r in rules) {
      if (!r.enabled || !r.days.contains(today)) continue;
      for (final int occStart in r.occurrenceStartMinutes()) {
        final String name = r.label ?? '정기 쉬는 시간';
        if (nowMin >= occStart && nowMin < occStart + r.durationMin) {
          active.add('$name (${_fmtMin(occStart)}~${_fmtMin(occStart + r.durationMin)})');
        } else if (occStart - nowMin > 0 && occStart - nowMin <= 30) {
          upcoming.add('$name (${occStart - nowMin}분 후)');
        }
      }
    }
    if (active.isNotEmpty) {
      return SelfCheckItem(label: '정기 쉬는 시간 / 컴퓨터 사용 금지', value: '지금 활성: ${active.join(", ")}');
    }
    if (upcoming.isNotEmpty) {
      return SelfCheckItem(label: '정기 쉬는 시간 / 컴퓨터 사용 금지', value: '곧 시작: ${upcoming.join(", ")}');
    }
    return const SelfCheckItem(label: '정기 쉬는 시간 / 컴퓨터 사용 금지', value: '지금 해당 없음');
  }

  Future<SelfCheckItem> _autoTimerCheck() async {
    final SettingsService settings = SettingsService.instance;
    final bool enabled = await settings.getBool(SettingsService.kAutoTimerEnabled, false);
    if (!enabled) {
      return const SelfCheckItem(label: '자동 집중 시작', value: '꺼짐');
    }
    final bool sixVpnConnected = SixVpnBridgeService.instance.isConnected;
    if (!sixVpnConnected) {
      return const SelfCheckItem(
        label: '자동 집중 시작',
        value: '켜져 있지만 6VPN 미연결 — 이 상태로는 절대 자동 시작되지 않습니다',
        ok: false,
      );
    }
    final int thresholdMin = await settings.getInt(SettingsService.kAutoTimerThresholdMin, 5);
    final Duration? streak = AutoTimerService.instance.currentStreakLength;
    final String value = streak == null
        ? '켜짐, 대기 중 (아직 연속 활동 감지 안 됨 — $thresholdMin분 채우면 시작)'
        : '켜짐, 진행 중 — ${streak.inSeconds}s / ${thresholdMin * 60}s';
    return SelfCheckItem(label: '자동 집중 시작', value: value);
  }

  SelfCheckItem _humanInputCheck() {
    final bool installed = HumanInputPresenceService.instance.isInstalled;
    return SelfCheckItem(
      label: 'AI 입력 구분 후킹',
      value: installed
          ? '설치됨 — 실제 하드웨어 입력만 활동으로 인정'
          : '비활성 (알려진 제한사항) — GetLastInputInfo로 대체 동작 중, AI 에이전트 입력도 활동으로 카운트될 수 있음',
    );
  }

  String _fmtMin(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}
