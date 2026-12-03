import 'dart:io';

import 'package:flutter/material.dart';

import '../models/ai_chat_feedback_entry.dart';
import '../services/i18n_service.dart';
import '../services/ai_chat_feedback_todo_store.dart';

/// Small opt-in feedback affordance for an AI conversation.
///
/// The caller supplies already available conversation/change evidence. This
/// widget never calls an AI provider and includes neither attachment until
/// the user selects it in the dialog.
class AiChatFeedbackButton extends StatelessWidget {
  const AiChatFeedbackButton({
    super.key,
    required this.conversationEntries,
    required this.changeSummary,
    this.store,
    this.onSaved,
    this.compact = true,
  });

  final List<Map<String, String>> conversationEntries;
  final String changeSummary;
  final AiChatFeedbackTodoStore? store;
  final ValueChanged<String>? onSaved;
  final bool compact;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: t('피드백을 로컬 TODO에 저장', 'Save feedback to local TODO'),
    visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
    icon: const Icon(Icons.feedback_outlined),
    onPressed: () => _open(context),
  );

  Future<void> _open(BuildContext context) async {
    final File? file = await showDialog<File>(
      context: context,
      builder: (BuildContext context) => _FeedbackDialog(
        conversation: _formatConversation(conversationEntries),
        changeSummary: changeSummary,
        onSubmit: (AiChatFeedbackEntry entry) =>
            (store ?? AiChatFeedbackTodoStore.forCurrentUser()).submit(entry),
      ),
    );
    if (file == null || !context.mounted) return;
    onSaved?.call(file.path);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${t('피드백을 로컬 TODO에 저장했습니다', 'Saved feedback to local TODO')}: ${file.path}',
        ),
      ),
    );
  }

  static String _formatConversation(
    List<Map<String, String>> entries,
  ) => entries
      .where((Map<String, String> entry) {
        final String role = entry['role']?.trim() ?? '';
        final String text = entry['content']?.trim() ?? '';
        return (role == 'user' || role == 'assistant') && text.isNotEmpty;
      })
      .map(
        (Map<String, String> entry) =>
            '${entry['role'] == 'user' ? '사용자' : 'AI'}: ${entry['content']!.trim()}',
      )
      .join('\n\n');
}

class _FeedbackDialog extends StatefulWidget {
  const _FeedbackDialog({
    required this.conversation,
    required this.changeSummary,
    required this.onSubmit,
  });

  final String conversation;
  final String changeSummary;
  final Future<File> Function(AiChatFeedbackEntry) onSubmit;

  @override
  State<_FeedbackDialog> createState() => _FeedbackDialogState();
}

class _FeedbackDialogState extends State<_FeedbackDialog> {
  late final TextEditingController _feedback = TextEditingController();
  late final TextEditingController _conversation = TextEditingController(
    text: widget.conversation,
  );
  late final TextEditingController _changes = TextEditingController(
    text: widget.changeSummary,
  );
  bool _attachConversation = false;
  bool _attachChanges = false;
  bool _showPreview = true;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _feedback.dispose();
    _conversation.dispose();
    _changes.dispose();
    super.dispose();
  }

  AiChatFeedbackEntry _entry() => AiChatFeedbackEntry(
    createdAt: DateTime.now(),
    feedback: _feedback.text,
    conversation: _attachConversation ? _conversation.text : null,
    changeSummary: _attachChanges ? _changes.text : null,
  );

  Future<void> _submit() async {
    if (_saving || _feedback.text.trim().isEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final File file = await widget.onSubmit(_entry());
      if (mounted) Navigator.of(context).pop(file);
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error =
              '${t('저장하지 못했습니다. 입력 내용은 유지됩니다. 다시 시도해 주세요.', 'Could not save. Your text is kept; please retry.')} ($error)';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('피드백 보내기', 'Send feedback')),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              t(
                '개선 의견을 적고, TODO에 첨부할 대화 맥락을 선택하세요.',
                'Write an improvement suggestion and choose the context to attach to the TODO.',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _feedback,
              minLines: 2,
              maxLines: 5,
              decoration: InputDecoration(
                labelText: t('피드백 / 개선안', 'Feedback / improvement'),
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _attachConversation,
              title: Text(
                t(
                  '현재 대화 첨부 (${widget.conversation.length}자)',
                  'Attach current conversation (${widget.conversation.length} chars)',
                ),
              ),
              subtitle: Text(
                t(
                  '선택하면 아래 미리보기 내용을 함께 저장합니다.',
                  'When selected, the preview below is saved with the feedback.',
                ),
              ),
              onChanged: (bool? value) =>
                  setState(() => _attachConversation = value ?? false),
            ),
            if (_attachConversation)
              TextField(
                controller: _conversation,
                minLines: 3,
                maxLines: 7,
                decoration: InputDecoration(
                  labelText: t(
                    '첨부할 대화 (편집/삭제 가능)',
                    'Conversation to attach (editable)',
                  ),
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() {}),
              ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _attachChanges,
              title: Text(
                t('대화로 인해 바뀐 사항 첨부', 'Attach changes made from this conversation'),
              ),
              subtitle: Text(
                t(
                  '앱이 전달한 변경 근거만 포함합니다.',
                  'Only change evidence supplied by the app is included.',
                ),
              ),
              onChanged: widget.changeSummary.trim().isEmpty
                  ? null
                  : (bool? value) =>
                        setState(() => _attachChanges = value ?? false),
            ),
            if (_attachChanges)
              TextField(
                controller: _changes,
                minLines: 2,
                maxLines: 5,
                decoration: InputDecoration(
                  labelText: t('변경 사항 요약 (편집 가능)', 'Change summary (editable)'),
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() {}),
              ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => setState(() => _showPreview = !_showPreview),
              icon: Icon(
                _showPreview ? Icons.visibility_off : Icons.visibility,
              ),
              label: Text(
                _showPreview
                    ? t('미리보기 숨기기', 'Hide preview')
                    : t('저장 내용 미리보기', 'Preview saved content'),
              ),
            ),
            if (_showPreview)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: SelectableText(
                    _preview(),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(t('취소', 'Cancel')),
      ),
      FilledButton.icon(
        onPressed: _feedback.text.trim().isEmpty || _saving ? null : _submit,
        icon: _saving
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.save_outlined),
        label: Text(
          _saving ? t('저장 중…', 'Saving…') : t('로컬 TODO에 저장', 'Save to local TODO'),
        ),
      ),
    ],
  );

  String _preview() {
    final List<String> pieces = <String>[_feedback.text.trim()];
    if (_attachChanges && _changes.text.trim().isNotEmpty) {
      pieces.add('변경 사항:\n${_changes.text.trim()}');
    }
    if (_attachConversation && _conversation.text.trim().isNotEmpty) {
      pieces.add('대화:\n${_conversation.text.trim()}');
    }
    return pieces.join('\n\n');
  }
}
