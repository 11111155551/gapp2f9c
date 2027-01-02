import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show
        ScrollEndNotification,
        ScrollNotification,
        ScrollStartNotification,
        ScrollUpdateNotification;

/// 全局滚动活动信号：壳层把所有页面的滚动通知喂进来，后台
/// 预热/预取（封面预热队列、详情预取）据此在滚动中暂停启动
/// 新任务、停下后恢复——滚动时带宽和主线程优先给可见封面，
/// 不被后台队列抢。已在跑的任务不打断，只是不再开新的。
///
/// 纯计时判定不计数：开始/更新都把静默计时推后，手指按住
/// 不动超过静默期也算停下（页面没在动，恢复预热无碍）；
/// 通知丢失也不会卡死在「滚动中」。
abstract final class ScrollPauseGate {
  /// 是否正在滚动（供需要监听的组件用）。
  static final scrolling = ValueNotifier<bool>(false);

  static bool get isScrolling => scrolling.value;

  static Timer? _idleTimer;
  static final _whenIdle = <Object, VoidCallback>{};

  /// 壳层滚动监听入口，返回 false 不吞通知。
  static bool handle(ScrollNotification notification) {
    if (notification is ScrollEndNotification) {
      // 惯性滚动结束后再等一小段，避免刚停就抢带宽、
      // 用户紧接着又滑时来回开关。
      if (isScrolling) _arm(const Duration(milliseconds: 250));
    } else if (notification is ScrollStartNotification ||
        notification is ScrollUpdateNotification) {
      _arm(const Duration(milliseconds: 350));
    }
    return false;
  }

  static void _arm(Duration quiet) {
    if (!scrolling.value) scrolling.value = true;
    _idleTimer?.cancel();
    _idleTimer = Timer(quiet, _goIdle);
  }

  static void _goIdle() {
    _idleTimer = null;
    scrolling.value = false;
    if (_whenIdle.isEmpty) return;
    final callbacks = _whenIdle.values.toList();
    _whenIdle.clear();
    for (final callback in callbacks) {
      callback();
    }
  }

  /// 滚动停下后执行一次 [callback]；没在滚动就立即执行。
  /// 同一 [key] 重复登记只保留最后一次，队列泵反复调用
  /// 不会堆积回调。
  static void runWhenIdle(Object key, VoidCallback callback) {
    if (!isScrolling) {
      callback();
      return;
    }
    _whenIdle[key] = callback;
  }
}
