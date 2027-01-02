// iOS libmpv(media_kit) 调优 profile：参照 MarcoMovie IosMpvProfile 裁剪，
// 只保留跨端纯策略与属性产出；不直接绑定具体 NativePlayer/PlatformPlayer 类型，
// 应用层通过注入的 setter 写属性，便于在基线分叉未闭合时保持低耦合。
//
// 对齐来源: Pilipala9919/MarcoMovie flutter/lib/core/ios_mpv_profile.dart (GPL-3.0-only)
import 'package:flutter/foundation.dart';

/// 注入式属性 setter：由会话层把 key/value 写到当前内核。
typedef MpvPropertySetter = Future<void> Function(String key, String value);

/// 按物理内存划分的缓冲档位（iOS）。
/// 对齐 Marco 的 IosRamBufferTier：<6GB / 6GB+ 默认 / 6GB+ 大缓冲 / 直播精简。
enum IosRamBufferTier {
  standardUnder6Gb(
    maxBytes: 67108864, // 64 MiB
    maxBackBytes: 16777216, // 16 MiB
    readaheadSecs: 30,
  ),
  high6GbPlusDefault(
    maxBytes: 134217728, // 128 MiB
    maxBackBytes: 33554432, // 32 MiB
    readaheadSecs: 60,
  ),
  high6GbPlusLarge(
    maxBytes: 268435456, // 256 MiB
    maxBackBytes: 67108864, // 64 MiB
    readaheadSecs: 90,
  ),
  liveLean(
    maxBytes: 16777216, // 16 MiB
    maxBackBytes: 4194304, // 4 MiB
    readaheadSecs: 5,
  );

  const IosRamBufferTier({
    required this.maxBytes,
    required this.maxBackBytes,
    required this.readaheadSecs,
  });

  final int maxBytes;
  final int maxBackBytes;
  final int readaheadSecs;
}

/// HDR 色调映射策略（iOS XDR/EDR 屏）。
enum IosHdrToneMappingMode {
  auto(
    id: 'auto',
    mpvToneMapping: 'bt.2390',
    computePeak: 'yes',
  ),
  bt2390(
    id: 'bt.2390',
    mpvToneMapping: 'bt.2390',
    computePeak: 'yes',
  ),
  bt2446a(
    id: 'bt.2446a',
    mpvToneMapping: 'bt.2446a',
    computePeak: 'yes',
  ),
  hable(
    id: 'hable',
    mpvToneMapping: 'hable',
    computePeak: 'yes',
  ),
  clip(
    id: 'clip',
    mpvToneMapping: 'clip',
    computePeak: 'no',
  );

  const IosHdrToneMappingMode({
    required this.id,
    required this.mpvToneMapping,
    required this.computePeak,
  });

  final String id;
  final String mpvToneMapping;
  final String computePeak;

  static IosHdrToneMappingMode fromId(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    for (final mode in values) {
      if (mode.id == normalized) return mode;
    }
    return IosHdrToneMappingMode.auto;
  }
}

/// 人声/对白响度增强预设。off 时不写 af，volume-max 由会话层音量 boost 决定。
enum VocalLoudnessPreset {
  off(
    id: 'off',
    volumeMax: 100,
    audioFilter: '',
  ),
  light(
    id: 'light',
    volumeMax: 150,
    audioFilter: 'lavfi=[dynaudnorm=f=150:g=15:p=0.90:m=3.0]',
  ),
  standard(
    id: 'standard',
    volumeMax: 200,
    audioFilter: 'lavfi=[dynaudnorm=f=150:g=15:p=0.95:m=6.0]',
  ),
  cinemaVocal(
    id: 'cinema_vocal',
    volumeMax: 200,
    audioFilter:
        'lavfi=[highpass=f=90,equalizer=f=1800:t=q:w=1.2:g=3.5,dynaudnorm=f=120:g=11:p=0.95:m=8.0]',
  );

  const VocalLoudnessPreset({
    required this.id,
    required this.volumeMax,
    required this.audioFilter,
  });

  final String id;
  final int volumeMax;
  final String audioFilter;

  static VocalLoudnessPreset fromId(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    for (final preset in values) {
      if (preset.id == normalized) return preset;
    }
    return VocalLoudnessPreset.off;
  }
}

final RegExp _dolbyVisionTokenRe = RegExp(
  r'(?:杜比视界|Dolby[\s._\-]*Vision|\bDoVi\b|\bdvhe\b|\bdvh1\b|(?:^|[\s._\-\[\(【（])DV(?=$|[\s._\-\]\)】）]))',
  caseSensitive: false,
);

final RegExp _uhd10BitTokenRe = RegExp(
  r'(?:\b2160[pP]\b|\b4K\b|HDR10\+?|(?<!\w)HDR(?!\w)|\b10[\s._\-]*bit\b|\bRemux\b|原盘)',
  caseSensitive: false,
);

class IosMpvProfile {
  /// 6GB 物理内存分界：ProcessInfo 报告值略低于营销容量，5.2GiB 干净区分 6GB+。
  static const int highRamPhysicalBytesThreshold = 5583457485;

  static bool isHighRamDevice(int? physicalMemoryBytes) {
    if (physicalMemoryBytes == null || physicalMemoryBytes <= 0) return false;
    return physicalMemoryBytes >= highRamPhysicalBytesThreshold;
  }

  /// 识别杜比视界（Profile 5/7/8 ICtCp/dovi）：iOS OpenGL ES libmpv 无 libplacebo，
  /// 容易渲成绿/紫色，应路由到 AVPlayer 或 Metal MDK。
  static bool isLikelyDolbyVisionMedia({
    String url = '',
    String episodeName = '',
    String lineName = '',
    String videoTitle = '',
    String videoRemarks = '',
  }) {
    final combined =
        '$episodeName $lineName $videoTitle $videoRemarks $url';
    return _dolbyVisionTokenRe.hasMatch(combined);
  }

  /// 4K/10bit HDR/杜比视界/.mkv 原盘：AVPlayer 解不了容器时优先 Metal 零拷贝内核。
  static bool prefersMetalKernelWhenAvUnsupported({
    String url = '',
    String episodeName = '',
    String lineName = '',
    String videoTitle = '',
    String videoRemarks = '',
  }) {
    if (isLikelyDolbyVisionMedia(
      url: url,
      episodeName: episodeName,
      lineName: lineName,
      videoTitle: videoTitle,
      videoRemarks: videoRemarks,
    )) {
      return true;
    }
    final combined =
        '$episodeName $lineName $videoTitle $videoRemarks $url';
    if (_uhd10BitTokenRe.hasMatch(combined)) return true;
    final lowerUrl = url.toLowerCase();
    return lowerUrl.contains('.mkv');
  }

  static IosRamBufferTier resolveBufferTier({
    int? physicalMemoryBytes,
    bool largeBuffer = false,
    bool isLive = false,
  }) {
    if (isLive) return IosRamBufferTier.liveLean;
    if (isHighRamDevice(physicalMemoryBytes)) {
      return largeBuffer
          ? IosRamBufferTier.high6GbPlusLarge
          : IosRamBufferTier.high6GbPlusDefault;
    }
    return IosRamBufferTier.standardUnder6Gb;
  }

  /// 产出 iOS mpv 增强属性。缓冲字节由会话层现有缓冲档覆盖，这里不重复写
  /// demuxer-max-bytes / readahead，只补解码格式、字幕、HDR、直渲染与精 seek。
  static Map<String, String> buildEnhancedProperties({
    IosHdrToneMappingMode hdr = IosHdrToneMappingMode.auto,
    VocalLoudnessPreset vocal = VocalLoudnessPreset.off,
    bool lowPowerThermalMode = false,
    bool isLive = false,
  }) {
    final props = <String, String>{
      // iOS OpenGL ES：覆盖 media_kit 10bit→33MB BGRA 回退，VT 输出 NV12 零拷贝，
      // 避免 4K 10bit HEVC 掉到约 8fps。
      'hwdec-image-format': 'nv12',
      // 直接渲染：减少帧拷贝。
      'vd-lavc-dr': 'yes',
      // ASS/SSA 特效字幕保留原始排版缩放。
      'sub-ass-override': 'scale',
      // 帧精确 seek。
      'hr-seek': 'yes',
      'framedrop': 'vo',
    };

    // 直播低延迟：不做 HDR 峰值计算与抖动降噪，省电省发热。
    if (!isLive) {
      props['tone-mapping'] = hdr.mpvToneMapping;
      props['hdr-compute-peak'] = lowPowerThermalMode ? 'no' : hdr.computePeak;
      props['gamut-mapping-mode'] = 'perceptual';
      props['dither-depth'] = lowPowerThermalMode ? 'no' : 'auto';
      props['target-colorspace-hint'] = 'yes';
    }
    if (lowPowerThermalMode) {
      props['video-sync'] = 'audio';
    }

    // 人声预设：off 时不写 af，volume-max 交回会话层音量 boost。
    if (vocal != VocalLoudnessPreset.off) {
      props['af'] = vocal.audioFilter;
      props['volume-max'] = '${vocal.volumeMax}';
    }
    return props;
  }

  /// 把增强属性逐条写到当前内核；单条失败不影响其余属性。
  static Future<void> applyToPlayer(
    MpvPropertySetter setter, {
    IosHdrToneMappingMode hdr = IosHdrToneMappingMode.auto,
    VocalLoudnessPreset vocal = VocalLoudnessPreset.off,
    bool lowPowerThermalMode = false,
    bool isLive = false,
  }) async {
    final props = buildEnhancedProperties(
      hdr: hdr,
      vocal: vocal,
      lowPowerThermalMode: lowPowerThermalMode,
      isLive: isLive,
    );
    for (final entry in props.entries) {
      try {
        await setter(entry.key, entry.value);
      } catch (_) {
        // 个别属性在部分平台/版本不存在，跳过不拖垮整段配置。
      }
    }
  }

  /// 热更人声增强，不重启播放。
  static Future<void> applyVocalLoudness(
    MpvPropertySetter setter,
    VocalLoudnessPreset preset,
  ) async {
    if (preset == VocalLoudnessPreset.off) {
      await setter('af', '');
      return;
    }
    await setter('af', preset.audioFilter);
    await setter('volume-max', '${preset.volumeMax}');
  }
}
