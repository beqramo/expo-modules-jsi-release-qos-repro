Pod::Spec.new do |s|
  s.name           = 'ReleaseQosProbe'
  s.version        = '1.0.0'
  s.summary        = 'Measures how long the main thread waits to schedule work on the JavaScript thread'
  s.author         = ''
  s.homepage       = 'https://github.com/beqramo/expo-modules-jsi-release-qos-repro'
  s.license        = 'MIT'
  s.platforms      = { :ios => '16.4' }
  s.source         = { git: '' }
  s.static_framework = true
  s.dependency 'ExpoModulesCore'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.source_files = '**/*.{h,m,mm,swift}'
end
