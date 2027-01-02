enum DockStyle { floating, classic }

enum DockMaterial { solid, frosted, liquidGlass, clearGlass, particleDots }

const dockOpacityMin = 0.2;
const dockOpacityMax = 1.0;
const dockDefaultSolidOpacity = 1.0;
const dockDefaultFrostedOpacity = 0.72;
const dockDefaultLiquidGlassOpacity = 0.70;
const dockDefaultClearGlassOpacity = 0.45;
const dockDefaultParticleDotsOpacity = 0.70;

class DockPreferences {
  const DockPreferences({
    this.style = DockStyle.floating,
    this.floatingMaterial = DockMaterial.liquidGlass,
    DockMaterial classicMaterial = DockMaterial.frosted,
    this.autoHide = true,
    this.solidOpacity = dockDefaultSolidOpacity,
    this.frostedOpacity = dockDefaultFrostedOpacity,
    this.liquidGlassOpacity = dockDefaultLiquidGlassOpacity,
    this.clearGlassOpacity = dockDefaultClearGlassOpacity,
    this.particleDotsOpacity = dockDefaultParticleDotsOpacity,
  }) : classicMaterial =
           classicMaterial == DockMaterial.solid ||
                   classicMaterial == DockMaterial.frosted
               ? classicMaterial
               : DockMaterial.frosted;

  final DockStyle style;
  final DockMaterial floatingMaterial;
  final DockMaterial classicMaterial;
  final bool autoHide;
  final double solidOpacity;
  final double frostedOpacity;
  final double liquidGlassOpacity;
  final double clearGlassOpacity;
  final double particleDotsOpacity;

  double opacityFor(DockMaterial target) => switch (target) {
    DockMaterial.solid => solidOpacity,
    DockMaterial.frosted => frostedOpacity,
    DockMaterial.liquidGlass => liquidGlassOpacity,
    DockMaterial.clearGlass => clearGlassOpacity,
    DockMaterial.particleDots => particleDotsOpacity,
  };

  DockMaterial get material =>
      style == DockStyle.floating ? floatingMaterial : classicMaterial;

  double get opacity => opacityFor(material);

  static double _clampOpacity(double value) =>
      value.clamp(dockOpacityMin, dockOpacityMax).toDouble();

  static double _readOpacity(Object? raw, double fallback) =>
      raw is num && raw.isFinite ? _clampOpacity(raw.toDouble()) : fallback;

  static bool _isValidOpacity(Object? raw) =>
      raw is num &&
      raw.isFinite &&
      raw >= dockOpacityMin &&
      raw <= dockOpacityMax;

  DockPreferences withOpacity(double value, [DockMaterial? target]) {
    final next = _clampOpacity(value);
    return switch (target ?? material) {
      DockMaterial.solid => copyWith(solidOpacity: next),
      DockMaterial.frosted => copyWith(frostedOpacity: next),
      DockMaterial.liquidGlass => copyWith(liquidGlassOpacity: next),
      DockMaterial.clearGlass => copyWith(clearGlassOpacity: next),
      DockMaterial.particleDots => copyWith(particleDotsOpacity: next),
    };
  }

  DockPreferences copyWith({
    DockStyle? style,
    DockMaterial? material,
    bool? autoHide,
    double? solidOpacity,
    double? frostedOpacity,
    double? liquidGlassOpacity,
    double? clearGlassOpacity,
    double? particleDotsOpacity,
  }) => DockPreferences(
    style: style ?? this.style,
    floatingMaterial: (style ?? this.style) == DockStyle.floating
        ? material ?? floatingMaterial
        : floatingMaterial,
    classicMaterial: (style ?? this.style) == DockStyle.classic
        ? material ?? classicMaterial
        : classicMaterial,
    autoHide: autoHide ?? this.autoHide,
    solidOpacity: solidOpacity == null
        ? this.solidOpacity
        : _clampOpacity(solidOpacity),
    frostedOpacity: frostedOpacity == null
        ? this.frostedOpacity
        : _clampOpacity(frostedOpacity),
    liquidGlassOpacity: liquidGlassOpacity == null
        ? this.liquidGlassOpacity
        : _clampOpacity(liquidGlassOpacity),
    clearGlassOpacity: clearGlassOpacity == null
        ? this.clearGlassOpacity
        : _clampOpacity(clearGlassOpacity),
    particleDotsOpacity: particleDotsOpacity == null
        ? this.particleDotsOpacity
        : _clampOpacity(particleDotsOpacity),
  );

  factory DockPreferences.fromJson(Map<String, dynamic> json) {
    final style =
        DockStyle.values.asNameMap()[json['style']] ?? DockStyle.floating;
    final materials = DockMaterial.values.asNameMap();
    final legacy = materials[json['material']];
    return DockPreferences(
      style: style,
      floatingMaterial:
          materials[json['floatingMaterial']] ??
          (style == DockStyle.floating ? legacy : null) ??
          DockMaterial.liquidGlass,
      classicMaterial:
          materials[json['classicMaterial']] ??
          (style == DockStyle.classic ? legacy : null) ??
          DockMaterial.frosted,
      autoHide: switch (json['autoHide']) {
        final bool value => value,
        _ => true,
      },
      solidOpacity: _readOpacity(json['solidOpacity'], dockDefaultSolidOpacity),
      frostedOpacity: _readOpacity(
        json['frostedOpacity'],
        dockDefaultFrostedOpacity,
      ),
      liquidGlassOpacity: _readOpacity(
        json['liquidGlassOpacity'],
        dockDefaultLiquidGlassOpacity,
      ),
      clearGlassOpacity: _readOpacity(
        json['clearGlassOpacity'],
        dockDefaultClearGlassOpacity,
      ),
      particleDotsOpacity: _readOpacity(
        json['particleDotsOpacity'],
        dockDefaultParticleDotsOpacity,
      ),
    );
  }

  Map<String, Object?> toJson() => {
    'style': style.name,
    'material': material.name,
    'floatingMaterial': floatingMaterial.name,
    'classicMaterial': classicMaterial.name,
    'autoHide': autoHide,
    'solidOpacity': solidOpacity,
    'frostedOpacity': frostedOpacity,
    'liquidGlassOpacity': liquidGlassOpacity,
    'clearGlassOpacity': clearGlassOpacity,
    'particleDotsOpacity': particleDotsOpacity,
  };

  static bool isValidBackupJson(Object? raw) {
    if (raw is! Map) return false;
    if (raw.containsKey('style') &&
        !DockStyle.values.asNameMap().containsKey(raw['style'])) {
      return false;
    }
    final materials = DockMaterial.values.asNameMap();
    for (final key in const [
      'material',
      'floatingMaterial',
      'classicMaterial',
    ]) {
      if (raw.containsKey(key) && !materials.containsKey(raw[key])) {
        return false;
      }
    }
    if (raw['classicMaterial'] != null &&
        raw['classicMaterial'] != DockMaterial.solid.name &&
        raw['classicMaterial'] != DockMaterial.frosted.name) {
      return false;
    }
    if (raw.containsKey('autoHide') && raw['autoHide'] is! bool) {
      return false;
    }
    for (final key in const [
      'solidOpacity',
      'frostedOpacity',
      'liquidGlassOpacity',
      'clearGlassOpacity',
      'particleDotsOpacity',
    ]) {
      if (raw.containsKey(key) && !_isValidOpacity(raw[key])) {
        return false;
      }
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DockPreferences &&
          style == other.style &&
          floatingMaterial == other.floatingMaterial &&
          classicMaterial == other.classicMaterial &&
          autoHide == other.autoHide &&
          solidOpacity == other.solidOpacity &&
          frostedOpacity == other.frostedOpacity &&
          liquidGlassOpacity == other.liquidGlassOpacity &&
          clearGlassOpacity == other.clearGlassOpacity &&
          particleDotsOpacity == other.particleDotsOpacity;

  @override
  int get hashCode => Object.hash(
    style,
    floatingMaterial,
    classicMaterial,
    autoHide,
    solidOpacity,
    frostedOpacity,
    liquidGlassOpacity,
    clearGlassOpacity,
    particleDotsOpacity,
  );
}
