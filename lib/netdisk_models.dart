// TV 网盘驱动器模型。对齐 MarcoMovie 四盘映射（脱敏别名），纯数据定义；
// 扫码授权、分享解析、分片代理等适配逻辑待基线编译通过后接入。

/// 网盘提供方。
enum NetdiskProvider {
  quark('quark', '我的夸父', '夸克网盘', '请使用手机「夸克 App」扫码登录'),
  uc('uc', '我的优汐', 'UC网盘', '请使用手机「UC浏览器 App」扫码登录'),
  baidu('baidu', '我的嘟嘟', '百度网盘', '请使用手机「百度网盘 App」扫码登录'),
  ali('ali', '我的阿狸', '阿里云盘', '请使用手机「阿里云盘 App」扫码登录');

  const NetdiskProvider({
    required this.key,
    required this.tvAlias,
    required this.providerName,
    required this.loginHint,
  });

  final String key;
  final String tvAlias;
  final String providerName;
  final String loginHint;

  static NetdiskProvider? byKey(String? key) {
    if (key == null) return null;
    for (final provider in values) {
      if (provider.key == key) return provider;
    }
    return null;
  }
}

/// 网盘扫码登录会话状态（凭据按单次会话隔离，不落全局账号）。
enum NetdiskLoginStatus {
  idle,
  qrReady,
  waiting,
  loggedIn,
  expired,
  failed,
}

/// 网盘媒体条目（分享/目录项）。
class NetdiskItem {
  const NetdiskItem({
    required this.id,
    required this.name,
    this.isDirectory = false,
    this.sizeBytes = 0,
    this.shareUrl = '',
    this.playUrl = '',
    this.thumbnail = '',
  });

  final String id;
  final String name;
  final bool isDirectory;
  final int sizeBytes;
  final String shareUrl;
  final String playUrl;
  final String thumbnail;

  factory NetdiskItem.fromJson(Map<String, dynamic> json) => NetdiskItem(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        isDirectory: json['isDirectory'] == true,
        sizeBytes: (json['sizeBytes'] as num? ?? 0).toInt(),
        shareUrl: (json['shareUrl'] ?? '').toString(),
        playUrl: (json['playUrl'] ?? '').toString(),
        thumbnail: (json['thumbnail'] ?? '').toString(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'isDirectory': isDirectory,
        'sizeBytes': sizeBytes,
        'shareUrl': shareUrl,
        'playUrl': playUrl,
        'thumbnail': thumbnail,
      };
}
