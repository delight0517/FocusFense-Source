import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/ai_chat_feedback_entry.dart';
import '../developer_hot_reload_profile.dart';

/// App-local append-only feedback inbox. It never makes network requests.
class AiChatFeedbackTodoStore {
  AiChatFeedbackTodoStore({required Directory localAppDataRoot})
    : _file = File(
        p.join(localAppDataRoot.path, 'VintagePomodoro', 'feedback', 'TODO.md'),
      );

  factory AiChatFeedbackTodoStore.forCurrentUser() {
    final String? local = Platform.environment['LOCALAPPDATA'];
    if (local == null || local.trim().isEmpty) {
      throw StateError('Windows LOCALAPPDATA is unavailable.');
    }
    final String productFolder = DeveloperHotReloadProfile.enabled
        ? 'VintagePomodoroDev'
        : 'VintagePomodoro';
    return AiChatFeedbackTodoStore(
      localAppDataRoot: Directory(p.join(local, productFolder, 'data-root')),
    );
  }

  final File _file;
  Future<void> _writeQueue = Future<void>.value();

  String get path => _file.path;

  Future<File> submit(AiChatFeedbackEntry entry) {
    final Completer<File> result = Completer<File>();
    _writeQueue = _writeQueue.catchError((Object _) {}).then((_) async {
      try {
        await _file.parent.create(recursive: true);
        final String marker = '<!-- feedback-id: ${entry.id} -->';
        if (await _file.exists() &&
            (await _file.readAsString()).contains(marker)) {
          result.complete(_file);
          return;
        }
        final RandomAccessFile output = await _file.open(mode: FileMode.append);
        try {
          final int length = await _file.length();
          if (length == 0) {
            await output.writeString(
              '# Vintage Pomodoro — local AI chat feedback\n\n',
            );
          } else {
            await output.writeString('\n');
          }
          await output.writeString(entry.toTodoMarkdown());
          await output.flush();
        } finally {
          await output.close();
        }
        result.complete(_file);
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }
}
