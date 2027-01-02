import 'package:duanju_app/switch_style.dart';
import 'package:duanju_app/ui/widgets/app_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('开关样式默认经典昼夜，未知值回退默认', () {
    expect(SwitchStyle.byName(null), SwitchStyle.classicDayNight);
    expect(SwitchStyle.byName('bogus'), SwitchStyle.classicDayNight);
    expect(SwitchStyle.byName('starryNeon'), SwitchStyle.starryNeon);
    expect(SwitchStyle.values.length, 13);
  });

  testWidgets('每种样式都能渲染且点击回调取反', (tester) async {
    for (final style in SwitchStyle.values) {
      var value = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: StatefulBuilder(
                builder: (context, setState) => AppSwitch(
                  value: value,
                  styleOverride: style,
                  onChanged: (v) => setState(() => value = v),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(AppSwitch));
      await tester.pump(const Duration(milliseconds: 400));
      expect(value, isTrue, reason: style.name);
      final size = tester.getSize(find.byType(AppSwitch));
      expect(size.width, 52, reason: style.name);
      expect(size.height, greaterThanOrEqualTo(32), reason: style.name);
    }
  });

  testWidgets('禁用时点击不回调', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(child: AppSwitch(value: true, onChanged: null)),
        ),
      ),
    );
    await tester.tap(find.byType(AppSwitch));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
