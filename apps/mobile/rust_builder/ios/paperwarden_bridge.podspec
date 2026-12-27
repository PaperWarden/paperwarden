#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint paperwarden_bridge.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'paperwarden_bridge'
  s.version          = '0.0.1'
  s.summary          = 'Builds the PaperWarden Rust core for iOS.'
  s.description      = <<-DESC
Builds the PaperWarden Rust bridge crate with Cargokit and links it statically.
                       DESC
  s.homepage         = 'https://github.com/PaperWarden/paperwarden'
  s.license          = { :type => 'Apache-2.0' }
  s.author           = 'PaperWarden maintainers'

  # This will ensure the source files in Classes/ are included in the native
  # builds of apps using this FFI plugin. Podspec does not support relative
  # paths, so Classes contains a forwarder C file that relatively imports
  # `../src/*` so that the C sources can be shared among all target platforms.
  s.source           = { :path => '.' }
  s.source_files = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '11.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  s.script_phase = {
    :name => 'Build Rust library',
    # First argument is relative path to the `rust` folder, second is name of rust library
    :script => 'sh "$PODS_TARGET_SRCROOT/../cargokit/build_pod.sh" ../../../../core/crates/bridge paperwarden_bridge',
    :execution_position => :before_compile,
    :input_files => ['${BUILT_PRODUCTS_DIR}/cargokit_phony'],
    # Let XCode know that the static library referenced in -force_load below is
    # created by this build step.
    :output_files => ["${BUILT_PRODUCTS_DIR}/libpaperwarden_bridge.a"],
  }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    # Flutter.framework does not contain a i386 slice.
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    # The store links iOS's own SQLite (ADR-0006, amended 2026-11-30). Rust's
    # link request does not travel with a static library, so it is made here.
    # The same goes for the C++ library, which qpdf needs when its sources are
    # there (scripts/fetch_qpdf.py).
    'OTHER_LDFLAGS' => '-force_load ${BUILT_PRODUCTS_DIR}/libpaperwarden_bridge.a -lsqlite3 -lc++',
  }
  s.libraries = 'sqlite3', 'c++'
  # PDFium (#91, ADR-0007): iOS has no isolated process, so the core loads
  # it in the app, behind its pre-check. CocoaPods embeds and signs the
  # framework in Runner.app/Frameworks. It is built, from the pinned and
  # verified downloads, by scripts/make_pdfium_xcframework.sh; without it the
  # app builds with no PDFium and the viewer says it cannot show the file.
  s.vendored_frameworks = 'Frameworks/pdfium.xcframework'
end