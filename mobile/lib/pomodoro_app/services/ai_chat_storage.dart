import 'settings_service.dart';

/// Narrow persistence boundary for chat history, model choice and composer
/// drafts. Chat UI tests can substitute isolated storage without opening the
/// user's SQLite profile.
abstract interface class AiChatStorage {
  Future<String?> getString(String key);
  Future<void> setString(String key, String value);
}

class SettingsAiChatStorage implements AiChatStorage {
  const SettingsAiChatStorage();

  @override
  Future<String?> getString(String key) =>
      SettingsService.instance.getString(key);

  @override
  Future<void> setString(String key, String value) =>
      SettingsService.instance.setString(key, value);
}
