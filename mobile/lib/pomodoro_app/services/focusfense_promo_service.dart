import '../models/focusfense_promo_ledger.dart';
import 'settings_service.dart';

/// Local, date-scoped impression cap for the in-app FocusFense promotion.
/// A claim is serialized across widget instances so navigation or a rebuild
/// cannot exceed the three impressions allowed for one local calendar day.
class FocusFensePromoService {
  FocusFensePromoService._();
  static final FocusFensePromoService instance = FocusFensePromoService._();

  static const String _stateKey = 'focusfense_promo_impressions_v1';
  static const int dailyLimit = FocusFensePromoLedger.dailyLimit;
  Future<void> _queue = Future<void>.value();

  Future<bool> claimImpression({DateTime? now}) {
    final Future<bool> result = _queue.then(
      (_) => _claim(now ?? DateTime.now()),
    );
    _queue = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<bool> _claim(DateTime now) async {
    final String? raw = await SettingsService.instance.getString(_stateKey);
    final previous = FocusFensePromoLedger.decode(raw);
    if (raw != null && previous == null) return false;
    final ledger = (previous ?? const FocusFensePromoLedger(day: '', count: 0))
        .nextImpression(now);
    if (ledger == null) return false;
    await SettingsService.instance.setString(_stateKey, ledger.encode());
    return true;
  }
}
