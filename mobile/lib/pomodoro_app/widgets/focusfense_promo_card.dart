import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/focusfense_promo_service.dart';
import '../services/i18n_service.dart';
import '../theme/vintage_theme.dart';

/// Small companion-app promotion for users who want game/app limits alongside
/// Pomodoro. The link always resolves to the official latest Windows setup.
class FocusFensePromoCard extends StatefulWidget {
  const FocusFensePromoCard({super.key});

  @override
  State<FocusFensePromoCard> createState() => _FocusFensePromoCardState();
}

class _FocusFensePromoCardState extends State<FocusFensePromoCard> {
  bool _eligible = false;
  bool _dismissed = false;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _claimDailyImpression();
  }

  Future<void> _claimDailyImpression() async {
    bool eligible = false;
    try {
      eligible = await FocusFensePromoService.instance.claimImpression();
    } catch (_) {
      // Persistence errors fail closed; the promotion is optional.
    }
    if (!mounted || !eligible) return;
    setState(() => _eligible = true);
    _hideTimer = Timer(const Duration(seconds: 10), _dismiss);
  }

  void _dismiss() {
    _hideTimer?.cancel();
    _hideTimer = null;
    if (mounted) setState(() => _dismissed = true);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  static final Uri _downloadUri = Uri.parse(
    'https://github.com/delight0517/FocusFense-Downloads/releases/latest/download/FocusFense-Windows-Setup.exe',
  );

  Future<void> _openDownload(BuildContext context) async {
    final launched = await launchUrl(
      _downloadUri,
      mode: LaunchMode.externalApplication,
    );
    if (!launched && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            t(
              '다운로드 링크를 열지 못했어요. 인터넷 연결을 확인해 주세요.',
              'Could not open the download link. Check your internet connection.',
            ),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_eligible || _dismissed) return const SizedBox.shrink();
    final colors = context.vintage;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: colors.paper,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: colors.rule),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: colors.ink.withValues(alpha: 0.045),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: colors.bg2,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.shield_moon_outlined, color: colors.brass2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    t(
                      'FocusFense로 게임 시간도 지켜요',
                      'Protect game time with FocusFense',
                    ),
                    style: TextStyle(
                      color: colors.ink,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    t(
                      '앱·사이트 차단과 게임 시간 제한을 함께 관리해 보세요.',
                      'Manage app and site blocking plus game time limits.',
                    ),
                    style: TextStyle(color: colors.inkSoft, fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.icon(
                      onPressed: () => _openDownload(context),
                      icon: const Icon(Icons.download_rounded, size: 17),
                      label: Text(t('FocusFense 다운로드', 'Download FocusFense')),
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.brass,
                        foregroundColor: colors.paper,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              onPressed: _dismiss,
              tooltip: t('오늘은 닫기', 'Dismiss this impression'),
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              icon: Icon(Icons.close, color: colors.inkSoft),
            ),
          ],
        ),
      ),
    );
  }
}
