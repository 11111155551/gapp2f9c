import 'app_language.dart';
import 'models.dart';

/// 已知需登录才能用的模块（实测声明 account 能力且不登录播不了）。
/// Jordan 决定需登录的不要了：默认过滤隐藏，模块中心可开关显示。
/// 新模块应在 manifest / 在线索引里声明 requiresLogin: true，
/// 不必再往这个清单里加。
const knownLoginModuleIds = {'sorani'};

bool isLoginModuleId(String id) => knownLoginModuleIds.contains(id);

String get loginModuleOfflineHint => tr('该站源需登录，已下线，请切换其他站源');

class DynamicHostPolicy {
  const DynamicHostPolicy({
    required this.mode,
    this.sources = const [],
    this.max = 4,
    this.httpsOnly = true,
    this.includeSubdomains = false,
    this.active = const [],
  });
  factory DynamicHostPolicy.fromJson(Map<String, dynamic> json) =>
      DynamicHostPolicy(
        mode: json['mode'] as String? ?? '',
        sources: (json['sources'] as List? ?? const [])
            .whereType<String>()
            .toList(),
        max: json['max'] as int? ?? 4,
        httpsOnly: json['httpsOnly'] != false,
        includeSubdomains: json['includeSubdomains'] == true,
        active: (json['active'] as List? ?? const [])
            .whereType<String>()
            .toList(),
      );
  final String mode;
  final List<String> sources;
  final int max;
  final bool httpsOnly;
  final bool includeSubdomains;
  final List<String> active;

  bool get isScript => mode == 'script';
  bool get isDiscovered => mode == 'discovered';
}

class SourceModule {
  const SourceModule({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.api = 1,
    this.hosts = const [],
    this.dynamicHosts,
    this.capabilities = const [],
    this.adult = false,
    this.requiresLogin = false,
    this.installed = false,
    this.bundled = false,
    this.previous = '',
    this.token = '',
    this.error = '',
    this.runtime = '',
    this.configUrl = '',
  });
  factory SourceModule.fromJson(Map<String, dynamic> json) => SourceModule(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    description: json['description'] as String? ?? '',
    api: json['api'] as int? ?? 1,
    hosts: (json['hosts'] as List? ?? const []).whereType<String>().toList(),
    dynamicHosts: json['dynamicHosts'] is Map<String, dynamic>
        ? DynamicHostPolicy.fromJson(
            json['dynamicHosts'] as Map<String, dynamic>,
          )
        : null,
    capabilities: (json['capabilities'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    adult: json['adult'] == true,
    requiresLogin: json['requiresLogin'] == true,
    installed: json['installed'] == true,
    bundled: json['bundled'] == true,
    previous: json['previous'] as String? ?? '',
    token: json['token'] as String? ?? '',
    error: json['error'] as String? ?? '',
    runtime: json['runtime'] as String? ?? '',
    configUrl: json['configUrl'] as String? ?? '',
  );
  final String id;
  final String name;
  final String version;
  final String description;
  final int api;
  final List<String> hosts;
  final DynamicHostPolicy? dynamicHosts;
  final List<String> capabilities;
  final bool adult;

  /// manifest 声明需登录（requiresLogin）或能力含 requiresLogin。
  final bool requiresLogin;
  final bool installed;

  /// 这个标识在安装包里自带（内置站源）。
  final bool bundled;
  final String previous;
  final String token;
  final String error;

  /// 模块运行时：空/js 为糖果模块，catvod-js 为 FongMi JS 爬虫，
  /// catvod-python 为 Python 爬虫（安卓/PC 内置引擎）。
  final String runtime;

  /// 爬虫站点所属的订阅配置地址（导入时记录），普通模块为空。
  final String configUrl;

  /// 需登录模块：声明或已知清单命中。account 能力只是支持登录
  /// （如红果设备注册），不算需登录。
  bool get loginRequired =>
      requiresLogin ||
      capabilities.contains('requiresLogin') ||
      isLoginModuleId(id);

  bool get isCatvod => runtime == 'catvod-js' || runtime == 'catvod-python';
  bool get isAndroidSpider => runtime == 'catvod-python';
}

/// 接口站点（影视配置载入的 Python/JS/type4 站）统一成站源：
/// 全部站源弹窗与影视配置站点同一份列表，不再只有模块站源。
/// 已装才发布；同 id 时原生/安卓爬虫的完整站源优先（见 core_bridge）。
SourceSite? catvodModuleSourceSite(SourceModule module) {
  if (!module.isCatvod || !module.installed || module.id.isEmpty) return null;
  return SourceSite(
    module.id,
    module.name,
    module.description,
    group: 'catvod',
    groupLabel: tr('接口站点'),
    pagedSearch: module.capabilities.contains('search'),
    quickSearch: module.capabilities.contains('quickSearch'),
    recommends: true,
    adult: module.adult,
    vipPrompt: false,
  );
}

/// 首页选站源的文件夹标签：与 Candy 目录 modules、py、js
/// 三文件夹对应。type4/内置/模块归「模块」。
String sourceFolderGroup(SourceModule module) => switch (module.runtime) {
  'catvod-python' => 'Python',
  'catvod-js' => 'JS',
  _ => tr('模块'),
};

/// 文件夹标签固定顺序：全部站源弹窗常显这三签，
/// 某一夹暂时为空也显示，不因只剩模块站源就整排消失。
List<String> get sourceFolderGroups => [tr('模块'), 'Python', 'JS'];

/// 统一站源列表补漏：已装接口站（本地 py/js、远程接口站）
/// 若还没进站源表（表过期/发布漏掉），从模块列表补出来，
/// 与影视配置站点同一份，不再弹窗里只有模块站源。
/// [existingIds] 已在表里的不重复；[enabled] 为启用判定。
List<SourceSite> missingCatvodSources(
  List<SourceModule> modules, {
  required Set<String> existingIds,
  required bool Function(String id) enabled,
}) => [
  for (final module in modules)
    if (!existingIds.contains(module.id) && enabled(module.id))
      ?catvodModuleSourceSite(module),
];

/// 站源类型标注，与影视配置站点列表同口径。
String sourceModuleTypeLabel(SourceModule module) => switch (module.runtime) {
  'catvod-python' => tr('Python 爬虫'),
  'catvod-js' => tr('JS 爬虫 / 接口站'),
  _ => module.bundled ? tr('内置站源') : tr('模块站源'),
};

String describeDynamicHostPolicy(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return '';
  final protocol = policy.httpsOnly ? 'HTTPS' : 'HTTP / HTTPS';
  final summary = policy.isScript
      ? (policy.includeSubdomains
            ? tr('模块可自行注册任意 {0} 公网域名及子域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ])
            : tr('模块可自行注册任意 {0} 公网域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ]))
      : (policy.includeSubdomains
            ? tr('由 {0} 动态发现的 {1} 公网域名及子域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ])
            : tr('由 {0} 动态发现的 {1} 公网域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ]));
  if (!module.capabilities.contains('account')) return summary;
  return '$summary\n${tr('注意：该模块支持账号登录，账号凭证可能发往动态域名')}';
}

bool isDynamicHostWarning(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return false;
  return policy.isScript ||
      !policy.httpsOnly ||
      module.capabilities.contains('account');
}

class ModuleIndexEntry {
  const ModuleIndexEntry({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    this.repo = '',
    this.owner = '',
    this.downloadUrl = '',
    this.adult = false,
    this.requiresLogin = false,
    this.bundled = false,
    this.manifestHash = '',
    this.codeHash = '',
  });
  factory ModuleIndexEntry.fromJson(Map<String, dynamic> json) =>
      ModuleIndexEntry(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
        description: json['description'] as String? ?? '',
        repo: json['repo'] as String? ?? '',
        owner: json['owner'] as String? ?? '',
        downloadUrl: json['downloadUrl'] as String? ?? '',
        adult: json['adult'] == true,
        requiresLogin: json['requiresLogin'] == true,
        bundled: json['bundled'] == true,
        manifestHash:
            (json['sha256'] as Map?)?['manifest.json'] as String? ?? '',
        codeHash: (json['sha256'] as Map?)?['main.js'] as String? ?? '',
      );
  final String id;
  final String name;
  final String version;
  final String description;
  final String repo;
  final String owner;
  final String downloadUrl;
  final bool adult;

  /// 在线索引声明需登录（requiresLogin: true）。
  final bool requiresLogin;
  final bool bundled;
  final String manifestHash;
  final String codeHash;

  bool get loginRequired => requiresLogin || isLoginModuleId(id);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'version': version,
        'description': description,
        'repo': repo,
        'owner': owner,
        'downloadUrl': downloadUrl,
        'adult': adult,
        'requiresLogin': requiresLogin,
        'bundled': bundled,
        'manifestHash': manifestHash,
        'codeHash': codeHash,
      };
}

class ModuleCode {
  const ModuleCode({
    required this.id,
    required this.name,
    required this.version,
    required this.manifest,
    required this.code,
  });
  factory ModuleCode.fromJson(Map<String, dynamic> json) => ModuleCode(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    manifest: json['manifest'] as String? ?? '',
    code: json['code'] as String? ?? '',
  );
  final String id;
  final String name;
  final String version;
  final String manifest;
  final String code;
}

class ModuleStore {
  const ModuleStore(
    this.entries, {
    this.warning = '',
    this.indexSignature = '',
  });
  final List<ModuleIndexEntry> entries;
  final String warning;

  /// 在线索引签名状态：verified（已验签）/ unsigned（未签名，warning
  /// 已带用户可见提示）/ 空（未取到在线索引）。
  final String indexSignature;
}

bool isNewerModuleVersion(String latest, String installed) {
  List<int>? parse(String version) {
    final parts = version.split('.').map(int.tryParse).toList();
    return parts.length == 3 && !parts.contains(null)
        ? parts.cast<int>()
        : null;
  }

  final next = parse(latest);
  final current = parse(installed);
  if (next == null) return false;
  if (current == null) return latest != installed;
  for (var index = 0; index < 3; index++) {
    if (next[index] != current[index]) return next[index] > current[index];
  }
  return false;
}

Map<String, String> get moduleCapabilityNames => {
  'search': tr('搜索'),
  'account': tr('账号登录'),
  'suggestions': tr('搜索联想'),
  'recommendations': tr('推荐'),
  'danmaku': tr('弹幕'),
  'devices': tr('设备注册'),
  'rankings': tr('榜单'),
  'seasons': tr('分季'),
  'cover': tr('封面'),
  'metadata': tr('补充信息'),
  'catalogState': tr('目录状态'),
};

/// FongMi/TVBox 配置里的一个站点；supported 为 false 时 reason 说明原因。
class CatvodSite {
  const CatvodSite({
    required this.raw,
    required this.key,
    required this.name,
    required this.api,
    required this.supported,
    this.type = 0,
    this.reason = '',
  });

  factory CatvodSite.fromJson(Map<String, dynamic> json) => CatvodSite(
    raw: json,
    key: json['key'] as String? ?? '',
    name: json['name'] as String? ?? '',
    api: json['api'] as String? ?? '',
    type: (json['type'] as num?)?.toInt() ?? 0,
    supported: json['supported'] == true,
    reason: json['reason'] as String? ?? '',
  );

  /// 原始站点 JSON，安装时原样回传核心。
  final Map<String, dynamic> raw;
  final String key;
  final String name;
  final String api;

  /// TVBox 站点类型：3 为爬虫（JS/Python），4 为 JSON 接口站。
  final int type;
  final bool supported;
  final String reason;

  /// Python 爬虫（.py，安卓/PC 内置引擎，iOS 内嵌 CPython；
  /// /py/ 下缺点号的 ...py 同样认，与 Go/Dart 分类对齐）。
  bool get isPython {
    final path = api.split('?').first.toLowerCase();
    return path.endsWith('.py') ||
        ((path.contains('/py/') || path.startsWith('py/')) &&
            path.endsWith('py'));
  }
}

String? missingSourceHint(Map<String, int> counts, String unit) {
  final total = counts.values.fold(0, (sum, count) => sum + count);
  return total == 0
      ? null
      : tr('有 {0} {1}来自未安装的站源，在 模块 › 影视配置 载入接口后恢复显示', [total, unit]);
}
