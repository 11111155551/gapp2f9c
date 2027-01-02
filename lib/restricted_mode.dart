import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 限制级开关：默认关，只显示红果；打开后才能看限制级
/// 模块、动漫和漫画。设置里切换，持久保存。
final restrictedEnabled = ValueNotifier<bool>(false);

Future<void> saveRestrictedEnabled(bool v) async {
  restrictedEnabled.value = v;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('restrictedEnabled', v);
  } catch (_) {}
}
