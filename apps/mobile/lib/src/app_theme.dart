import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _themeModePreferenceKey = 'fluxdown.themeMode';

Future<ThemeMode> loadMobileThemeMode() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    return switch (preferences.getString(_themeModePreferenceKey)) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  } catch (_) {
    // 作者: long。外观偏好读取失败不能阻止启动，未设置或旧值均跟随系统。
    return ThemeMode.system;
  }
}

Future<void> saveMobileThemeMode(ThemeMode mode) async {
  final preferences = await SharedPreferences.getInstance();
  if (!await preferences.setString(_themeModePreferenceKey, mode.name)) {
    throw StateError('Theme preference could not be saved');
  }
}

// 作者: long
// 两种明暗模式共用语义层级；保持常规字重，用字号与表面色差区分信息，避免浅色硬编码侵入深色弹层。
ThemeData fluxDownTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final page = Color(dark ? 0xff111214 : 0xfff2f3f7);
  final card = Color(dark ? 0xff1d1e22 : 0xfffcfcfe);
  final block = Color(dark ? 0xff292a30 : 0xffe9ebf1);
  final primary = Color(dark ? 0xff9bc2ff : 0xff0066cc);
  final ink = Color(dark ? 0xfff4f4f6 : 0xff1c1d22);
  final muted = Color(dark ? 0xffb9bbc5 : 0xff626570);
  final scheme =
      ColorScheme.fromSeed(
        seedColor: const Color(0xff007aff),
        brightness: brightness,
      ).copyWith(
        primary: primary,
        onPrimary: Color(dark ? 0xff003063 : 0xffffffff),
        primaryContainer: Color(dark ? 0xff263c5b : 0xffe3edff),
        onPrimaryContainer: primary,
        secondaryContainer: block,
        onSecondaryContainer: muted,
        surface: card,
        surfaceContainerLowest: page,
        surfaceContainerLow: card,
        surfaceContainer: block,
        surfaceContainerHigh: block,
        surfaceContainerHighest: Color(dark ? 0xff35363e : 0xffe1e4eb),
        onSurface: ink,
        onSurfaceVariant: muted,
        outline: Color(dark ? 0xff777a87 : 0xff8a8e9b),
        outlineVariant: Color(dark ? 0xff393c45 : 0xffdfe2e9),
        error: Color(dark ? 0xffffb4ab : 0xffb3261e),
        surfaceTint: Colors.transparent,
      );
  TextStyle type(double size, double height, [Color? color]) => TextStyle(
    fontSize: size,
    height: height,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    color: color ?? ink,
  );
  final fieldShape = OutlineInputBorder(
    borderRadius: BorderRadius.circular(16),
    borderSide: BorderSide.none,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: page,
    textTheme: TextTheme(
      headlineSmall: type(24, 1.25),
      titleLarge: type(22, 1.3),
      titleMedium: type(17, 1.3),
      titleSmall: type(15, 1.35),
      bodyLarge: type(16, 1.4),
      bodyMedium: type(14, 1.4),
      bodySmall: type(12, 1.4, muted),
      labelLarge: type(14, 1.3),
      labelMedium: type(12, 1.3),
      labelSmall: type(11, 1.3, muted),
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: page,
      foregroundColor: ink,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleTextStyle: type(20, 1.3),
      centerTitle: false,
      systemOverlayStyle: dark
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
    ),
    cardTheme: CardThemeData(
      color: card,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: card,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: card,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: card,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      textStyle: type(14, 1.4),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: block,
      border: fieldShape,
      enabledBorder: fieldShape,
      focusedBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: primary, width: 1.4),
      ),
      errorBorder: fieldShape.copyWith(
        borderSide: BorderSide(color: scheme.error),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      labelStyle: type(13, 1.3, muted),
      hintStyle: type(14, 1.3, muted),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 46),
        shape: const StadiumBorder(),
        textStyle: type(14, 1.3),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(64, 44),
        shape: const StadiumBorder(),
        side: BorderSide(color: scheme.outlineVariant),
        textStyle: type(14, 1.3),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 44),
        textStyle: type(14, 1.3),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(44, 44),
        iconSize: 21,
      ),
    ),
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 0.5,
      space: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: primary,
      foregroundColor: scheme.onPrimary,
      elevation: 2,
      highlightElevation: 4,
      shape: const CircleBorder(),
    ),
  );
}
