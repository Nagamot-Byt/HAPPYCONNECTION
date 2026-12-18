#
# Shared iOS/macOS podspec for the embedded RDP backend.
#
# macOS links FreeRDP 3 from Homebrew when it is installed. iOS links prebuilt
# static FreeRDP libraries only when MEDLINK_FREERDP_IOS_DIR points to a
# matching build (headers in include/freerdp3 and include/winpr3, libraries in
# lib/). Without FreeRDP the plugin still compiles and reports the embedded
# engine as unavailable, so the app falls back to the external RDP client.
#
Pod::Spec.new do |s|
  s.name             = 'medlink_rdp_darwin'
  s.version          = '0.2.1'
  s.summary          = 'Embedded FreeRDP 3 session backend for MedLink Connect.'
  s.description      = <<-DESC
Embedded FreeRDP 3 engine and Flutter texture for the MedLink Connect RDP
session on macOS and iOS.
                       DESC
  s.homepage         = 'https://github.com/Nagamot-Byt/HAPPYCONNECTION'
  s.license          = { :type => 'Proprietary', :text => 'Copyright (c) 2026 MedLink Connect.' }
  s.author           = { 'MedLink Connect' => 'dev@medlinkconnect.invalid' }
  s.source           = { :path => '.' }

  s.source_files        = 'Classes/**/*.{h,mm}', 'engine/**/*.{h,cc}'
  s.public_header_files = 'Classes/**/*.h'
  s.frameworks          = 'CoreVideo', 'Foundation'
  s.libraries           = 'c++'
  s.requires_arc        = true

  s.ios.deployment_target = '12.0'
  s.osx.deployment_target = '10.14'
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'

  # Note: do not set CLANG_CXX_LIBRARY here. Xcode already defaults to libc++,
  # and a root + per-platform copy makes CocoaPods emit "libc++ libc++".
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17',
  }
  ios_xcconfig = {
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) MEDLINK_DISABLE_AUDIO=1',
  }
  osx_xcconfig = {
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) MEDLINK_DISABLE_AUDIO=1',
  }

  # --- macOS: FreeRDP 3 from Homebrew ---------------------------------------
  freerdp_prefix = begin
    prefix = `brew --prefix freerdp 2>/dev/null`.strip
    candidates = [prefix, ENV['MEDLINK_FREERDP_DIR'], '/opt/homebrew/opt/freerdp', '/usr/local/opt/freerdp']
    candidates.compact.find do |dir|
      !dir.empty? && File.exist?(File.join(dir, 'include', 'freerdp3', 'freerdp', 'freerdp.h'))
    end
  rescue StandardError
    nil
  end

  if freerdp_prefix
    freerdp_include = File.join(freerdp_prefix, 'include', 'freerdp3')
    winpr_include = File.join(freerdp_prefix, 'include', 'winpr3')
    freerdp_lib = File.join(freerdp_prefix, 'lib')
    osx_xcconfig = osx_xcconfig.merge({
      'HEADER_SEARCH_PATHS' => "\"#{freerdp_include}\" \"#{winpr_include}\" $(inherited)",
      'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) MEDLINK_DISABLE_AUDIO=1 MEDLINK_HAVE_FREERDP=1',
    })
    # The pod is a static library, so the FreeRDP link flags must also reach the
    # Runner app target, which is where the final link happens.
    s.osx.xcconfig = {
      'LIBRARY_SEARCH_PATHS' => "\"#{freerdp_lib}\" $(inherited)",
      'OTHER_LDFLAGS' => '$(inherited) -lfreerdp3 -lfreerdp-client3 -lwinpr3',
    }
  else
    warn '[medlink_rdp_darwin] FreeRDP 3 was not found (brew install freerdp); macOS builds will use the external RDP client.'
  end

  # --- iOS: prebuilt FreeRDP static libraries --------------------------------
  ios_prefix = ENV['MEDLINK_FREERDP_IOS_DIR'].to_s
  if !ios_prefix.empty? &&
     File.exist?(File.join(ios_prefix, 'include', 'freerdp3', 'freerdp', 'freerdp.h')) &&
     File.directory?(File.join(ios_prefix, 'lib'))
    ios_include = File.join(ios_prefix, 'include', 'freerdp3')
    ios_winpr_include = File.join(ios_prefix, 'include', 'winpr3')
    ios_lib = File.join(ios_prefix, 'lib')
    ios_xcconfig = ios_xcconfig.merge({
      'HEADER_SEARCH_PATHS' => "\"#{ios_include}\" \"#{ios_winpr_include}\" $(inherited)",
      'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) MEDLINK_DISABLE_AUDIO=1 MEDLINK_HAVE_FREERDP=1',
    })
    s.ios.xcconfig = {
      'LIBRARY_SEARCH_PATHS' => "\"#{ios_lib}\" $(inherited)",
      'OTHER_LDFLAGS' => '$(inherited) -lfreerdp3 -lfreerdp-client3 -lwinpr3',
    }
  else
    warn '[medlink_rdp_darwin] No iOS FreeRDP build (MEDLINK_FREERDP_IOS_DIR); iOS builds will use the external RDP client.'
  end

  s.ios.pod_target_xcconfig = ios_xcconfig
  s.osx.pod_target_xcconfig = osx_xcconfig
end
