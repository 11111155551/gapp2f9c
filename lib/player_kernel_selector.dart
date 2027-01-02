// 播放内核选路决策（纯策略，不碰会话/原生）。
// 规则对齐 MarcoMovie 预检分流（ios_avplayer_controller.dart）与我方既有经验：
// AVPlayer 只解 MP4/M4V/MOV/HLS；FLV/RTMP/MKV/AVI/WebM 等必须 ffmpeg 系(mpv/mdk)。
import 'playback_preferences.dart';
import 'ios_mpv_profile.dart';

/// 选路结果：建议内核 + 分流原因（供诊断/提示文案）。
class KernelSelection {
  const KernelSelection({required this.engine, required this.reason});
  final PlayerEngine engine;
  final String reason;
}

class PlayerKernelSelector {
  /// AVPlayer 原生可解的容器/后缀。
  static const Set<String> avPlayerNativeExtensions = {
    '.m3u8', '.mp4', '.mov', '.m4v', '.mp3', '.aac', '.m4a',
  };

  /// 必须 ffmpeg 系(mpv/mdk)的容器：AVPlayer 原生不解。
  static const Set<String> ffmpegOnlyExtensions = {
    '.mkv', '.flv', '.avi', '.wmv', '.rmvb', '.rm', '.webm', '.vob',
    '.ogv', '.divx', '.asf', '.3gp', '.ts', '.m2ts', '.mts', '.mpeg',
    '.mpg', '.mxf',
  };

  /// 必须 ffmpeg 系的协议。
  static const Set<String> ffmpegOnlyProtocols = {
    'rtsp', 'rtsps', 'rtmp', 'rtmps', 'rtp', 'udp', 'mms', 'mmsh', 'mmst',
    'igmp',
  };

  static String _urlExt(String url) {
    final normalized = url.toLowerCase();
    final q = normalized.indexOf('?');
    final path = q >= 0 ? normalized.substring(0, q) : normalized;
    final dot = path.lastIndexOf('.');
    if (dot < 0) return '';
    return path.substring(dot);
  }

  static String _protocol(String url) {
    final idx = url.indexOf('://');
    if (idx <= 0) return '';
    return url.substring(0, idx).toLowerCase();
  }

  /// 决策：
  /// [preferred] 用户在设置里选的内核；auto 时按容器/协议/片源自动分流。
  /// [allowMdk] MDK 内核是否可用（fvp 依赖接入后才为 true）。
  static KernelSelection select({
    required PlayerEngine preferred,
    required String url,
    bool isLive = false,
    String episodeName = '',
    String lineName = '',
    String videoTitle = '',
    String videoRemarks = '',
    bool allowMdk = false,
  }) {
    final ext = _urlExt(url);
    final protocol = _protocol(url);

    // 手动锁定内核（mpv/avplayer/mdk）：除明显不兼容容器外尊重用户选择。
    if (preferred != PlayerEngine.mpv) {
      final ffmpegOnly = ffmpegOnlyProtocols.contains(protocol) ||
          ffmpegOnlyExtensions.contains(ext);
      if (preferred == PlayerEngine.avplayer && ffmpegOnly) {
        return const KernelSelection(
          engine: PlayerEngine.mpv,
          reason: '容器/协议 AVPlayer 不支持，回落 mpv',
        );
      }
      if (preferred == PlayerEngine.mdk) {
        return allowMdk
            ? const KernelSelection(engine: PlayerEngine.mdk, reason: '手动选择 MDK')
            : const KernelSelection(
                engine: PlayerEngine.mpv, reason: 'MDK 未就绪，回落 mpv');
      }
      return KernelSelection(engine: preferred, reason: '手动选择 ${preferred.name}');
    }

    // 自动分流。
    if (ffmpegOnlyProtocols.contains(protocol)) {
      return KernelSelection(
        engine: PlayerEngine.mpv,
        reason: '协议 $protocol 需 ffmpeg 解码',
      );
    }
    if (ffmpegOnlyExtensions.contains(ext)) {
      // 杜比视界/4K10bit/.mkv 原盘，MDK 可用时优先 Metal 零拷贝；否则 mpv。
      final likelyHdr = IosMpvProfile.isLikelyDolbyVisionMedia(
            url: url,
            episodeName: episodeName,
            lineName: lineName,
            videoTitle: videoTitle,
            videoRemarks: videoRemarks,
          ) ||
          IosMpvProfile.prefersMetalKernelWhenAvUnsupported(
            url: url,
            episodeName: episodeName,
            lineName: lineName,
            videoTitle: videoTitle,
            videoRemarks: videoRemarks,
          );
      if (allowMdk && likelyHdr) {
        return const KernelSelection(engine: PlayerEngine.mdk, reason: 'HDR/4K 原盘走 MDK');
      }
      return KernelSelection(
        engine: PlayerEngine.mpv,
        reason: '容器 $ext 需 ffmpeg 解码',
      );
    }
    if (isLive && ext != '.m3u8') {
      return const KernelSelection(engine: PlayerEngine.mpv, reason: '直播流走 mpv');
    }
    if (avPlayerNativeExtensions.contains(ext)) {
      return const KernelSelection(
        engine: PlayerEngine.avplayer,
        reason: 'AVPlayer 原生兼容容器，低功耗直通',
      );
    }
    // 无后缀/未知：默认 mpv 兜底，避免 AVPlayer 拉不起未知流。
    return const KernelSelection(engine: PlayerEngine.mpv, reason: '未知容器，mpv 兜底');
  }
}
