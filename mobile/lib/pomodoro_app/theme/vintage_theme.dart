import 'package:flutter/material.dart';
import '../services/presentation_module_service.dart';

/// Vintage color tokens translated from BLUEPRINT.md's CSS palette.
class VintageColors {
  const VintageColors({
    required this.bg,
    required this.bg2,
    required this.paper,
    required this.ink,
    required this.inkSoft,
    required this.rule,
    required this.brass,
    required this.brass2,
    required this.breakRed,
    required this.breakRed2,
    required this.focusGreen,
  });

  final Color bg;
  final Color bg2;
  final Color paper;
  final Color ink;
  final Color inkSoft;
  final Color rule;
  final Color brass;
  final Color brass2;
  final Color breakRed;
  final Color breakRed2;
  final Color focusGreen;

  VintageColors withOverrides(Map<String, String> tokens) {
    Color read(String key, Color fallback) => tokens[key] == null
        ? fallback
        : Color(0xFF000000 | int.parse(tokens[key]!.substring(1), radix: 16));
    return VintageColors(
      bg: read('bg', bg),
      bg2: read('bg2', bg2),
      paper: read('paper', paper),
      ink: read('ink', ink),
      inkSoft: read('inkSoft', inkSoft),
      rule: read('rule', rule),
      brass: read('brass', brass),
      brass2: read('brass2', brass2),
      breakRed: read('breakRed', breakRed),
      breakRed2: read('breakRed2', breakRed2),
      focusGreen: read('focusGreen', focusGreen),
    );
  }

  // Revised per user feedback: the original palette read as "too yellow /
  // stuffy / slow". These tokens desaturate bg/bg2/rule toward a crisper
  // aged-paper white and demote brass to a thin accent (never a large
  // fill) while keeping the vintage identity (serif headings, brass
  // accents, paper-card texture).
  static const VintageColors light = VintageColors(
    bg: Color(0xFFEEEAE0),
    bg2: Color(0xFFE3DDCC),
    paper: Color(0xFFFAF9F4),
    ink: Color(0xFF332A20),
    inkSoft: Color(0xFF6F6759),
    rule: Color(0xFFDCD6C4),
    brass: Color(0xFF9C7A45),
    brass2: Color(0xFF7D5F34),
    // Brightened per user feedback ("밝은 기분 좋은 붉은색") — the old deep
    // maroon (#7A2E2E) read as heavy/gloomy for a full-screen lock. This is
    // a cheerful, saturated coral-red instead, still warm enough to pair
    // with the vintage paper/brass palette.
    breakRed: Color(0xFFE2503E),
    breakRed2: Color(0xFFC7392A),
    focusGreen: Color(0xFF4F6350),
  );

  static const VintageColors dark = VintageColors(
    bg: Color(0xFF221D16),
    bg2: Color(0xFF2A2419),
    paper: Color(0xFF282219),
    ink: Color(0xFFE9E2D0),
    inkSoft: Color(0xFFAFA692),
    rule: Color(0xFF453D2E),
    brass: Color(0xFFC79A5E),
    brass2: Color(0xFFDBAE73),
    breakRed: Color(0xFFFF7259),
    breakRed2: Color(0xFFE2503E),
    focusGreen: Color(0xFF869E82),
  );
}

const List<String> kSerifFallback = <String>['Georgia', 'Times New Roman'];
const String kMonoFont = 'Courier New';

class VintageTheme {
  static ThemeData get light =>
      forModule(PresentationModuleService.instance, Brightness.light);
  static ThemeData get dark =>
      forModule(PresentationModuleService.instance, Brightness.dark);

  static ThemeData forModule(
    PresentationModuleService module,
    Brightness brightness,
  ) {
    final c = brightness == Brightness.dark
        ? VintageColors.dark.withOverrides(module.pack.dark)
        : VintageColors.light.withOverrides(module.pack.light);
    final ColorScheme scheme = ColorScheme(
      brightness: brightness,
      primary: c.brass,
      onPrimary: c.paper,
      secondary: c.focusGreen,
      onSecondary: c.paper,
      error: c.breakRed,
      onError: c.paper,
      surface: c.paper,
      onSurface: c.ink,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: c.bg,
      fontFamily: module.serifFont,
      visualDensity: VisualDensity(
        horizontal: module.pack.density,
        vertical: module.pack.density,
      ),
      fontFamilyFallback: kSerifFallback,
      textTheme: ThemeData(brightness: brightness).textTheme.apply(
        bodyColor: c.ink,
        displayColor: c.ink,
        fontFamily: module.serifFont,
      ),
      dividerColor: c.rule,
      extensions: <ThemeExtension<dynamic>>[
        VintageThemeExt(c),
        VintageTypographyExt(serif: module.serifFont, mono: module.monoFont),
      ],
    );
  }
}

class VintageTypographyExt extends ThemeExtension<VintageTypographyExt> {
  const VintageTypographyExt({required this.serif, required this.mono});
  final String serif;
  final String mono;
  @override
  VintageTypographyExt copyWith({String? serif, String? mono}) =>
      VintageTypographyExt(serif: serif ?? this.serif, mono: mono ?? this.mono);
  @override
  VintageTypographyExt lerp(
    ThemeExtension<VintageTypographyExt>? other,
    double t,
  ) => t >= 0.5 && other is VintageTypographyExt ? other : this;
}

/// Access the raw vintage token set from anywhere via
/// `Theme.of(context).extension<VintageThemeExt>()!.colors`.
class VintageThemeExt extends ThemeExtension<VintageThemeExt> {
  const VintageThemeExt(this.colors);
  final VintageColors colors;

  @override
  VintageThemeExt copyWith({VintageColors? colors}) =>
      VintageThemeExt(colors ?? this.colors);

  @override
  VintageThemeExt lerp(ThemeExtension<VintageThemeExt>? other, double t) {
    if (other is! VintageThemeExt) return this;
    return t < 0.5 ? this : other;
  }
}

extension VintageContext on BuildContext {
  VintageColors get vintage =>
      Theme.of(this).extension<VintageThemeExt>()!.colors;
  String get vintageSerifFont =>
      Theme.of(this).extension<VintageTypographyExt>()?.serif ?? 'Georgia';
  String get vintageMonoFont =>
      Theme.of(this).extension<VintageTypographyExt>()?.mono ?? kMonoFont;
}
