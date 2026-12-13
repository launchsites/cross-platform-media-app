Pod::Spec.new do |s|
  s.name = 'studio_apple'
  s.version = '0.1.0'
  s.summary = 'Local AVFoundation capture engine.'
  s.homepage = 'https://example.invalid/configure-repository-before-distribution'
  s.license = { :type => 'GPL-2.0-or-later', :file => '../../../LICENSE' }
  s.author = { 'Maintainers' => 'configure-before-distribution@example.invalid' }
  s.source = { :path => '.' }
  s.source_files = 'studio_apple/Sources/studio_apple/**/*.swift'
  s.resource_bundles = {
    'studio_apple_privacy' => ['studio_apple/Sources/studio_apple/PrivacyInfo.xcprivacy'],
    'studio_apple_licenses' => ['studio_apple/Sources/studio_apple/Licenses/*.txt']
  }
  s.dependency 'Flutter'
  s.platform = :ios, '17.0'
  s.swift_version = '5.0'
  s.frameworks = 'AVFoundation', 'VideoToolbox', 'UniformTypeIdentifiers', 'UIKit', 'Security', 'CryptoKit', 'ImageIO', 'CoreGraphics', 'AudioToolbox', 'CoreImage', 'Metal', 'AuthenticationServices', 'WebKit'
  if File.directory?(File.join(__dir__, 'studio_apple/Frameworks/TDJson.xcframework'))
    s.vendored_frameworks = 'studio_apple/Frameworks/TDJson.xcframework'
    s.libraries = 'z', 'c++'
    symbols = %w[td_json_client_create td_json_client_send td_json_client_receive td_json_client_execute td_json_client_destroy]
    s.user_target_xcconfig = { 'OTHER_LDFLAGS' => '$(inherited) ' + symbols.map { |symbol| "-Wl,-u,_#{symbol}" }.join(' ') }
  end
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
