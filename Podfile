platform :ios, '26.0'

target 'YueYue' do
  pod 'LookinServer', :subspecs => ['Swift'], :configurations => ['Debug']
end

# LookinServer 1.2.8 declares iOS 9, which Xcode 27 no longer builds.
post_install do |installer|
  installer.pods_project.targets.each do |target|
    next unless target.name == 'LookinServer'

    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '26.0'
    end
  end
end
