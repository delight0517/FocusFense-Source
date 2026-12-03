/// Best-effort "which genre tag does this app usually mean" guesses, keyed
/// by a lowercase substring of the executable name. Only used the first
/// time a given app is seen (see `SessionRepository.autoTagFromApp`) to
/// seed an editable `app_tag_rules` row — the user can rename or disable it
/// afterwards, so a wrong/missing guess here is a minor inconvenience, not
/// a data-integrity issue.
///
/// Deliberately excludes generic multi-purpose apps (browsers, file
/// explorers, terminals used for many things) where a genre can't be
/// inferred from the process name alone — those get a rule with `tag: null`
/// so they're tracked but not auto-tagged until the user decides.
const Map<String, String> kAppTagGuesses = <String, String>{
  'code.exe': '코딩',
  'code - insiders.exe': '코딩',
  'devenv.exe': '코딩',
  'pycharm64.exe': '코딩',
  'pycharm.exe': '코딩',
  'idea64.exe': '코딩',
  'idea.exe': '코딩',
  'webstorm64.exe': '코딩',
  'clion64.exe': '코딩',
  'rider64.exe': '코딩',
  'sublime_text.exe': '코딩',
  'atom.exe': '코딩',
  'android studio64.exe': '코딩',
  // User-specified override (2026-07-23): Claude is used for AI app
  // development here, not general coding — distinct enough from the
  // catch-all "코딩" tag to warrant its own bucket.
  'claude.exe': 'AI 앱 개발',
  'cursor.exe': '코딩',
  'notion.exe': '공부',
  'obsidian.exe': '공부',
  'anki.exe': '공부',
  'goodnotes.exe': '공부',
  'onenote.exe': '공부',
  'acrobat.exe': '독서',
  'kindle.exe': '독서',
  'excel.exe': '업무',
  'winword.exe': '업무',
  'powerpnt.exe': '업무',
  'outlook.exe': '업무',
  'teams.exe': '업무',
  'slack.exe': '업무',
  'photoshop.exe': '디자인',
  'illustrator.exe': '디자인',
  'figma.exe': '디자인',
  'premiere pro.exe': '편집',
  'aftereffects.exe': '편집',
  'davinci resolve.exe': '편집',
};

/// Returns a guessed genre tag for [appExe] (case-insensitive, matched by
/// substring so e.g. `Code.exe` and `Code - Insiders.exe` both hit), or
/// null if this app has no known mapping.
String? guessTagForApp(String appExe) {
  final String lower = appExe.toLowerCase();
  for (final MapEntry<String, String> e in kAppTagGuesses.entries) {
    if (lower.contains(e.key)) return e.value;
  }
  return null;
}

/// Windows shell/system processes that show up as "foreground app" all the
/// time (switching windows, opening Start, a login-screen input helper...)
/// but were never a meaningful "app the user is using" in the first place —
/// see the 로그 tab's "오늘 많이 쓴 앱" strip, 2026-08-04 user request
/// ("explorer 같이 앱으로 카운팅하기 어려운 것들도 존재해"). Filtered out of that
/// list by default, on top of whatever the user adds to their own ignore
/// list (see [isAppIgnored]/[SettingsService.kIgnoredAppsCsv]) — this
/// default set can't be un-hidden per-app, since none of these are ever a
/// meaningful "genre" to tag time against.
const Set<String> kDefaultIgnoredSystemApps = <String>{
  'explorer.exe',
  'searchhost.exe',
  'searchapp.exe',
  'shellexperiencehost.exe',
  'applicationframehost.exe',
  'textinputhost.exe',
  'startmenuexperiencehost.exe',
  'dwm.exe',
  'lockapp.exe',
  'sihost.exe',
  'ctfmon.exe',
  'widgets.exe',
  'systemsettings.exe',
  'gamebar.exe',
  'gamebarftserver.exe',
  'peopleexperiencehost.exe',
  'runtimebroker.exe',
};
