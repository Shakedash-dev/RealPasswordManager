import 'package:material_ui/material_ui.dart';

/// RPM visual language: a hardware token's confirm display.
/// White ground, committed cobalt, red only for destruction. See docs/DESIGN.md.
abstract final class Rpm {
  static const cobalt = Color(0xFF2D4BF0);
  static const cobaltDeep = Color(0xFF1B2FB0);
  static const cobaltTint = Color(0xFFE7EBFF);
  static const cobaltNight = Color(0xFF18204A);
  static const ink = Color(0xFF0E1116);
  static const night = Color(0xFF0E1116);
  static const nightSurface = Color(0xFF181C24);
  static const paper = Color(0xFFFFFFFF);
  static const mist = Color(0xFFF3F4F7);
  static const red = Color(0xFFD7343A);
  static const green = Color(0xFF1E8A52);
  static const grey = Color(0xFF6B7280);

  // Fonts ship in this package, so their family names carry its prefix.
  static const display = 'packages/rpm_ui/RedHatDisplay';
  static const text = 'packages/rpm_ui/RedHatText';
  static const mono = 'packages/rpm_ui/RedHatMono';

  static TextStyle w(
    String family,
    double size,
    double weight, {
    double? height,
    double? spacing,
    Color? color,
  }) => TextStyle(
    fontFamily: family,
    fontSize: size,
    fontWeight: FontWeight.values[((weight / 100).round() - 1).clamp(0, 8)],
    fontVariations: [FontVariation('wght', weight)],
    height: height,
    letterSpacing: spacing,
    color: color,
  );

  /// Big numerals for match codes and TOTP-like readouts.
  static TextStyle code(double size, {Color? color}) =>
      w(mono, size, 600, height: 1, spacing: size * 0.08, color: color);

  static ThemeData theme(Brightness b) {
    final dark = b == Brightness.dark;
    final scheme = ColorScheme(
      brightness: b,
      primary: dark ? const Color(0xFF7D90FF) : cobalt,
      onPrimary: dark ? night : paper,
      primaryContainer: dark ? cobaltNight : cobaltTint,
      onPrimaryContainer: dark ? const Color(0xFFDDE2FF) : cobaltDeep,
      secondary: dark ? const Color(0xFFB8C0D8) : const Color(0xFF3B4256),
      onSecondary: dark ? night : paper,
      error: dark ? const Color(0xFFFF6B6F) : red,
      onError: dark ? night : paper,
      surface: dark ? night : paper,
      onSurface: dark ? const Color(0xFFEEF1F6) : ink,
      surfaceContainerHighest: dark ? nightSurface : mist,
      outline: dark ? const Color(0xFF5A6070) : const Color(0xFFB4B9C4),
      outlineVariant: dark ? const Color(0xFF2A2F3A) : const Color(0xFFE3E5EA),
    );
    final on = scheme.onSurface;
    final textTheme = TextTheme(
      displaySmall: w(display, 40, 800, height: 1.05, spacing: -0.8, color: on),
      headlineMedium: w(
        display,
        30,
        800,
        height: 1.08,
        spacing: -0.6,
        color: on,
      ),
      headlineSmall: w(display, 24, 750, height: 1.1, spacing: -0.4, color: on),
      titleLarge: w(display, 20, 700, height: 1.2, color: on),
      titleMedium: w(text, 16, 600, height: 1.3, color: on),
      titleSmall: w(text, 14, 600, height: 1.3, color: on),
      bodyLarge: w(text, 16, 400, height: 1.45, color: on),
      bodyMedium: w(text, 15, 400, height: 1.45, color: on),
      bodySmall: w(
        text,
        13,
        400,
        height: 1.4,
        color: dark ? const Color(0xFFA4AAB8) : grey,
      ),
      labelLarge: w(text, 16, 600, color: on),
      labelMedium: w(text, 13, 600, color: on),
      labelSmall: w(text, 13, 500, color: on),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      textTheme: textTheme,
      fontFamily: text,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: on,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: textTheme.titleLarge,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(64, 56),
          textStyle: textTheme.labelLarge,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(64, 56),
          textStyle: textTheme.labelLarge,
          foregroundColor: on,
          side: BorderSide(color: scheme.outline, width: 1.5),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      listTileTheme: ListTileThemeData(
        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2),
        titleTextStyle: textTheme.titleMedium,
        subtitleTextStyle: textTheme.bodySmall,
        iconColor: scheme.secondary,
      ),
      dividerTheme: DividerThemeData(color: scheme.outlineVariant, space: 1),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        elevation: 0,
        focusElevation: 0,
        hoverElevation: 0,
        highlightElevation: 0,
        extendedTextStyle: textTheme.labelLarge,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          textStyle: WidgetStatePropertyAll(textTheme.labelMedium),
          visualDensity: VisualDensity.compact,
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 6),
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected)
                ? scheme.primaryContainer
                : null,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected)
                ? scheme.onPrimaryContainer
                : on,
          ),
          side: WidgetStatePropertyAll(
            BorderSide(color: scheme.outlineVariant),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        hintStyle: textTheme.bodyLarge?.copyWith(color: scheme.outline),
      ),
      chipTheme: ChipThemeData(
        selectedColor: scheme.primaryContainer,
        checkmarkColor: scheme.onPrimaryContainer,
        labelStyle: textTheme.labelMedium,
        secondaryLabelStyle: textTheme.labelMedium?.copyWith(
          color: scheme.onPrimaryContainer,
        ),
        side: BorderSide(color: scheme.outlineVariant),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? scheme.onPrimary : null,
        ),
      ),
    );
  }
}
