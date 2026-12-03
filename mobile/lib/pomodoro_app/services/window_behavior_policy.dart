/// Bounded, data-only behavior inputs that the installed app may hot-swap.
///
/// This contract deliberately describes policy values; it never loads or
/// executes Dart, native code, callbacks, expressions, or provider content.
class WindowBehaviorPolicy {
  const WindowBehaviorPolicy({
    this.blurReturnDelaySeconds = defaultBlurReturnDelaySeconds,
    this.preserveAiChatOnBlur = true,
  });

  static const int defaultBlurReturnDelaySeconds = 60;
  static const int minBlurReturnDelaySeconds = 1;
  static const int maxBlurReturnDelaySeconds = 300;

  final int blurReturnDelaySeconds;
  final bool preserveAiChatOnBlur;

  Duration get blurReturnDelay => Duration(seconds: blurReturnDelaySeconds);

  bool shouldPreserveAiChat({required bool aiChatVisible}) =>
      aiChatVisible && preserveAiChatOnBlur;

  Duration remainingBlurDelay({
    required DateTime blurredAt,
    required DateTime now,
  }) {
    final Duration remaining = blurReturnDelay - now.difference(blurredAt);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  factory WindowBehaviorPolicy.fromJson(Object? raw) {
    if (raw == null) return const WindowBehaviorPolicy();
    if (raw is! Map) {
      throw const FormatException('windowBehavior must be an object');
    }
    const allowed = <String>{'blurReturnDelaySeconds', 'preserveAiChatOnBlur'};
    if (raw.keys.any(
      (Object? key) => key is! String || !allowed.contains(key),
    )) {
      throw const FormatException('Unknown windowBehavior field');
    }

    final Object? rawDelay =
        raw['blurReturnDelaySeconds'] ?? defaultBlurReturnDelaySeconds;
    if (rawDelay is! int ||
        rawDelay < minBlurReturnDelaySeconds ||
        rawDelay > maxBlurReturnDelaySeconds) {
      throw const FormatException('Invalid blurReturnDelaySeconds');
    }
    final Object? rawAiProtection = raw['preserveAiChatOnBlur'] ?? true;
    if (rawAiProtection is! bool) {
      throw const FormatException('Invalid preserveAiChatOnBlur');
    }

    return WindowBehaviorPolicy(
      blurReturnDelaySeconds: rawDelay,
      preserveAiChatOnBlur: rawAiProtection,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'blurReturnDelaySeconds': blurReturnDelaySeconds,
    'preserveAiChatOnBlur': preserveAiChatOnBlur,
  };
}
