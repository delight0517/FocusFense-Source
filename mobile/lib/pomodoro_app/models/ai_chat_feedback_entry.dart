import 'package:uuid/uuid.dart';

/// A user-authored feedback item with optional, explicitly selected context.
class AiChatFeedbackEntry {
  AiChatFeedbackEntry({
    String? id,
    required this.createdAt,
    required this.feedback,
    this.conversation,
    this.changeSummary,
  }) : id = id ?? const Uuid().v4();

  final String id;
  final DateTime createdAt;
  final String feedback;
  final String? conversation;
  final String? changeSummary;

  bool get hasContext =>
      (conversation?.trim().isNotEmpty ?? false) ||
      (changeSummary?.trim().isNotEmpty ?? false);

  String toTodoMarkdown() {
    final StringBuffer buffer = StringBuffer()
      ..writeln(
        '## [ ] AI chat feedback — ${createdAt.toLocal().toIso8601String()}',
      )
      ..writeln()
      ..writeln('<!-- feedback-id: $id -->')
      ..writeln('**App:** Vintage Pomodoro')
      ..writeln()
      ..writeln('**Feedback / improvement request**')
      ..writeln()
      ..writeln(_asBlockquote(feedback.trim()));
    final String? changes = changeSummary?.trim();
    if (changes != null && changes.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('**Conversation-related changes (provided by the app)**')
        ..writeln()
        ..writeln(_asBlockquote(changes));
    }
    final String? transcript = conversation?.trim();
    if (transcript != null && transcript.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('**Attached conversation (selected and reviewed by user)**')
        ..writeln()
        ..writeln(_asBlockquote(transcript));
    }
    buffer.writeln();
    return buffer.toString();
  }

  static String _asBlockquote(String value) =>
      value.split('\n').map((String line) => '> $line').join('\n');
}
