import 'package:flutter/material.dart';

/// Central design tokens from DESIGN.md (Stringers style `scarlet-dock`).
/// Normal iOS look: neutral system surfaces, one restrained accent.
/// No rainbow / aurora / decorative gradients anywhere in chrome.
/// 2.0.27 去无用代码：只保留实际被引用的 token（此前整套
/// ground/field/ink/panel 等从未被用，全删）。
abstract final class StringersTokens {
  static const lightGround = Color(0xFFFFFFFF);
  static const lightHairline = Color(0xFFE8EBEE);
  static const darkPanel = Color(0xFF13171B);
  static const darkHairline = Color(0xFF23282E);

  // The single accent, small doses only.
  static const accent = Color(0xFFF43E37);

  // iOS continuous radii (project override of the card's tight corners)
  static const radiusThumb = 10.0;

  static Color hairline(Brightness b) =>
      b == Brightness.dark ? darkHairline : lightHairline;
}
