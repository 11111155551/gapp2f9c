import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../content_translation.dart';
import '../../dock_preferences.dart';
import '../../local_store.dart';
import '../../page_animation.dart';
import '../../switch_style.dart';
import '../../theme_color.dart';
import '../app_scope.dart';
import '../sections/section_switcher.dart';
import '../shell/navigation_dock.dart';
import '../widgets/app_switch.dart';
import '../widgets/slider_tile.dart';
import '../theme/app_theme.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import 'settings_rows.dart';
import 'translation_tile.dart';

Map<String, String> get themeModes => {
  'light': tr('浅色'),
  'dark': tr('深色'),
  'system': tr('跟随系统'),
};

Map<String, String> get displayModes => {
  'auto': tr('自动识别设备'),
  'television': tr('电视'),
  'phone': tr('手机'),
  'pad': tr('平板'),
  'window': tr('窗口'),
};

Map<String, String> get availableDisplayModes => {
  for (final MapEntry(:key, :value) in displayModes.entries)
    if (desktopPlatform || key != 'window') key: value,
};

String platformDisplayMode(String mode) =>
    mode == 'window' && !desktopPlatform ? 'pad' : mode;

String _languageLabel(String key) =>
    key == 'system' ? tr(appLanguages[key]!) : appLanguages[key]!;

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key, required this.store});
  final LocalStore store;

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final following = scope.systemColorAvailable && store.followSystemColor;
    final colors = Theme.of(context).colorScheme;
    final theme = _Section(
      title: tr('主题模式'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            spacing: 10,
            children: [
              for (final mode in themeModes.entries)
                Expanded(
                  child: _Choice(
                    label: mode.value,
                    selected: mode.key == store.themeMode,
                    onTap: () => saveSetting(
                      context,
                      () => store.setThemeMode(mode.key),
                    ),
                    preview: _ModePreview(mode.key),
                  ),
                ),
            ],
          ),
        ),
        SwitchTile(
          title: tr('纯黑深色'),
          subtitle: tr('深色模式背景改为纯黑，适合 OLED'),
          value: store.pureBlack,
          onChanged: (value) =>
              saveSetting(context, () => store.setPureBlack(value)),
        ),
      ],
    );
    final palette = _Section(
      title: tr('主题色'),
      children: [
        SettingsTile(
          icon: Icons.auto_awesome_outlined,
          title: tr('跟随系统取色'),
          subtitle: scope.systemColorAvailable ? null : tr('本机不支持，使用预设色板'),
          enabled: scope.systemColorAvailable,
          trailing: Icon(
            following ? Icons.check_circle_rounded : Icons.circle_outlined,
            color: following ? colors.primary : colors.outline,
          ),
          onTap: scope.systemColorAvailable
              ? () =>
                    saveSetting(context, () => store.setFollowSystemColor(true))
              : null,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
          child: LayoutBuilder(
            builder: (context, box) {
              final columns = box.maxWidth >= 600
                  ? 8
                  : box.maxWidth >= 256
                  ? 4
                  : 2;
              const gap = 6.0;
              final diameter = (box.maxWidth / columns * .5).clamp(34.0, 54.0);
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final color in ThemeColor.values)
                    SizedBox(
                      width: (box.maxWidth - gap * (columns - 1)) / columns,
                      child: _Choice(
                        label: color.label,
                        selected: !following && store.themeColor == color,
                        onTap: () => saveSetting(
                          context,
                          () => store.setThemeColor(color, usePreset: true),
                        ),
                        preview: Container(
                          width: diameter,
                          height: diameter,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(color.seed),
                            border: Border.all(color: colors.outlineVariant),
                          ),
                          child: !following && store.themeColor == color
                              ? Icon(
                                  Icons.check_rounded,
                                  color:
                                      ThemeData.estimateBrightnessForColor(
                                            Color(color.seed),
                                          ) ==
                                          Brightness.dark
                                      ? Colors.white
                                      : Colors.black,
                                )
                              : null,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
    final dock = AppScope.formFactorOf(context) == FormFactor.phone
        ? _DockSection(store: store)
        : null;
    final interface = _Section(
      title: tr('界面与语言'),
      children: [
        ValueTile(
          title: tr('语言'),
          options: {
            for (final key in appLanguages.keys) key: _languageLabel(key),
          },
          value: store.language,
          onChanged: (value) =>
              saveSetting(context, () => store.setLanguage(value)),
        ),
        if (englishActive && ContentTranslation.supported)
          TranslationTile(store: store),
        ValueTile(
          title: tr('界面模式'),
          options: availableDisplayModes,
          value: platformDisplayMode(store.displayMode),
          onChanged: (value) =>
              saveSetting(context, () => store.setDisplayMode(value)),
        ),
        ValueListenableBuilder<SwitchStyle>(
          valueListenable: switchStyle,
          builder: (context, style, _) => SettingsTile(
            title: tr('开关样式'),
            subtitle: tr('全 App 开关外观，默认经典昼夜'),
            value: style.label,
            onTap: () => _chooseSwitchStyle(context),
          ),
        ),
        ValueTile(
          title: tr('页面动画'),
          options: {for (final mode in PageAnimation.values) mode: mode.label},
          value: store.pageAnimation,
          onChanged: (value) =>
              saveSetting(context, () => store.setPageAnimation(value)),
        ),
      ],
    );
    final content = _Section(
      title: tr('页面内容'),
      children: [
        SwitchTile(
          title: tr('发现页横幅'),
          subtitle: tr('显示继续观看与今日推荐'),
          value: store.exploreBanner,
          onChanged: (value) =>
              saveSetting(context, () => store.setExploreBanner(value)),
        ),
        if (AppScope.formFactorOf(context) == FormFactor.window)
          SwitchTile(
            title: tr('窗口使用侧栏导航'),
            value: store.desktopSidebar,
            onChanged: (value) =>
                saveSetting(context, () => store.setDesktopSidebar(value)),
          ),
        if (!scope.television) ...[
          ValueListenableBuilder<bool>(
            valueListenable: mergeFavorites,
            builder: (context, merged, _) => SwitchTile(
              title: tr('收藏合并'),
              subtitle: tr('打开后红果收藏并入收藏，红果导航消失'),
              value: merged,
              onChanged: saveMergeFavorites,
            ),
          ),
          ValueListenableBuilder<int>(
            valueListenable: moduleColumns,
            builder: (context, columns, _) => ValueTile<int>(
              title: tr('模块每排'),
              subtitle: tr('模块页横向一排显示几个'),
              options: {2: tr('2 个'), 3: tr('3 个')},
              value: columns,
              onChanged: saveModuleColumns,
            ),
          ),
          SwitchTile(
            title: tr('底栏显示历史'),
            subtitle: tr('关闭后仍可在「我的」查看'),
            value: store.historyTab,
            onChanged: (value) =>
                saveSetting(context, () => store.setHistoryTab(value)),
          ),
        ] else
          SwitchTile(
            title: tr('搜索字母键盘'),
            subtitle: tr('按拼音首字母搜，关闭时用系统输入法'),
            value: store.televisionKeyboard,
            onChanged: (value) =>
                saveSetting(context, () => store.setTelevisionKeyboard(value)),
          ),
      ],
    );
    final background = _Section(
      title: tr('自定义背景'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: ValueListenableBuilder<String?>(
            valueListenable: customBackgroundPath,
            builder: (context, bgPath, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    height: 120,
                    child: bgPath == null
                        ? ColoredBox(
                            color: colors.surfaceContainerHighest.withValues(
                              alpha: capsuleAlpha,
                            ),
                            child: Center(child: Text(tr('未设置背景图片'))),
                          )
                        : Image.file(
                            File(bgPath),
                            key: ValueKey(bgPath),
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => ColoredBox(
                              color: colors.surfaceContainerHighest.withValues(
                                alpha: capsuleAlpha,
                              ),
                              child: Center(child: Text(tr('背景图片读不到'))),
                            ),
                          ),
                  ),
                ),
                Row(
                  spacing: 10,
                  children: [
                    Expanded(
                      child: FilledButton.tonal(
                        onPressed: () => saveSetting(context, () async {
                          final file = await FilePicker.pickFile(
                            type: FileType.image,
                          );
                          final source = file?.path;
                          if (source == null) return;
                          final dir = await getApplicationSupportDirectory();
                          final dest = path.join(
                            dir.path,
                            'custom_background_${DateTime.now().millisecondsSinceEpoch}${path.extension(source)}',
                          );
                          await File(source).copy(dest);
                          await saveCustomBackground(dest);
                        }),
                        child: Text(tr('选择背景图片')),
                      ),
                    ),
                    if (bgPath != null)
                      OutlinedButton(
                        onPressed: () => saveCustomBackground(null),
                        child: Text(tr('移除背景')),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: ValueListenableBuilder<double>(
            valueListenable: backgroundMaskClarity,
            builder: (context, clarity, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(tr('蒙版清晰度'))),
                    Text('${(clarity * 100).round()}%'),
                  ],
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 6,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 12,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 20,
                    ),
                  ),
                  child: Slider(
                    value: clarity,
                    divisions: 20,
                    label: '${(clarity * 100).round()}%',
                    onChanged: (v) => backgroundMaskClarity.value = v,
                    onChangeEnd: saveBackgroundMaskClarity,
                  ),
                ),
                Text(
                  tr('往右滑背景越清晰、蒙版越淡；往左滑蒙版越重、字越清楚'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, box) {
        final gap = (box.maxWidth * .016).clamp(12.0, 32.0);
        if (box.maxWidth < 920) {
          return Column(
            spacing: gap,
            children: [theme, palette, ?dock, background, interface, content],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: gap,
          children: [
            Expanded(
              flex: 6,
              child: Column(spacing: gap, children: [theme, palette, ?dock]),
            ),
            Expanded(
              flex: 5,
              child: Column(
                spacing: gap,
                children: [background, interface, content],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(6, 4, 6, 0),
        child: Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleMedium),
        ),
      ),
      GroupCard(children: children),
    ],
  );
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.preview,
    required this.onTap,
  });
  final String label;
  final bool selected;
  final Widget preview;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: FocusRing(
        radius: AppRadius.item,
        child: Material(
          color: selected
              ? colors.primary.withValues(alpha: .18)
              : Colors.transparent,
          animationDuration: Duration.zero,
          shape: smoothShape(AppRadius.item, side: BorderSide.none),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 10),
              child: Column(
                spacing: 8,
                children: [
                  preview,
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: selected
                          ? colors.primary
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ModePreview extends StatelessWidget {
  const _ModePreview(this.mode);
  final String mode;

  @override
  Widget build(BuildContext context) {
    const light = Color(0xffedf1f7);
    const dark = Color(0xff20232a);
    return LayoutBuilder(
      builder: (context, box) => Container(
        height: (box.maxWidth * .46).clamp(54.0, 120.0),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              mode == 'dark' ? dark : light,
              mode == 'light' ? light : dark,
            ],
            stops: const [.5, .5],
          ),
        ),
        child: CircleAvatar(
          radius: 19,
          backgroundColor: mode == 'dark' ? light : dark,
          foregroundColor: mode == 'dark' ? dark : light,
          child: Icon(switch (mode) {
            'light' => Icons.light_mode_outlined,
            'dark' => Icons.dark_mode_outlined,
            _ => Icons.brightness_auto_outlined,
          }, size: 22),
        ),
      ),
    );
  }
}

class _DockSection extends StatefulWidget {
  const _DockSection({required this.store});

  final LocalStore store;

  @override
  State<_DockSection> createState() => _DockSectionState();
}

class _DockSectionState extends State<_DockSection> {
  int _previewIndex = 0;
  double? _draftOpacity;

  void _save(DockPreferences next) {
    saveSetting(context, () => widget.store.setDockPreferences(next));
  }

  Widget _materials(DockPreferences prefs) {
    final floating = prefs.style == DockStyle.floating;
    Widget option(DockMaterial material, String label) => _MaterialButton(
      label: label,
      selected: prefs.material == material,
      onTap: () {
        setState(() => _draftOpacity = null);
        _save(prefs.copyWith(material: material));
      },
    );
    const gap = 8.0;
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: option(DockMaterial.solid, tr('纯色'))),
            const SizedBox(width: gap),
            Expanded(child: option(DockMaterial.frosted, tr('磨砂'))),
            if (floating) ...[
              const SizedBox(width: gap),
              Expanded(
                child: option(DockMaterial.liquidGlass, tr('液态玻璃')),
              ),
            ],
          ],
        ),
        if (floating) ...[
          const SizedBox(height: gap),
          Row(
            children: [
              Expanded(child: option(DockMaterial.clearGlass, tr('清透玻璃'))),
              const SizedBox(width: gap),
              Expanded(
                child: option(DockMaterial.particleDots, tr('点阵粒子')),
              ),
              const Spacer(),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final prefs = widget.store.dockPreferences;
    if (_draftOpacity != null && (_draftOpacity! - prefs.opacity).abs() < .001) {
      _draftOpacity = null;
    }
    final previewPrefs = _draftOpacity == null
        ? prefs
        : prefs.withOpacity(_draftOpacity!);
    final destinations = [
      NavigationDestination(
        icon: const Icon(Icons.home_outlined),
        selectedIcon: const Icon(Icons.home_rounded),
        label: tr('首页'),
      ),
      NavigationDestination(
        icon: const Icon(Icons.bookmark_border_rounded),
        selectedIcon: const Icon(Icons.bookmark_rounded),
        label: tr('红果'),
      ),
      if (widget.store.historyTab)
        NavigationDestination(
          icon: const Icon(Icons.history_rounded),
          selectedIcon: const Icon(Icons.history_rounded),
          label: tr('历史'),
        ),
      NavigationDestination(
        icon: const Icon(Icons.person_outline_rounded),
        selectedIcon: const Icon(Icons.person_rounded),
        label: tr('我的'),
      ),
    ];
    final selectedIndex = _previewIndex.clamp(0, destinations.length - 1);

    return _Section(
      title: tr('底栏'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: _DockPreview(
            preferences: previewPrefs,
            destinations: destinations,
            selectedIndex: selectedIndex,
            onSelected: (index) => setState(() => _previewIndex = index),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Row(
            spacing: 10,
            children: [
              Expanded(
                child: _Choice(
                  label: tr('悬浮'),
                  selected: prefs.style == DockStyle.floating,
                  onTap: () => _save(prefs.copyWith(style: DockStyle.floating)),
                  preview: const _DockStylePreview(DockStyle.floating),
                ),
              ),
              Expanded(
                child: _Choice(
                  label: tr('传统'),
                  selected: prefs.style == DockStyle.classic,
                  onTap: () => _save(prefs.copyWith(style: DockStyle.classic)),
                  preview: const _DockStylePreview(DockStyle.classic),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
          child: _materials(prefs),
        ),
        SliderTile(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          title: tr('不透明度'),
          value: prefs.opacity,
          min: dockOpacityMin,
          max: dockOpacityMax,
          divisions: 80,
          label: (value) => '${(value * 100).round()}%',
          onPreview: (value) => setState(() => _draftOpacity = value ?? _draftOpacity),
          onChanged: (value) => _save(prefs.withOpacity(value)),
        ),
        SwitchTile(
          title: tr('滚动时自动收起底栏'),
          subtitle: tr('向下浏览列表时自动隐藏底栏，关闭后始终固定'),
          value: prefs.autoHide,
          onChanged: (value) => _save(prefs.copyWith(autoHide: value)),
        ),
      ],
    );
  }
}

class _DockPreview extends StatelessWidget {
  const _DockPreview({
    required this.preferences,
    required this.destinations,
    required this.selectedIndex,
    required this.onSelected,
  });

  final DockPreferences preferences;
  final List<NavigationDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final cards = [
      (
        const [Color(0xFFFF7A59), Color(0xFFFFB26B)],
        const [Color(0xFF8E3B2E), Color(0xFFB85B3F)],
      ),
      (
        const [Color(0xFF4E89FF), Color(0xFF7FD6FF)],
        const [Color(0xFF284980), Color(0xFF3E6BA3)],
      ),
      (
        const [Color(0xFF56C596), Color(0xFFA7E9AF)],
        const [Color(0xFF29664E), Color(0xFF3B8568)],
      ),
      (
        const [Color(0xFFB36BFF), Color(0xFFFF8EC7)],
        const [Color(0xFF5C338A), Color(0xFF85446C)],
      ),
    ];

    return Container(
      height: 116,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                for (final palette in cards)
                  Expanded(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(10),
                        ),
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: dark ? palette.$2 : palette.$1,
                        ),
                      ),
                      child: Align(
                        alignment: const Alignment(0, .25),
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 10),
                          height: 8,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: .35),
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: NavigationDock(
              preview: true,
              preferences: preferences,
              selectedIndex: selectedIndex,
              onSelected: onSelected,
              destinations: destinations,
            ),
          ),
        ],
      ),
    );
  }
}

class _DockStylePreview extends StatelessWidget {
  const _DockStylePreview(this.style);

  final DockStyle style;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final classic = style == DockStyle.classic;
    return Container(
      height: 54,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: classic
              ? EdgeInsets.zero
              : const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Container(
            height: 14,
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: .28),
              borderRadius: classic ? null : BorderRadius.circular(999),
              border: classic
                  ? Border(
                      top: BorderSide(
                        color: colors.primary.withValues(alpha: .55),
                        width: 1,
                      ),
                    )
                  : Border.all(color: colors.primary.withValues(alpha: .55)),
            ),
          ),
        ),
      ),
    );
  }
}

class _MaterialButton extends StatelessWidget {
  const _MaterialButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: FocusRing(
        radius: AppRadius.item,
        child: Material(
          color: selected
              ? colors.accentOn(colors.surfaceContainer)
              : colors.surfaceContainerLow,
          animationDuration: Duration.zero,
          shape: smoothShape(
            AppRadius.item,
            side: BorderSide(
              color: selected ? colors.primary : colors.outlineVariant,
              width: selected ? 1.5 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: selected ? colors.primary : colors.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _chooseSwitchStyle(BuildContext context) async {
  final selected = await showDialog<SwitchStyle>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(tr('开关样式')),
      children: [
        for (final style in SwitchStyle.values)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            title: Text(style.label),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 10,
              children: [
                IgnorePointer(
                  child: AppSwitch(
                    value: true,
                    onChanged: (_) {},
                    styleOverride: style,
                  ),
                ),
                Icon(
                  style == switchStyle.value
                      ? Icons.check_rounded
                      : Icons.circle_outlined,
                  color: style == switchStyle.value
                      ? Theme.of(context).colorScheme.primary
                      : Theme.of(context).colorScheme.outlineVariant,
                ),
              ],
            ),
            onTap: () => Navigator.pop(context, style),
          ),
      ],
    ),
  );
  if (selected != null && selected != switchStyle.value) {
    await saveSwitchStyle(selected);
  }
}
