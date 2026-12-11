Pod::Spec.new do |s|
  s.name         = "EncoreKit"
  s.module_name  = "Encore"
  s.version      = "2.11.0"
  s.summary      = "Encore iOS SDK"
  s.homepage     = "https://github.com/EncoreKit/ios-sdk"
  s.license      = { :type => "Proprietary" }
  s.author       = { "Encore" => "support@encorekit.com" }
  s.source       = { :git => "https://github.com/EncoreKit/ios-sdk.git", :tag => "v#{s.version}" }
  s.ios.deployment_target = "14.0"
  s.swift_version = "5.9"
  s.source_files = "Sources/Encore/**/*.swift"
  s.resource_bundles = { "EncoreKit_Privacy" => ["Sources/Encore/PrivacyInfo.xcprivacy"] }

  s.dependency "swift-openapi-runtime", "~> 1.0"

  s.frameworks = "Foundation", "UIKit", "SwiftUI", "Combine", "StoreKit", "CryptoKit", "SafariServices", "AVKit"
end
