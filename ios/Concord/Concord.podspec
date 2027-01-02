Pod::Spec.new do |spec|
  spec.name = 'Concord'
  spec.version = '0.1.0'
  spec.summary = 'Concord proxy kernel (Rust staticlib) for iOS'
  spec.homepage = 'https://github.com/concord-net/concord'
  spec.author = 'Concord contributors'
  spec.source = { :path => '.' }
  spec.license = { :type => 'GPL-3.0-or-later' }
  spec.ios.deployment_target = '15.5'
  spec.source_files = 'Headers/*.h'
  spec.public_header_files = 'Headers/*.h'
  spec.vendored_frameworks = 'Concord.xcframework'
  spec.static_framework = true
  spec.frameworks = 'Foundation', 'CoreFoundation', 'Security'
  spec.libraries = 'c++'
  spec.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  # Rust staticlib 符号若未被显式引用会被链接器整体剥离；强制保留 FFI 六个符号。
  spec.user_target_xcconfig = {
    'OTHER_LDFLAGS' => '$(inherited) -Wl,-u,_concord_start -Wl,-u,_concord_memory_pressure -Wl,-u,_concord_open_callback -Wl,-u,_concord_send -Wl,-u,_concord_close',
    'STRIP_STYLE' => 'non-global'
  }
end
