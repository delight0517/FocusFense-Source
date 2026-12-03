import '../models/active_app_block_entry.dart';

/// Korean copy for schedule / quick-block app launch blocks.
final class AppBlockNoticeBuilder {
  AppBlockNoticeBuilder._();

  static ({String headline, String detail}) build({
    required String appDisplayName,
    required AppBlockContext context,
  }) {
    final String title = context.conditionTitle?.trim() ?? '';
    final String summary = context.conditionSummary?.trim() ?? '';
    final String window = context.scheduleWindow?.trim() ?? '';
    final String release = context.releaseText?.trim() ?? '';
    final List<String> lines = <String>[];
    if (summary.isNotEmpty) {
      lines.add(summary);
    } else {
      switch (context.source) {
        case AppBlockSource.quickBlock:
          lines.add('빠른 차단 세션이 켜져 있어 이 앱을 실행할 수 없습니다.');
        case AppBlockSource.maintenance:
          final String task = context.maintenanceTitle?.trim().isNotEmpty == true
              ? context.maintenanceTitle!.trim()
              : 'Focus Fense 작업';
          final String extra = context.maintenanceDetail?.trim() ?? '';
          lines.add(extra.isNotEmpty ? '$task: $extra' : '$task이 진행 중입니다.');
        case AppBlockSource.schedule:
          final String labels = context.scheduleLabels.isEmpty
              ? '활성 스케줄'
              : context.scheduleLabels.map((String s) => '"$s"').join(', ');
          lines.add('$labels 규칙이 현재 적용 중입니다.');
      }
    }
    if (window.isNotEmpty) lines.add('적용 시간: $window');
    if (release.isNotEmpty) {
      lines.add(release);
    } else {
      final String until = _formatUntil(context.endsAt);
      if (until.isNotEmpty) lines.add(until);
    }
    final String headline = title.isNotEmpty
        ? '$appDisplayName 실행이 차단됐어요'
        : switch (context.source) {
            AppBlockSource.quickBlock => '$appDisplayName 빠른 차단 중',
            AppBlockSource.maintenance => '$appDisplayName 잠시 사용할 수 없어요',
            AppBlockSource.schedule => '$appDisplayName 스케줄 차단 중',
          };
    return (headline: headline, detail: lines.join('\n'));
  }

  static String _formatUntil(DateTime? endsAt) {
    if (endsAt == null) return '';
    final DateTime now = DateTime.now();
    final DateTime localEnd = endsAt.toLocal();
    if (!localEnd.isAfter(now)) return '';
    final Duration left = localEnd.difference(now);
    final String hm =
        '${localEnd.hour.toString().padLeft(2, '0')}:${localEnd.minute.toString().padLeft(2, '0')}';
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime endDay = DateTime(localEnd.year, localEnd.month, localEnd.day);
    final DateTime tomorrow = today.add(const Duration(days: 1));
    final String dayLabel = endDay == today
        ? '오늘'
        : endDay == tomorrow
        ? '내일'
        : '${localEnd.month.toString().padLeft(2, '0')}/${localEnd.day.toString().padLeft(2, '0')}';
    if (left.inHours >= 1) {
      return '해제 예상: $dayLabel $hm (${left.inHours}시간 ${left.inMinutes % 60}분 후)';
    }
    if (left.inMinutes >= 1) {
      return '해제 예상: $dayLabel $hm (${left.inMinutes}분 후)';
    }
    return '곧 해제 예정 ($dayLabel $hm)';
  }
}
