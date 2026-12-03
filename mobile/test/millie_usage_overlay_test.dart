import 'package:flutter_test/flutter_test.dart';
import 'package:six_clean_room/services/frontmost_app_channel.dart';
import 'package:six_clean_room/services/usage_quota_enforcer_service.dart';

void main() {
  test('exeFromSubject and hostFromSubject classify Windows app limits vs web hosts', () {
    expect(
      UsageQuotaEnforcerService.exeFromSubject('web|millie-desktop.exe'),
      'millie-desktop.exe',
    );
    expect(
      UsageQuotaEnforcerService.hostFromSubject('web|millie-desktop.exe'),
      isNull,
    );
    expect(
      UsageQuotaEnforcerService.exeFromSubject('app|win|aieducationalbook.exe|'),
      'aieducationalbook.exe',
    );
    expect(
      UsageQuotaEnforcerService.exeFromSubject('app|win|Millie-Desktop.EXE'),
      'millie-desktop.exe',
    );
    expect(
      UsageQuotaEnforcerService.exeFromSubject('web|youtube.com'),
      isNull,
    );
    expect(
      UsageQuotaEnforcerService.hostFromSubject('web|youtube.com'),
      'youtube.com',
    );
  });

  test('resolveReadingWebViewHostFromChain maps msedgewebview2 children back to Millie and AIEB', () {
    expect(
      FrontmostAppChannel.resolveReadingWebViewHostFromChain(
        'msedgewebview2.exe',
        const ['msedgewebview2.exe', 'millie-desktop.exe'],
      ),
      'millie-desktop.exe',
    );
    expect(
      FrontmostAppChannel.resolveReadingWebViewHostFromChain(
        'msedgewebview2.exe',
        const ['AiEducationalBook.exe'],
      ),
      'aieducationalbook.exe',
    );
    expect(
      FrontmostAppChannel.resolveReadingWebViewHostFromChain(
        'msedgewebview2.exe',
        const ['explorer.exe'],
      ),
      'msedgewebview2.exe',
    );
  });
}
