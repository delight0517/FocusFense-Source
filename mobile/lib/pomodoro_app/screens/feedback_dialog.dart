import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:uuid/uuid.dart';

import '../services/cloud_account_service.dart';
import '../services/mac_sync_service.dart';

Future<void> showPomodoroFeedbackDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _PomodoroFeedbackDialog(),
);

class _PomodoroFeedbackDialog extends StatefulWidget {
  const _PomodoroFeedbackDialog();
  @override
  State<_PomodoroFeedbackDialog> createState() => _PomodoroFeedbackDialogState();
}

class _PomodoroFeedbackDialogState extends State<_PomodoroFeedbackDialog> {
  final TextEditingController _message = TextEditingController();
  final CloudAccountService _cloud = CloudAccountService.instance;
  String _kind = 'other';
  Uint8List? _image;
  bool _consent = false;
  bool _sending = false;
  String _status = '';
  String _quota = '로그인 상태 확인 중…';
  bool _developer = false;

  @override
  void initState() {
    super.initState();
    _loadQuota();
  }

  @override
  void dispose() {
    _message.dispose();
    super.dispose();
  }

  Future<void> _loadQuota() async {
    try {
      final String deviceId = await MacSyncService.instance.deviceId;
      final Map<String, Object?> result = await _cloud.fetchFeedbackQuota(deviceId);
      if (!mounted) return;
      _developer = result['isDeveloper'] == true || result['unlimited'] == true;
      setState(() => _quota = _developer
          ? 'delight0517 관리자 계정 · 개발자 우선(P0)으로 즉시 전달'
          : result['ok'] == true
              ? '오늘 ${result['remainingToday'] ?? 0}/${result['limit'] ?? 0}회 남음'
              : '로그인하면 관리자 우선 처리와 제출 한도를 확인할 수 있어요.');
    } catch (_) {
      if (mounted) setState(() => _quota = '피드백 한도를 확인할 수 없어요.');
    }
  }

  Future<void> _pickImage() async {
    final FilePickerResult? result = await FilePicker.pickFiles(
      type: FileType.image, withData: true, allowMultiple: false,
    );
    final Uint8List? bytes = result?.files.single.bytes;
    if (bytes == null) return;
    try {
      final img.Image? decoded = img.decodeImage(bytes);
      if (decoded == null) throw const FormatException('image');
      final img.Image resized = decoded.width > 1600 || decoded.height > 1600
          ? img.copyResize(decoded, width: decoded.width >= decoded.height ? 1600 : null,
              height: decoded.height > decoded.width ? 1600 : null)
          : decoded;
      final Uint8List jpg = Uint8List.fromList(img.encodeJpg(resized, quality: 78));
      if (jpg.length > 2 * 1024 * 1024) throw const FormatException('large');
      setState(() { _image = jpg; _status = ''; });
    } catch (_) {
      setState(() => _status = '이미지를 압축할 수 없거나 너무 커요. 다른 이미지를 선택해 주세요.');
    }
  }

  Future<void> _submit() async {
    final String text = _message.text.trim();
    if (!_consent || (text.isEmpty && _image == null)) return;
    setState(() { _sending = true; _status = '전송 중…'; });
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      final String deviceId = await MacSyncService.instance.deviceId;
      final Map<String, Object?> result = await _cloud.submitFeedback(<String, Object?>{
        'clientSubmissionId': const Uuid().v4(),
        'appId': 'pomodoro_desktop', 'appName': 'Auto Pomodoro',
        'appVersion': '${info.version}+${info.buildNumber}', 'platform': 'windows',
        'kind': _kind, 'message': text,
        'attachedImages': _image == null ? <String>[] : <String>['data:image/jpeg;base64,${base64Encode(_image!)}'],
        'deviceId': deviceId, 'diagnosticSummary': <String, Object?>{'source': 'auto_pomodoro_settings'},
      });
      if (!mounted) return;
      if (result['ok'] == true && result['id'] != null) {
        setState(() {
          _status = result['scheduled'] == true ? '접수됨 · ${result['id']}'
              : _developer ? '관리자 우선 피드백(P0) 접수됨 · ${result['id']}' : '피드백 접수됨 · ${result['id']}';
          _message.clear(); _image = null; _consent = false;
        });
        _loadQuota();
      } else {
        setState(() => _status = '전송하지 못했어요. 연결을 확인한 뒤 다시 시도해 주세요.');
      }
    } catch (_) {
      if (mounted) setState(() => _status = '전송하지 못했어요. 잠시 후 다시 시도해 주세요.');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Auto Pomodoro 피드백'),
    content: SizedBox(width: 460, child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: <Widget>[
        Text(_quota), const SizedBox(height: 12),
        DropdownButtonFormField<String>(initialValue: _kind, decoration: const InputDecoration(labelText: '종류'),
          items: const <DropdownMenuItem<String>>[
            DropdownMenuItem(value: 'complaint', child: Text('불편해요')),
            DropdownMenuItem(value: 'bug', child: Text('오작동')),
            DropdownMenuItem(value: 'feature_request', child: Text('아이디어')),
            DropdownMenuItem(value: 'misinterpretation', child: Text('잘못 이해했어요')),
            DropdownMenuItem(value: 'other', child: Text('기타')),
          ], onChanged: (String? value) { if (value != null) setState(() => _kind = value); }),
        const SizedBox(height: 12),
        TextField(controller: _message, maxLength: 2000, maxLines: 5,
          decoration: const InputDecoration(labelText: '내용', hintText: '불편한 점이나 원하는 기능을 적어 주세요.'),
          onChanged: (_) => setState(() {})),
        Row(children: <Widget>[
          OutlinedButton.icon(onPressed: _pickImage, icon: const Icon(Icons.image), label: const Text('사진·스크린샷 첨부')),
          if (_image != null) IconButton(tooltip: '첨부 삭제', onPressed: () => setState(() => _image = null), icon: const Icon(Icons.close)),
        ]),
        if (_image != null) Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Image.memory(_image!, height: 130, fit: BoxFit.contain)),
        CheckboxListTile(contentPadding: EdgeInsets.zero, value: _consent, onChanged: (bool? value) => setState(() => _consent = value == true),
          title: const Text('작성 내용, 앱 버전 및 선택한 이미지를 Brainwire 피드백 인박스로 보내는 데 동의합니다.', style: TextStyle(fontSize: 12))),
        if (_status.isNotEmpty) Text(_status, style: Theme.of(context).textTheme.bodySmall),
      ],
    ))),
    actions: <Widget>[
      TextButton(onPressed: _sending ? null : () => Navigator.pop(context), child: const Text('닫기')),
      FilledButton(onPressed: _sending || !_consent || (_message.text.trim().isEmpty && _image == null) ? null : _submit, child: const Text('동의하고 보내기')),
    ],
  );
}
