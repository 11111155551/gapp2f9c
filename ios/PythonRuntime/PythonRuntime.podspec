Pod::Spec.new do |spec|
  # 内嵌 CPython 运行时：把官方 Python.xcframework 作为动态框架引入 Runner。
  # 框架由 scripts/fetch_python_ios_framework.py 在 CI 下载解包到本目录；
  # 体积大且可重新下载，Python.xcframework 不入库。
  spec.name = 'PythonRuntime'
  spec.version = '3.15.2'
  spec.summary = 'Embedded CPython runtime for iOS'
  spec.homepage = 'https://github.com/fish2018/guoapp'
  spec.author = 'GuoApp contributors'
  spec.source = { :path => '.' }
  spec.license = { :type => 'See application repository' }
  spec.ios.deployment_target = '15.5'

  spec.vendored_frameworks = 'Python.xcframework'

  # 官方 iOS 链接依赖（对齐 swiftpy Package.swift systemLibraries）：
  # libpython 需要 libiconv / libdl / libpthread / CoreFoundation。
  spec.libraries = 'iconv', 'dl', 'pthread'
  spec.frameworks = 'CoreFoundation'

  spec.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_ALLOW_NON_MODULAR_INCLUDES_IN_FRAMEWORK_MODULES' => 'YES',
  }
end
