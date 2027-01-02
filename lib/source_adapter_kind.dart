// 站源适配器执行类型。对齐 MarcoMovie 四类 spider 执行环境：
// JS/CatVod 脚本、DRPY2 规则、Python 蜘蛛、T4(HTTP) 在线接口。
// 纯类型定义；宿主桥接与适配执行待基线编译通过后接入。

enum SourceAdapterKind {
  js('js', 'JS 脚本'),
  drpy('drpy', 'DRPY2 规则'),
  python('python', 'Python 蜘蛛'),
  t4('t4', 'T4 接口'),
  native('native', '内置原生');

  const SourceAdapterKind(this.id, this.label);

  final String id;
  final String label;

  static SourceAdapterKind? tryParse(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    switch (normalized) {
      case 'js':
      case 'javascript':
      case 'catvod':
        return SourceAdapterKind.js;
      case 'drpy':
      case 'drpy2':
        return SourceAdapterKind.drpy;
      case 'py':
      case 'python':
        return SourceAdapterKind.python;
      case 't4':
      case 'http_t4':
      case 'http':
        return SourceAdapterKind.t4;
      case 'native':
        return SourceAdapterKind.native;
      default:
        return null;
    }
  }

  /// 解析优先级（Local-First）：内置原生 → 本地脚本包 → 自建网关 → 不支持。
  static const List<String> resolutionOrder = [
    'nativeLocal',
    'adapterPack',
    'gateway',
    'unsupported',
  ];
}
