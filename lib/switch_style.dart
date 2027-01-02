import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';

/// 全 App 开关样式：设置→外观→界面与语言→开关样式里自选，
/// 选一种全 App 生效。默认 U 经典昼夜（用户 2026-12-22 选定）。
enum SwitchStyle {
  native('原生样式'),
  elastic('弹性回弹'),
  shine('光泽扫过'),
  iconMorph('图标变化'),
  liquid('液体拉伸'),
  classicDayNight('经典昼夜'),
  sunriseSunset('日出日落'),
  weatherDayNight('天气昼夜'),
  minimalDayNight('极简昼夜'),
  glassJelly('玻璃果冻'),
  starryNeon('星空霓虹'),
  press3d('3D 按压'),
  auroraLiquid('极光液体');

  const SwitchStyle(this._label);
  final String _label;
  String get label => tr(_label);

  static SwitchStyle byName(Object? name) =>
      values.where((style) => style.name == name).firstOrNull ??
      SwitchStyle.classicDayNight;
}

final switchStyle = ValueNotifier<SwitchStyle>(SwitchStyle.classicDayNight);

Future<void> saveSwitchStyle(SwitchStyle style) async {
  switchStyle.value = style;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('switchStyle', style.name);
  } catch (_) {}
}

Future<void> loadSwitchStyle() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    switchStyle.value = SwitchStyle.byName(prefs.getString('switchStyle'));
  } catch (_) {}
}
