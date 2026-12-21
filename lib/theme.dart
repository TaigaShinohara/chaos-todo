// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// アート方針 0.1 の色と形。性格の説明は docs/ART_DIRECTION.md。
///
/// 濃さの比は 2026-12-15 に計算した。
/// 墨と紙 約14.9、注記と紙 約6.5、白と糸 約9.9。どれも 4.5 を超える。

const kBg = Color(0xFFF3EEE4);
const kInk = Color(0xFF1F1A16);
const kMuted = Color(0xFF5C534A);
const kAccent = Color(0xFF1A4A46);
const kCardBg = Color(0xFFE6DDD0);
const kWaitFill = Color(0xFFFFFCF7);
const kGhostFill = Color(0xFFF7F3EA);

/// 終わった玉は紙の面。糸色や緑で分けない（方針 0.1 の改訂）。
const kDoneFill = Color(0xFFF7F3EA);

const kWellRadius = 28.0;
const kScrapRadius = 20.0;
const kScreenPad = 20.0;

ThemeData chaosTheme({String? fontFamily}) {
  final scheme = ColorScheme(
    brightness: Brightness.light,
    primary: kAccent,
    onPrimary: Colors.white,
    secondary: kAccent,
    onSecondary: Colors.white,
    error: kInk,
    onError: kBg,
    surface: kBg,
    onSurface: kInk,
  );
  return ThemeData(
    useMaterial3: true,
    fontFamily: fontFamily,
    scaffoldBackgroundColor: kBg,
    colorScheme: scheme,
    textTheme: TextTheme(
      bodyLarge: TextStyle(
        fontFamily: fontFamily,
        color: kInk,
        fontSize: 17,
        height: 1.35,
      ),
      bodyMedium: TextStyle(
        fontFamily: fontFamily,
        color: kInk,
        fontSize: 16,
        height: 1.35,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 48),
        backgroundColor: kAccent,
        foregroundColor: Colors.white,
        disabledBackgroundColor: kCardBg,
        disabledForegroundColor: kMuted,
        textStyle: TextStyle(
          fontFamily: fontFamily,
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        // 静かな操作は墨。糸色は次の玉と強いボタンだけに残す。
        foregroundColor: kInk,
        minimumSize: const Size(64, 48),
        textStyle: TextStyle(
          fontFamily: fontFamily,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(48, 48),
        foregroundColor: kAccent,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: kBg,
      iconTheme: const WidgetStatePropertyAll(IconThemeData(color: kAccent)),
      indicatorColor: const Color(0xFFD5E4E1),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontFamily: fontFamily,
          fontSize: 13,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected ? kInk : kMuted,
        );
      }),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: kBg,
      foregroundColor: kInk,
      systemOverlayStyle: SystemUiOverlayStyle(
        statusBarColor: Color(0x00000000),
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
        systemNavigationBarColor: kBg,
        systemNavigationBarIconBrightness: Brightness.dark,
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: kInk,
      contentTextStyle: TextStyle(color: kBg, fontSize: 15),
      actionTextColor: kBg,
    ),
  );
}
