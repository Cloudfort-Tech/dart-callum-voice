#
# Be sure to run `pod lib lint cloudfort_callum.podspec' to ensure this is a
# valid spec before submitting.
#
Pod::Spec.new do |s|
  s.name             = 'cloudfort_callum'
  s.version          = '0.0.1'
  s.summary          = 'Callum real-time voice chat SDK for Flutter.'

  s.description      = <<-DESC
Protocol v2 voice chat for Flutter apps on the Callum relay: Opus with
in-band FEC, authenticated UDP data plane, 3D spatial mixing and measured
latency. Native side provides AVAudioEngine capture and playback.
                       DESC

  s.homepage         = 'https://cloudfort.ir'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Cloudfort' => 'https://cloudfort.ir' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  # setVoiceProcessingEnabled and the playAndRecord/voiceChat session API are
  # well below this; 12.0 matches the modern Flutter iOS floor.
  s.platform         = :ios, '12.0'
  s.swift_version    = '5.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
end
