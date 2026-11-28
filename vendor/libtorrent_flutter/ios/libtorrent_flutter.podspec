Pod::Spec.new do |s|
  s.name = 'libtorrent_flutter'
  s.version = '2.0.1'
  s.summary = 'Vendored libtorrent bindings for FluxDown mobile.'
  s.homepage = 'https://github.com/ayman708-UX/libtorrent_flutter'
  s.license = { :type => 'GPL-3.0', :file => '../LICENSE' }
  s.author = { 'ayman708-UX' => 'ayman@example.com' }
  s.source = { :path => '.' }
  s.dependency 'Flutter'
  s.frameworks = 'SystemConfiguration'
  s.platform = :ios, '13.0'
  s.swift_version = '5.0'
  s.source_files = 'Classes/**/*.swift'
  s.vendored_frameworks = 'libtorrent_flutter.xcframework'
  # 作者: long。FFI 用 dlsym 查找桥接符号，两个平台切片必须完整链接，不能被静态链接器裁剪。
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'OTHER_LDFLAGS[sdk=iphoneos*]' => '-force_load "$(PODS_TARGET_SRCROOT)/libtorrent_flutter.xcframework/ios-arm64/liblibtorrent_flutter.a"',
    'OTHER_LDFLAGS[sdk=iphonesimulator*]' => '-force_load "$(PODS_TARGET_SRCROOT)/libtorrent_flutter.xcframework/ios-arm64_x86_64-simulator/liblibtorrent_flutter.a"',
  }
end
