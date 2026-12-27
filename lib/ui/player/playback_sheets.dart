import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../media_controls.dart';
import '../../playback_preferences.dart';
import '../../playback_session.dart';
import '../../playback_skip.dart';
import '../app_scope.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../v3/v3_tokens.dart';
import 'cast_page.dart';
import 'custom_speed_slider.dart';
import 'danmaku_settings.dart';

(Color, ThemeData)? _darkPlayerTheme;
(Color, ThemeData)? _darkTvPlayerTheme;

ThemeData playerTheme(BuildContext context, {bool television = false}) {
  final theme = Theme.of(context);
  if (theme.brightness == Brightness.dark) return theme;
  final seed = theme.colorScheme.primary;
  final cached = television ? _darkTvPlayerTheme : _darkPlayerTheme;
  if (cached case (final cachedSeed, final dark) when cachedSeed == seed) {
    return dark;
  }
  final dark = AppTheme.build(seed, Brightness.dark, television: television);
  if (television) {
    _darkTvPlayerTheme = (seed, dark);
  } else {
    _darkPlayerTheme = (seed, dark);
  }
  return dark;
}

Future<void> showPlayerSheet(
  BuildContext context,
  WidgetBuilder builder, {
  bool dark = true,
  bool fitContent = false,
  Color? barrierColor,
  double heightFactor = 0.6,
}) {
  final theme = dark ? playerTheme(context) : Theme.of(context);
  final height = MediaQuery.sizeOf(context).height * heightFactor;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    barrierColor: barrierColor,
    backgroundColor: V3.bgCard,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(V3.radiusSheet)),
    ),
    constraints: fitContent
        ? BoxConstraints(maxHeight: height)
        : BoxConstraints.tightFor(height: height),
    builder: (context) => Theme(
      data: theme,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: theme.colorScheme.onSurface),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 32,
                height: 4,
                margin: const EdgeInsets.only(top: 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.onSurfaceVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Flexible(child: Builder(builder: builder)),
          ],
        ),
      ),
    ),
  );
}

class SheetHeader extends StatelessWidget {
  const SheetHeader({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 48,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      child: Row(spacing: 8, children: children),
    ),
  );
}

const sheetTitle = TextStyle(fontSize: 20, fontWeight: FontWeight.w800);

class DanmakuSettingsSheet extends StatelessWidget {
  const DanmakuSettingsSheet({
    super.key,
    required this.session,
    required this.onFailure,
  });

  final PlaybackSession session;
  final VoidCallback onFailure;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(
        children: [
          Expanded(child: Text(tr('弹幕设置'), style: sheetTitle)),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
            tooltip: tr('关闭'),
          ),
        ],
      ),
      Expanded(
        child: DanmakuSettingsList(session: session, onFailure: onFailure),
      ),
    ],
  );
}

Future<void> showDanmakuSettingsDrawer(
  BuildContext context, {
  required PlaybackSession session,
  required VoidCallback onFailure,
}) {
  final theme = playerTheme(context);
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: const Color(0x4D000000),
    transitionDuration: Motion.of(context, Motion.long),
    pageBuilder: (context, _, _) {
      final padding = MediaQuery.viewPaddingOf(context);
      return Align(
        alignment: Alignment.centerRight,
        child: Theme(
          data: theme,
          child: Material(
            color: V3.bgCard.withValues(alpha: .94),
            elevation: 8,
            child: SizedBox(
              width: math.min(360.0, MediaQuery.sizeOf(context).width),
              height: double.infinity,
              child: Padding(
                padding: EdgeInsets.only(
                  top: math.max(padding.top, 8),
                  right: padding.right,
                  bottom: padding.bottom,
                ),
                child: DanmakuSettingsSheet(
                  session: session,
                  onFailure: onFailure,
                ),
              ),
            ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, _, child) {
      if (Motion.reduced(context)) return child;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Motion.enter,
        reverseCurve: Motion.exit,
      );
      return SlideTransition(
        position: Tween(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      );
    },
  );
}

/// 播放设置定位段：竖屏倍速/清晰度/比例方卡点开直接落到对应段，
/// 与横屏点倍速/清晰度/比例出对应面板的口径一致，不再都落到顶部。
enum PlaybackSettingsSection { speed, quality, fit, danmaku }

class PlaybackSettings extends StatelessWidget {
  const PlaybackSettings({
    super.key,
    required this.session,
    required this.onFailure,
    this.onMiniWindow,
    this.section,
    this.showMiniWindow = true,
    this.showCast = true,
  });
  final PlaybackSession session;
  final VoidCallback onFailure;
  final VoidCallback? onMiniWindow;
  final PlaybackSettingsSection? section;

  /// 入口表面已有小窗/投屏钮时传 false，设置表不再重复这两行。
  final bool showMiniWindow;
  final bool showCast;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(
        children: [
          Expanded(child: Text(tr('播放设置'), style: sheetTitle)),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
            tooltip: tr('关闭'),
          ),
        ],
      ),
      Expanded(
        child: PlaybackSettingsList(
          session: session,
          onFailure: onFailure,
          onMiniWindow: onMiniWindow,
          section: section,
          showMiniWindow: showMiniWindow,
          showCast: showCast,
          onCast: () {
            final navigator = Navigator.of(context);
            navigator.pop();
            unawaited(startCast(navigator.context, session));
          },
        ),
      ),
    ],
  );
}

class PlaybackSettingsList extends StatefulWidget {
  const PlaybackSettingsList({
    super.key,
    required this.session,
    required this.onFailure,
    this.onMiniWindow,
    required this.onCast,
    this.section,
    this.showMiniWindow = true,
    this.showCast = true,
  });
  final PlaybackSession session;
  final VoidCallback onFailure;
  final VoidCallback? onMiniWindow;
  final VoidCallback onCast;
  final PlaybackSettingsSection? section;

  /// 入口表面已有小窗/投屏钮时传 false，设置表不再重复这两行。
  final bool showMiniWindow;
  final bool showCast;

  @override
  State<PlaybackSettingsList> createState() => _PlaybackSettingsListState();
}

class _PlaybackSettingsListState extends State<PlaybackSettingsList> {
  final _keys = {
    for (final section in PlaybackSettingsSection.values) section: GlobalKey(),
  };

  PlaybackSession get session => widget.session;
  VoidCallback get onFailure => widget.onFailure;
  VoidCallback? get onMiniWindow => widget.onMiniWindow;
  VoidCallback get onCast => widget.onCast;

  @override
  void initState() {
    super.initState();
    final section = widget.section;
    if (section == null || section == PlaybackSettingsSection.speed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _keys[section]?.currentContext;
      if (target != null) {
        unawaited(
          Scrollable.ensureVisible(
            target,
            duration: Motion.of(context, Motion.medium),
            curve: Motion.standard,
          ),
        );
      }
    });
  }

  Future<void> _change(Future<void> Function() change) async {
    try {
      await change();
    } catch (_) {
      onFailure();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final colors = Theme.of(context).colorScheme;
      final label = TextStyle(fontSize: 14, color: colors.onSurfaceVariant);
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Text(
            tr('倍速'),
            key: _keys[PlaybackSettingsSection.speed],
            style: label,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 9,
            runSpacing: 9,
            children: [
              for (final speed in playbackSpeeds)
                _Choice(
                  label: speedLabel(speed),
                  selected: speed == session.speed,
                  onSelected: () => _change(() => session.setSpeed(speed)),
                ),
            ],
          ),
          CustomSpeedSlider(
            speed: session.speed,
            onSelected: (speed) => _change(() => session.setSpeed(speed)),
          ),
          const SizedBox(height: 18),
          Text(
            tr('清晰度'),
            key: _keys[PlaybackSettingsSection.quality],
            style: label,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 9,
            runSpacing: 9,
            children: session.local
                ? [
                    _Choice(
                      label: session.qualityLabel,
                      selected: true,
                      onSelected: null,
                    ),
                  ]
                : [
                    for (final quality in [...session.qualities, 0])
                      _Choice(
                        label: quality == 0
                            ? (session.quality == 0
                                  ? session.qualityLabel
                                  : tr('自动'))
                            : '${quality}P',
                        selected: quality == session.quality,
                        onSelected: session.ready
                            ? () => _change(() => session.setQuality(quality))
                            : null,
                      ),
                  ],
          ),
          if (!session.audio) ...[
            const SizedBox(height: 18),
            Text(
              tr('画面比例'),
              key: _keys[PlaybackSettingsSection.fit],
              style: label,
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 9,
              runSpacing: 9,
              children: [
                for (final fit in VideoFit.values)
                  _Choice(
                    label: fit.label,
                    selected: fit == session.videoFit,
                    onSelected: () => _change(() => session.setVideoFit(fit)),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          Text(sleepTimerLabel(session), style: label),
          const SizedBox(height: 10),
          Wrap(
            spacing: 9,
            runSpacing: 9,
            children: [
              for (final choice in sleepChoices)
                _Choice(
                  label: choice.label,
                  selected: choice.selected(session),
                  onSelected: () => choice.apply(session),
                ),
            ],
          ),
          if (!session.audio) ...[
            const SizedBox(height: 18),
            Text(
              session.skipRemembered
                  ? tr('片头 / 片尾跳过 · 本剧记忆')
                  : tr('片头 / 片尾跳过 · 跟随全局默认'),
              style: label,
            ),
            const SizedBox(height: 10),
            _SkipRow(
              label: tr('片头'),
              seconds: session.skipRule.introSeconds,
              onChanged: (seconds) =>
                  _change(() => session.setSkipSeconds(introSeconds: seconds)),
            ),
            const SizedBox(height: 8),
            _SkipRow(
              label: tr('片尾'),
              seconds: session.skipRule.outroSeconds,
              onChanged: (seconds) =>
                  _change(() => session.setSkipSeconds(outroSeconds: seconds)),
            ),
            if (session.skipRemembered)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => _change(session.clearSkipMemory),
                  child: Text(tr('清除本剧记忆，跟随全局默认')),
                ),
              ),
          ],
          if (!session.danmakuSupported) ...[
            const SizedBox(height: 8),
            // 入口不消失：明确说是本集不支持，而不是开关坏了。
            SwitchListTile(
              key: _keys[PlaybackSettingsSection.danmaku],
              contentPadding: EdgeInsets.zero,
              title: Text(tr('弹幕')),
              subtitle: Text(
                tr('本集暂不支持弹幕'),
                style: TextStyle(fontSize: 12, color: label.color),
              ),
              value: session.danmakuEnabled,
              onChanged: null,
            ),
          ],
          if (session.danmakuSupported) ...[
            const SizedBox(height: 8),
            SwitchListTile(
              key: _keys[PlaybackSettingsSection.danmaku],
              activeThumbColor: V3.switchOn,
              contentPadding: EdgeInsets.zero,
              title: Text(tr('弹幕')),
              value: session.danmakuEnabled,
              onChanged: (_) => _change(session.toggleDanmaku),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              shape: const Border(),
              collapsedShape: const Border(),
              leading: const Icon(Icons.text_fields_rounded),
              title: Text(tr('弹幕样式')),
              subtitle: Text(
                tr('字号、颜色、透明度、合并与显示区域'),
                style: TextStyle(fontSize: 12, color: label.color),
              ),
              children: [
                DanmakuSettings(
                  session: session,
                  onFailure: onFailure,
                  dense: true,
                ),
              ],
            ),
          ],
          if (MediaControls.backgroundToggleSupported ||
              !AppScope.of(context).television) ...[
            if (MediaControls.backgroundToggleSupported)
              SwitchListTile(
                activeThumbColor: V3.switchOn,
                contentPadding: EdgeInsets.zero,
                title: Text(tr('后台播放')),
                subtitle: Text(
                  session.listenOnly
                      ? tr('听剧模式下始终后台播放')
                      : Platform.isAndroid || Platform.isIOS
                      ? tr('离开应用或锁屏后继续播放')
                      : tr('最小化后继续播放'),
                  style: TextStyle(fontSize: 12, color: label.color),
                ),
                value: session.backgroundPlayback,
                // 听剧把生效值顶成开，此时开关关不掉也存不进，
                // 直接禁用并说明，避免假开关。
                onChanged: session.listenOnly
                    ? null
                    : (value) =>
                          _change(() => session.setBackgroundPlayback(value)),
              ),
            if (!AppScope.of(context).television)
              SwitchListTile(
                activeThumbColor: V3.switchOn,
                contentPadding: EdgeInsets.zero,
                title: Text(tr('退出播放页后继续播放')),
                subtitle: Text(
                  session.listenOnly
                      ? tr('听剧模式下退出后始终继续播放')
                      : tr('播放中返回主界面时继续播放'),
                  style: TextStyle(fontSize: 12, color: label.color),
                ),
                value: session.keepPlayingOnExit,
                onChanged: session.listenOnly
                    ? null
                    : (value) =>
                          _change(() => session.setKeepPlayingOnExit(value)),
              ),
          ],
          if (widget.showMiniWindow)
            if (onMiniWindow case final onMiniWindow?)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.picture_in_picture_alt_rounded),
                title: Text(tr('小窗播放')),
                onTap: onMiniWindow,
              ),
          if (widget.showCast && castSupported)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.cast_rounded),
              title: Text(tr('投屏')),
              onTap: onCast,
            ),
        ],
      );
    },
  );
}

typedef SleepChoice = ({
  String label,
  bool Function(PlaybackSession) selected,
  void Function(PlaybackSession) apply,
});

final List<SleepChoice> sleepChoices = [
  (
    label: tr('关闭'),
    selected: (session) =>
        session.sleepMinutes == 0 && !session.sleepAtEpisodeEnd,
    apply: (session) => session.setSleepTimer(),
  ),
  (
    label: tr('播完本集'),
    selected: (session) => session.sleepAtEpisodeEnd,
    apply: (session) => session.setSleepTimer(episodeEnd: true),
  ),
  for (final minutes in const [15, 30, 60, 90])
    (
      label: tr('{0} 分钟', [minutes]),
      selected: (session) => session.sleepMinutes == minutes,
      apply: (session) => session.setSleepTimer(minutes: minutes),
    ),
];

String sleepTimerLabel(PlaybackSession session) {
  if (session.sleepAtEpisodeEnd) return tr('定时停止 · 本集播完后暂停');
  final at = session.sleepAt;
  if (at == null) return tr('定时停止');
  final time =
      '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
  return tr('定时停止 · {0} 暂停', [time]);
}

/// 片头/片尾秒数：预设档位 + 5 秒步进自定义。
class _SkipRow extends StatelessWidget {
  const _SkipRow({
    required this.label,
    required this.seconds,
    required this.onChanged,
  });
  final String label;
  final int seconds;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      SizedBox(width: 36, child: Text(label)),
      Expanded(
        child: Wrap(
          spacing: 9,
          runSpacing: 9,
          children: [
            for (final preset in skipPresetSeconds)
              _Choice(
                label: preset == 0 ? tr('关') : '${preset}s',
                selected: preset == seconds,
                onSelected: () => onChanged(preset),
              ),
            if (!skipPresetSeconds.contains(seconds))
              _Choice(label: '${seconds}s', selected: true, onSelected: null),
          ],
        ),
      ),
      IconButton(
        icon: const Icon(Icons.remove_rounded),
        tooltip: tr('减少 {0} 秒', [skipStepSeconds]),
        onPressed: seconds <= 0
            ? null
            : () => onChanged(clampSkipSeconds(seconds - skipStepSeconds)),
      ),
      IconButton(
        icon: const Icon(Icons.add_rounded),
        tooltip: tr('增加 {0} 秒', [skipStepSeconds]),
        onPressed: seconds >= skipSecondsMax
            ? null
            : () => onChanged(clampSkipSeconds(seconds + skipStepSeconds)),
      ),
    ],
  );
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.onSelected,
  });
  final String label;
  final bool selected;
  final VoidCallback? onSelected;

  @override
  Widget build(BuildContext context) => ChoiceChip(
    label: Text(label),
    selected: selected,
    showCheckmark: false,
    shape: const StadiumBorder(),
    // 选中白胶囊黑字，未选玻璃胶囊（倍速/清晰度/比例/定时统一）。
    selectedColor: V3.pillWhite,
    backgroundColor: V3.glassCard,
    side: BorderSide(color: selected ? Colors.transparent : V3.glassCardBorder),
    labelStyle: TextStyle(
      color: selected ? V3.onPillWhite : V3.textPrimary,
      fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
    ),
    onSelected: onSelected == null ? null : (_) => onSelected!(),
  );
}
