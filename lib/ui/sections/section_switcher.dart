import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app_language.dart';
import '../../restricted_mode.dart';
import '../../switch_style.dart';

/// 分区顺序：短剧 / 漫画 / 动漫。
const sectionLabels = ['短剧', '漫画', '动漫'];

/// 当前分区与切换回调，由 AppShell 注入。
/// index 对应 [sectionLabels]：0 短剧、1 漫画、2 动漫。
class SectionScope extends InheritedWidget {
  const SectionScope({
    super.key,
    required this.current,
    required this.canBrowse,
    required this.available,
    required this.onSelected,
    required super.child,
  });

  final int current;
  final bool canBrowse;

  /// 已下载/已安装的分区下标（0 短剧恒有，1 漫画、2 动漫
  /// 下载了才有）。有几个显示几个，只有一个不显示切换按钮。
  final List<int> available;
  final ValueChanged<int> onSelected;

  static SectionScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SectionScope>();

  @override
  bool updateShouldNotify(SectionScope oldWidget) =>
      current != oldWidget.current ||
      canBrowse != oldWidget.canBrowse ||
      available.length != oldWidget.available.length ||
      !available.every(oldWidget.available.contains);
}

/// 左上角模块名字旁边的上下箭头，点开下拉菜单切换短剧 / 漫画 / 动漫。
class SectionArrow extends StatelessWidget {
  const SectionArrow({super.key});

  @override
  Widget build(BuildContext context) {
    final scope = SectionScope.of(context);
    if (scope == null) return const SizedBox.shrink();
    // 只有一个分区（只有红果）或限制级没开：不显示切换箭头。
    return ValueListenableBuilder<bool>(
      valueListenable: restrictedEnabled,
      builder: (context, restricted, _) =>
          restricted && scope.available.length > 1
          ? _arrow(context, scope)
          : const SizedBox.shrink(),
    );
  }

  Widget _arrow(BuildContext context, SectionScope scope) {
    final colors = Theme.of(context).colorScheme;
    const icons = [
      Icons.movie_outlined,
      Icons.menu_book_outlined,
      Icons.animation_outlined,
    ];
    return ValueListenableBuilder<double>(
      valueListenable: navTransparency,
      builder: (context, transparency, _) => PopupMenuButton<int>(
        key: const ValueKey('section-arrow'),
        tooltip: tr('切换分区'),
        position: PopupMenuPosition.under,
        offset: const Offset(0, 6),
        // 弹出菜单半透明蒙版：不纯白、也不太透，
        // 82% 不透明，透一点背景、字看得清。
        color: colors.surfaceContainer.withValues(alpha: .82),
        elevation: 2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: colors.outlineVariant.withValues(alpha: .5)),
        ),
        // 切换按钮美化：毛玻璃胶囊 + 上下箭头。
        icon: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          decoration: BoxDecoration(
            color: colors.surface.withValues(
              alpha: (glassAlpha(transparency) * .5).clamp(.1, .5),
            ),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: colors.outlineVariant.withValues(alpha: .6),
            ),
          ),
          child: Icon(
            Icons.unfold_more_rounded,
            size: 20,
            color: colors.onSurface,
          ),
        ),
        onSelected: scope.onSelected,
        itemBuilder: (context) => [
          for (final i in scope.available)
            PopupMenuItem<int>(
              key: ValueKey('section-menu-$i'),
              value: i,
              enabled: i != 0 || scope.canBrowse,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Container(
                width: 132,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: i == scope.current
                      ? colors.primaryContainer
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(
                      icons[i],
                      size: 20,
                      color: i == scope.current
                          ? colors.onPrimaryContainer
                          : colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      tr(sectionLabels[i]),
                      style: TextStyle(
                        fontSize: 16,
                        color: i == scope.current
                            ? colors.onPrimaryContainer
                            : null,
                        fontWeight: i == scope.current
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                    const Spacer(),
                    if (i == scope.current)
                      Icon(
                        Icons.check_rounded,
                        size: 18,
                        color: colors.onPrimaryContainer,
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 底栏入口锚点：NavigationDock 按 destination key 注册，收藏飞入定位用。
final _dockAnchors = <String, GlobalKey>{};
GlobalKey dockAnchorKey(String id) =>
    _dockAnchors.putIfAbsent(id, GlobalKey.new);

/// 落位弹一下：(入口 id, 序号)，序号递增保证连续收藏也重复触发。
final dockBounce = ValueNotifier<(String, int)?>(null);

void _bounceDock(String id) =>
    dockBounce.value = (id, (dockBounce.value?.$2 ?? 0) + 1);

Rect? _rectOf(BuildContext? context) {
  final box = context?.findRenderObject();
  if (box is! RenderBox || !box.hasSize || !box.attached) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 收藏封面飞入底栏入口（取消收藏反向飞回起点）。
/// 只动 Transform/Opacity；入口不在屏上（电视/桌面/详情页盖住底栏）时
/// 飞向底部中央兜底，弹跳通知照发、看不见不报错。
void flyCoverToDock(
  BuildContext context, {
  required String dockId,
  required Widget cover,
  required bool adding,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  final size = MediaQuery.sizeOf(context);
  var from = _rectOf(context);
  // 起点是整页时收成屏幕中上部一张小封面，避免满屏飞。
  if (from == null || from.width > 220) {
    from = Rect.fromCenter(
      center: Offset(size.width / 2, size.height * .38),
      width: 72,
      height: 96,
    );
  }
  final start = Rect.fromCenter(
    center: from.center,
    width: from.width.clamp(40.0, 96.0),
    height: (from.width.clamp(40.0, 96.0)) * 4 / 3,
  );
  final dock = _rectOf(_dockAnchors[dockId]?.currentContext);
  final end = dock == null
      ? Rect.fromCenter(
          center: Offset(size.width / 2, size.height - 44),
          width: 28,
          height: 37,
        )
      : Rect.fromCenter(center: dock.center, width: 28, height: 37);
  final a = adding ? start : end;
  final b = adding ? end : start;
  late OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 420),
        curve: Curves.easeInOutCubic,
        onEnd: () {
          entry.remove();
          if (adding) _bounceDock(dockId);
        },
        builder: (context, t, child) {
          final rect = Rect.lerp(a, b, t)!;
          // 弧线：中途抬高一点，不直来直去。
          final lift = -36 * 4 * t * (1 - t);
          return Stack(
            children: [
              Positioned(
                left: rect.left,
                top: rect.top + lift,
                width: rect.width,
                height: rect.height,
                child: Opacity(
                  opacity: t < .12
                      ? t / .12
                      : t > .82
                      ? (1 - t) / .18
                      : 1,
                  child: child,
                ),
              ),
            ],
          );
        },
        child: ClipRRect(borderRadius: BorderRadius.circular(8), child: cover),
      ),
    ),
  );
  overlay.insert(entry);
}

/// 封面横版/竖版切换状态（每模块独立、持久化）：短剧按站源模块 id、
/// 漫画 'manga'、动漫 'anime' 各存一份，互不干扰。
/// false=竖版封面（3列），true=横版封面（2列）。不是屏幕横竖屏。
final _coverLandscapeByModule = <String, ValueNotifier<bool>>{};

ValueNotifier<bool> coverLandscapeFor(String moduleKey) {
  final existing = _coverLandscapeByModule[moduleKey];
  if (existing != null) return existing;
  final notifier = ValueNotifier<bool>(false);
  _coverLandscapeByModule[moduleKey] = notifier;
  _loadCoverLayout(moduleKey, notifier);
  return notifier;
}

/// 无模块上下文（收藏/历史/搜索等）用的默认一份。
ValueNotifier<bool> get coverLandscape => coverLandscapeFor('');

/// 固定透明度：沿用用户此前调好的已存值再往下调一点点（更不透，
/// 无存值默认 32%），设置里不再提供自定义滑杆。顶部/导航/菜单共用。
final navTransparency = ValueNotifier<double>(0.32);

/// 透明度映射：0 纯实体，1 清透薄毛玻璃（模糊 6 + tint alpha .02 + 反光）。
// 分类上面整区半透明蒙版：顶部玻璃 alpha 封顶 .58，
// 整片透出自定义背景，不再接近实体白条、分类字看得清。
double glassAlpha(double transparency) =>
    ((1 - .98 * transparency.clamp(0.0, 1.0)) * .82).clamp(.02, .58);

/// 自定义背景：图片已复制到应用内目录，存路径；null 为默认背景。
final customBackgroundPath = ValueNotifier<String?>(null);

/// 蒙版清晰度 0–1：越大背景越清晰、蒙版越淡；越小蒙版越重、字越清楚。
final backgroundMaskClarity = ValueNotifier<double>(0.35);

Future<void> saveCustomBackground(String? path) async {
  customBackgroundPath.value = path;
  try {
    final prefs = await SharedPreferences.getInstance();
    if (path == null) {
      await prefs.remove('customBackgroundPath');
    } else {
      await prefs.setString('customBackgroundPath', path);
    }
  } catch (_) {}
}

Future<void> saveBackgroundMaskClarity(double v) async {
  backgroundMaskClarity.value = v.clamp(0.0, 1.0);
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('backgroundMaskClarity', backgroundMaskClarity.value);
  } catch (_) {}
}

/// 收藏合并：勾选后红果收藏并入「收藏」、红果导航消失；取消后红果出现。
final mergeFavorites = ValueNotifier<bool>(false);

/// 模块页横向每排个数：2 或 3，外观设置里选。
final moduleColumns = ValueNotifier<int>(2);

Future<void> saveModuleColumns(int v) async {
  moduleColumns.value = v == 3 ? 3 : 2;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('moduleColumns', moduleColumns.value);
  } catch (_) {}
}

bool _navPrefsLoaded = false;

Future<void> loadNavPrefs() async {
  if (_navPrefsLoaded) return;
  _navPrefsLoaded = true;
  try {
    final prefs = await SharedPreferences.getInstance();
    // 已存值不改写，每次启动只在此基础上降 6 个百分点，不叠加。
    navTransparency.value =
        ((prefs.getDouble('navTransparency') ?? 0.38) - 0.06).clamp(0.0, 1.0);
    mergeFavorites.value = prefs.getBool('mergeFavorites') ?? false;
    restrictedEnabled.value = prefs.getBool('restrictedEnabled') ?? false;
    switchStyle.value = SwitchStyle.byName(prefs.getString('switchStyle'));
    moduleColumns.value = prefs.getInt('moduleColumns') == 3 ? 3 : 2;
    customBackgroundPath.value = prefs.getString('customBackgroundPath');
    backgroundMaskClarity.value =
        (prefs.getDouble('backgroundMaskClarity') ?? 0.35).clamp(0.0, 1.0);
  } catch (_) {}
}

/// 首帧前预载自定义背景：读设置 + 预解码图片。之前背景路径
/// 进 shell 后才异步读、图片再解码，首帧是白底/重蒙版，
/// 背景随后才恢复，看起来就是启动闪白。
Future<void> preloadCustomBackground() async {
  await loadNavPrefs();
  final path = customBackgroundPath.value;
  if (path == null || path.isEmpty) return;
  try {
    final view = ui.PlatformDispatcher.instance.views.firstOrNull;
    final width = (view?.physicalSize.width ?? 1080).clamp(720.0, 1600.0);
    final provider = ResizeImage(FileImage(File(path)), width: width.round());
    final completer = Completer<void>();
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (_, _) {
        if (!completer.isCompleted) completer.complete();
        stream.removeListener(listener);
      },
      onError: (_, _) {
        if (!completer.isCompleted) completer.complete();
        stream.removeListener(listener);
      },
    );
    stream.addListener(listener);
    // 预解码最多等 1.5 秒，慢图不拖住启动。
    await completer.future.timeout(
      const Duration(milliseconds: 1500),
      onTimeout: () {},
    );
  } catch (_) {}
}

Future<void> saveMergeFavorites(bool v) async {
  mergeFavorites.value = v;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('mergeFavorites', v);
  } catch (_) {}
}

Future<void> _loadCoverLayout(
  String moduleKey,
  ValueNotifier<bool> notifier,
) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    // 该模块没存过就沿用以前的全局值做起点，之后各改各的。
    notifier.value =
        prefs.getBool('coverLandscape:$moduleKey') ??
        prefs.getBool('coverLandscape') ??
        false;
  } catch (_) {}
}

/// 右上角宫格图标：封面横版/竖版切换，只改当前模块自己的那一份。
class CoverLayoutToggleButton extends StatelessWidget {
  const CoverLayoutToggleButton({super.key, this.moduleKey = ''});
  final String moduleKey;

  @override
  Widget build(BuildContext context) {
    final coverLandscape = coverLandscapeFor(moduleKey);
    return ValueListenableBuilder<bool>(
      valueListenable: coverLandscape,
      builder: (context, landscape, _) => IconButton(
        key: const ValueKey('cover-layout-toggle'),
        style: IconButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: const Size(40, 40),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
        ),
        tooltip: tr(landscape ? '横版封面' : '竖版封面'),
        // 图标与封面同步：横封面显示横图标，竖封面显示竖图标。
        icon: Icon(
          landscape
              ? Icons.crop_landscape_rounded
              : Icons.crop_portrait_rounded,
        ),
        onPressed: () async {
          coverLandscape.value = !landscape;
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool(
              'coverLandscape:$moduleKey',
              coverLandscape.value,
            );
          } catch (_) {}
        },
      ),
    );
  }
}
