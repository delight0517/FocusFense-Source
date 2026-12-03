import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../pomodoro_app/services/cloud_account_service.dart';
import '../theme/app_colors.dart';

/// FocusFence 홈 화면에 내 원정대 캐릭터 상태와 '게임 플레이 하기' 버튼을 제공하는 카드.
class ExpeditionStatusHomeCard extends StatefulWidget {
  const ExpeditionStatusHomeCard({super.key});

  @override
  State<ExpeditionStatusHomeCard> createState() =>
      _ExpeditionStatusHomeCardState();
}

class _ExpeditionStatusHomeCardState extends State<ExpeditionStatusHomeCard> {
  Map<String, dynamic>? _live;
  Map<String, dynamic>? _fileState;
  String? _status;
  bool _busy = false;
  bool _boundLocked = false;
  bool _permanentlyLocked = false;
  int _remainingChanges = 3;
  String? _boundRobloxId;
  String? _boundRobloxName;
  String? _detectedRobloxId;
  String? _detectedRobloxName;

  static const String _cloudBase =
      'https://desktop-expedition-sync.rogan2534.workers.dev';
  static const String _placeId = '87849381901583';

  String get _localAppData =>
      Platform.environment['LOCALAPPDATA'] ?? r'C:\Users\delig\AppData\Local';

  String get _legacyAccountUid =>
      (Platform.environment['USERNAME'] ?? '').trim();

  String? get _blueCloudAccessToken =>
      CloudAccountService.instance.expeditionLinkAccessToken;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<Map<String, dynamic>?> _httpJson(
    String method,
    Uri uri, {
    Map<String, dynamic>? body,
    String? blueCloudAccessToken,
  }) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1800);
    try {
      final HttpClientRequest req = await client.openUrl(method, uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'FocusFence/1.0');
      if (blueCloudAccessToken != null && blueCloudAccessToken.isNotEmpty) {
        req.headers.set('X-BlueCloud-Token', blueCloudAccessToken);
      }
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final HttpClientResponse resp = await req.close();
      final String raw = await utf8.decodeStream(resp);
      final dynamic decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        decoded['_statusCode'] = resp.statusCode;
        return decoded;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _refresh() async {
    final Map<String, dynamic>? live = await _httpJson(
      'GET',
      Uri.parse('http://127.0.0.1:17375/api/expedition/status'),
    );
    final String? accessToken = _blueCloudAccessToken;
    final Map<String, dynamic>? bindInfo = accessToken == null
        ? null
        : await _httpJson(
            'GET',
            Uri.parse('$_cloudBase/api/roblox/v2/bind-status'),
            blueCloudAccessToken: accessToken,
          );
    Map<String, dynamic>? fs;
    try {
      final File f =
          File('$_localAppData\\DesktopExpedition\\expedition_state.json');
      if (await f.exists()) {
        fs = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _live = live != null && live['_statusCode'] == 200 ? live : null;
      _fileState = fs;
      if (accessToken == null) {
        _status = '게임 계정 연동에는 FocusFence의 BlueCloud 로그인이 필요합니다.';
      } else if (bindInfo?['_statusCode'] == 401) {
        _status = 'BlueCloud 로그인이 만료됐습니다. 앱에서 다시 로그인해 주세요.';
      } else if (bindInfo == null) {
        _status = '게임 계정 연동 서버에 연결하지 못했습니다. 잠시 후 다시 확인해 주세요.';
      }
      if (bindInfo != null && bindInfo['linked'] == true) {
        _boundLocked = true;
        _boundRobloxId = bindInfo['roblox_user_id']?.toString();
        _boundRobloxName = bindInfo['roblox_username']?.toString();
        _permanentlyLocked = bindInfo['permanently_locked'] == true;
        _remainingChanges =
            (bindInfo['remaining_changes'] as num?)?.toInt() ?? 3;
      }
    });
    if (!_boundLocked) {
      await _detectLocalRobloxPreview();
    }
  }

  Future<void> _detectLocalRobloxPreview() async {
    if (_boundLocked) return;
    final Map<String, dynamic>? res = await _httpJson(
      'GET',
      Uri.parse('http://127.0.0.1:17375/api/roblox/detect-local'),
    );
    if (!mounted) return;
    setState(() {
      if (res != null && res['detected'] == true) {
        _detectedRobloxId = res['roblox_user_id']?.toString();
        _detectedRobloxName = res['roblox_username']?.toString();
      } else {
        _detectedRobloxId = null;
        _detectedRobloxName = null;
      }
    });
  }

  Future<void> _autoBindFromRobloxClient({bool silent = false}) async {
    if (_boundLocked) return;
    final String? accessToken = _blueCloudAccessToken;
    if (accessToken == null) {
      if (mounted) setState(() => _status = '먼저 FocusFence에서 BlueCloud 계정으로 로그인해 주세요.');
      return;
    }
    if (!silent && mounted) setState(() => _busy = true);
    final Map<String, dynamic>? res = await _httpJson(
      'POST',
      Uri.parse('http://127.0.0.1:17375/api/roblox/auto-bind'),
      body: <String, dynamic>{
        'blue_cloud_access_token': accessToken,
        'legacy_blue_cloud_uid': _legacyAccountUid,
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res != null && res['ok'] == true) {
        _boundLocked = true;
        _boundRobloxId = res['roblox_user_id']?.toString();
        _boundRobloxName = res['roblox_username']?.toString();
        _permanentlyLocked = res['permanently_locked'] == true;
        _remainingChanges = (res['remaining_changes'] as num?)?.toInt() ?? 3;
        _status = '로블록스 로그인 감지 -> 1:1 연동 완료!';
      } else if (!silent) {
        _status = res?['detail']?.toString() ?? '로블록스를 켜고 로그인하면 자동 연동됩니다.';
      }
    });
  }

  Future<void> _changeRobloxAccount() async {
    if (_permanentlyLocked || _remainingChanges <= 0) return;
    final String? accessToken = _blueCloudAccessToken;
    if (accessToken == null) {
      setState(() => _status = '먼저 FocusFence에서 BlueCloud 계정으로 로그인해 주세요.');
      return;
    }
    setState(() => _busy = true);
    final Map<String, dynamic>? res = await _httpJson(
      'POST',
      Uri.parse('http://127.0.0.1:17375/api/roblox/auto-change'),
      body: <String, dynamic>{
        'blue_cloud_access_token': accessToken,
        'legacy_blue_cloud_uid': _legacyAccountUid,
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res != null && res['ok'] == true) {
        _boundLocked = true;
        _boundRobloxId = res['roblox_user_id']?.toString();
        _boundRobloxName = res['roblox_username']?.toString();
        _permanentlyLocked = res['permanently_locked'] == true;
        _remainingChanges = (res['remaining_changes'] as num?)?.toInt() ?? 0;
        _status = _permanentlyLocked
            ? '새 계정으로 변경 완료 (이전 계정은 뉴비로 초기화, 변경 3/3회 소진 → 영구 고정됨)'
            : '새 계정으로 변경 완료! (이전 계정은 뉴비로 초기화 · 남은 변경 $_remainingChanges회)';
      } else {
        _status = res?['detail']?.toString() ?? '새 로블록스 계정으로 로그인한 뒤 다시 시도하세요.';
      }
    });
  }

  Future<void> _launchExpedition({bool arena = false}) async {
    const String launcher =
        r'C:\Users\delig\Desktop\app dev\DesktopExpedition\launch_expedition.py';
    try {
      await Process.start(
        'pythonw',
        <String>[launcher, if (arena) '--arena'],
        mode: ProcessStartMode.detached,
      );
      setState(
        () => _status = arena ? '16비트 전장·캠프 창을 열었습니다.' : '16비트 원정대 도크를 열었습니다.',
      );
    } catch (e) {
      setState(() => _status = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final Map<String, dynamic>? exp =
        _fileState?['expedition'] as Map<String, dynamic>?;
    final Map<String, dynamic>? wallet =
        exp?['wallet'] as Map<String, dynamic>?;
    final Map<String, dynamic>? party =
        exp?['party'] as Map<String, dynamic>?;

    final List<dynamic>? liveParty = _live?['party'] as List<dynamic>?;
    final String partyText = liveParty != null
        ? liveParty.join(' · ')
        : (party == null
            ? '검사 · 총잡이 · 수도승'
            : '${party['vanguard']} · ${party['main']} · ${party['support']}');
    final int silverMin = (_live?['silver_minutes_remaining'] as num?)?.toInt() ??
        (wallet?['silver_minutes_remaining'] as num?)?.toInt() ??
        180;
    final int goldGems = (_live?['golden_gems'] as num?)?.toInt() ??
        (wallet?['golden_gems'] as num?)?.toInt() ??
        0;
    final int goldShards = (_live?['golden_shards'] as num?)?.toInt() ??
        (wallet?['golden_shards'] as num?)?.toInt() ??
        0;
    final String wave = _live?['wave']?.toString() ?? '오늘의 원정 웨이브';
    final num power = (_live?['party_power'] as num?) ?? 89;
    final int winPct = (((_live?['win_probability'] as num?) ?? 0.6) * 100).round();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Icon(Icons.shield_moon_outlined, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '데스크톱 원정대 · 내 캐릭터 상태',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: AppColors.ink,
                        ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.refresh, size: 18),
                  onPressed: _refresh,
                  tooltip: '상태 새로고침',
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '⚔️ 3인 파티: $partyText\n'
              '🌊 현재 웨이브: $wave  |  전투력 ${power.toStringAsFixed(1)} (예상 승률 $winPct%)\n'
              '💎 은색 보석 ${silverMin}m  |  ✨ 황금 보석 $goldGems개 (조각 $goldShards/4)',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppColors.ink,
                    height: 1.5,
                    fontSize: 13,
                  ),
            ),
            const SizedBox(height: 10),
            if (_boundLocked)
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _permanentlyLocked
                          ? '🔒 영구 고정됨: $_boundRobloxName (ID: $_boundRobloxId · 변경 3/3회 소진)'
                          : '🔒 1:1 Roblox 연동됨: $_boundRobloxName (ID: $_boundRobloxId · 남은 변경 $_remainingChanges/3회)',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: AppColors.muted,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  if (!_permanentlyLocked) ...<Widget>[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _busy ? null : _changeRobloxAccount,
                      child: Text('계정 변경 (남은 $_remainingChanges회)'),
                    ),
                  ],
                ],
              )
            else
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _detectedRobloxId != null
                          ? '감지된 Roblox 계정: $_detectedRobloxName (ID: $_detectedRobloxId) — 원하는 계정이 맞으면 확정해 주세요.'
                          : '로블록스를 켜고 원하는 계정으로 로그인한 뒤 버튼을 눌러 1:1 연동을 확정하세요.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.muted),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _busy ? null : () => _autoBindFromRobloxClient(silent: false),
                    child: Text(_detectedRobloxId != null ? '이 계정으로 1:1 연동 확정' : '계정 감지 · 연동'),
                  ),
                ],
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: () => launchUrl(
                    Uri.parse('roblox://experiences/start?placeId=$_placeId'),
                    mode: LaunchMode.externalApplication,
                  ),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('게임 플레이 하기 (로블록스)'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _launchExpedition(arena: false),
                  icon: const Icon(Icons.videogame_asset_outlined, size: 16),
                  label: const Text('16비트 도크 열기'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _launchExpedition(arena: true),
                  icon: const Icon(Icons.shield_outlined, size: 16),
                  label: const Text('전장·캠프 열기'),
                ),
                OutlinedButton.icon(
                  onPressed: () => launchUrl(
                    Uri.parse('https://desktop-expedition-sync.rogan2534.workers.dev/guide'),
                    mode: LaunchMode.externalApplication,
                  ),
                  icon: const Icon(Icons.menu_book_outlined, size: 16),
                  label: const Text('공식 가이드'),
                ),
              ],
            ),
            if (_status != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _status!,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: AppColors.muted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
