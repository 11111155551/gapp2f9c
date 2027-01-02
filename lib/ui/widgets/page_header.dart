import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../app_scope.dart';

/// 状态栏安全高度：取 viewPadding/padding 较大者，手机保底 36，
/// 保证标题/图标永远在时间、电量下方，绝不重叠。
double statusBarInset(BuildContext context) {
  final mq = MediaQuery.of(context);
  final inset = math.max(mq.viewPadding.top, mq.padding.top);
  return AppScope.formFactorOf(context) == FormFactor.phone
      ? math.max(inset, 36.0)
      : inset;
}

/// 壳层滚动隐藏动画：上滑 0→1、下滑回 0，底部导航与头顶共用
/// 同一条，上下一起隐藏/回来。只在手机壳层提供；平板/桌面/电视
/// 没有这个祖先，头顶保持固定。
class ShellBars extends InheritedWidget {
  const ShellBars({super.key, required this.hidden, required super.child});

  final Animation<double> hidden;

  static Animation<double>? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShellBars>()?.hidden;

  @override
  bool updateShouldNotify(ShellBars oldWidget) => hidden != oldWidget.hidden;
}

/// 头顶整块上滑隐藏、下滑回来，跟底部导航同一条动画。
/// [child] 是状态栏以下的那整块（标题+分类，TopGlass 须
/// extendToStatusBar: false）；状态栏那一条磨砂固定不动，
/// 标题上滑时在状态栏下沿被裁掉，不压时间、电量。整块高度
/// 同步收起，内容随之补上来，不留空白片。没有壳层动画时
/// （平板/桌面/电视）只补状态栏磨砂条，头顶保持固定。
class HideTopOnScroll extends StatelessWidget {
  const HideTopOnScroll({
    super.key,
    required this.child,
    this.maskAlpha,
    this.frosted = true,
  });
  final Widget child;
  final double? maskAlpha;

  /// 只首页头顶保留磨砂；漫画/动漫传 false，整块不罩玻璃，
  /// 内层 TopGlass/PageHeader 见 _TopGlassScope 自动退为普通
  /// 内容（不叠第二层、也不重复加状态栏留白）。
  final bool frosted;

  @override
  Widget build(BuildContext context) {
    final hidden = ShellBars.maybeOf(context);
    // 状态栏+标题+分类只罩一整块 TopGlass（子级 TopGlass 见
    // _TopGlassScope 自动退为普通内容）。以前状态栏条和标题块
    // 各一块 BackdropFilter 上下拼接，两块模糊在拼缝处各自截断，
    // 拼缝就是截图里那条白色横线，调 tint/羽化都消不掉。
    final inner = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(height: statusBarInset(context)),
        if (hidden == null)
          child
        else
          AnimatedBuilder(
            animation: hidden,
            child: child,
            builder: (context, child) {
              final value = hidden.value.clamp(0.0, 1.0);
              return ClipRect(
                child: Align(
                  alignment: Alignment.topCenter,
                  heightFactor: 1 - value,
                  child: FractionalTranslation(
                    translation: Offset(0, -value),
                    child: ExcludeFocus(
                      excluding: value >= 1,
                      child: IgnorePointer(ignoring: value >= 1, child: child),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
    if (!frosted) return _TopGlassScope(child: inner);
    return TopGlass(
      extendToStatusBar: false,
      maskAlpha: maskAlpha,
      child: inner,
    );
  }
}

/// 顶部整片透明毛玻璃，与导航同一固定透明度（无实体底色）。
/// 字体/图标选项不改，只改背景；嵌套时只用最外层一块，
/// 避免标题行+分类栏各罩一层叠加变黑。
class TopGlass extends StatelessWidget {
  const TopGlass({
    super.key,
    required this.child,
    this.extendToStatusBar = true,
    this.maskAlpha,
    this.maskColor,
  });
  final Widget child;

  /// 蒙版不透明度覆盖：主页分类区滚动时封面从下面透上来，
  /// 默认 .58 封顶会透成黑条、分类字看不见，主页单独调高；
  /// 详情页不用 TopGlass，不受影响。
  final double? maskAlpha;

  /// 蒙版颜色覆盖：主页按上游原版用页面底色（scaffoldBackgroundColor
  /// 同源的 surface）半透明整块遮住滚动内容，而不是纯白。
  final Color? maskColor;

  /// 玻璃层向上延伸罩住状态栏区域，与标题行同一固定透明度；
  /// 不在最顶部的玻璃（如漫画分类栏）关掉，避免叠到标题行上。
  final bool extendToStatusBar;

  @override
  Widget build(BuildContext context) {
    if (context.dependOnInheritedWidgetOfExactType<_TopGlassScope>() != null) {
      return child;
    }
    final statusInset = extendToStatusBar ? statusBarInset(context) : 0.0;
    // 状态栏留白在玻璃内：标题在状态栏下方不重叠，
    // 调用方须 SafeArea(top: false)，玻璃整片罩住状态栏+标题。
    final content = statusInset > 0
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(height: statusInset),
              child,
            ],
          )
        : child;
    // 头顶全部磨砂透明：状态栏+标题+分类整片同一块毛玻璃，
    // 不是只中间一块。整片实时模糊下面滚过的内容 + 半透明
    // 页面底色 tint，字看得清、背景透得出来。
    // 下沿渐变从下往上：羽化收在头顶块内部、分类文字下沿
    // 为止，玻璃层不再向下伸进内容区（以前多伸 36，模糊
    // 背景下来太多盖住下面内容）。tint 用 smoothstep 多段
    // 平滑淡出（两端斜率都为 0），没有折点，不会出现
    // 渐变折点那条横线/切割痕迹。
    final tint = maskColor ?? Theme.of(context).colorScheme.surface;
    final alpha = maskAlpha ?? .18;
    return _TopGlassScope(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            bottom: 0,
            child: IgnorePointer(
              child: ClipRect(
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [
                          for (final f in const [
                            0.0,
                            .055,
                            .198,
                            .392,
                            .608,
                            .802,
                            .945,
                            1.0,
                            1.0,
                          ])
                            tint.withValues(alpha: alpha * f),
                        ],
                        stops: const [
                          0,
                          .025,
                          .05,
                          .075,
                          .10,
                          .125,
                          .15,
                          .175,
                          1,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          content,
        ],
      ),
    );
  }
}

class _TopGlassScope extends InheritedWidget {
  const _TopGlassScope({required super.child});
  @override
  bool updateShouldNotify(_TopGlassScope oldWidget) => false;
}

/// 子页面顶栏：同一块顶部玻璃与导航同一固定透明度，标题在状态栏下方不重叠。
class GlassAppBar extends AppBar {
  GlassAppBar({
    super.key,
    super.leading,
    super.title,
    super.actions,
    super.bottom,
    super.titleSpacing,
    bool frosted = false,
  }) : super(
         backgroundColor: Colors.transparent,
         // 除首页外不要磨砂：顶栏全透明，直接透出自定义背景。
         flexibleSpace: frosted
             ? const TopGlass(
                 extendToStatusBar: false,
                 child: SizedBox.expand(),
               )
             : null,
       );
}

class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    required this.title,
    this.titleTrailing,
    this.actions = const [],
    this.frosted = false,
  });
  static const phoneHeight = 68.0;
  final String title;

  /// 标题（左上角模块名）旁边的部件，如分区切换箭头。
  final Widget? titleTrailing;
  final List<Widget> actions;

  /// 默认不罩磨砂，标题直接压在自定义背景上；只有首页
  /// 显式传 true，头顶整块磨砂透明。
  final bool frosted;

  @override
  Widget build(BuildContext context) {
    final row = Padding(
      padding: EdgeInsets.only(
        left: AppScope.formFactorOf(context) == FormFactor.phone ? 16 : 32,
        right: AppScope.formFactorOf(context) == FormFactor.phone ? 4 : 16,
      ),
      child: SizedBox(
        height: AppScope.formFactorOf(context) == FormFactor.phone
            ? phoneHeight
            : 80,
        child: Row(
          // 标题靠左、操作按钮贴右边缘。不能用 Flexible(标题)+
          // Spacer：两者 flex 相同会平分剩余空间，按钮只被推到
          // 约 3/4 处、右边空一大截（收藏页刷新/编辑就是这样）。
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // 模块名完整显示不省略：太长自动缩小字号，
            // 右边功能图标固定不动、不被挤出屏幕。
            Flexible(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Semantics(
                      header: true,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          title,
                          maxLines: 1,
                          softWrap: false,
                          style: Theme.of(context).textTheme.headlineMedium,
                        ),
                      ),
                    ),
                  ),
                  ?titleTrailing,
                ],
              ),
            ),
            if (actions.isNotEmpty) ...[
              const SizedBox(width: 8),
              Row(mainAxisSize: MainAxisSize.min, children: actions),
            ],
          ],
        ),
      ),
    );
    // 已在 HideTopOnScroll 整块里：状态栏留白外层已加，这里
    // 只出标题行，不重复加（漫画头顶大片空白就是重复留白，
    // 短剧 SourceBar 走 frosted 分支没这问题，位置不一致）。
    if (context.dependOnInheritedWidgetOfExactType<_TopGlassScope>() != null) {
      return row;
    }
    if (frosted) return TopGlass(child: row);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(height: statusBarInset(context)),
        row,
      ],
    );
  }
}
