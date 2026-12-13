# 第三方组件

帧间的原创代码使用 MIT 许可证。以下组件保留各自的版权声明和许可证。

## 界面与图标

界面使用 React、Radix UI 和 Lucide。确切版本见 [package-lock.json](package-lock.json)。Vite 在构建时将打包进界面的依赖许可写入应用的 `Contents/Resources/Web/Web-LICENSES.md`。

## VLCKit

帧间通过动态链接使用 VideoLAN 的 [VLCKit](https://code.videolan.org/videolan/VLCKit) 3.7.3。VLCKit 及其使用受 GNU LGPL 2.1 约束。框架由构建脚本从 [VideoLAN 官方下载站](https://download.videolan.org/pub/cocoapods/prod/VLCKit-3.7.3-319ed2c0-79128878.tar.xz) 获取，校验值写在 [scripts/vlckit.sh](scripts/vlckit.sh) 中。对应的 [VLCKit 3.7.3 源码](https://code.videolan.org/videolan/VLCKit/-/archive/3.7.3/VLCKit-3.7.3.tar.gz) 可从 VideoLAN 获取。仓库不包含框架二进制文件。

应用包内的 `Contents/Resources/VLCKit-LICENSE.txt` 是随框架提供的许可全文。可使用接口兼容的自编译框架重新构建和调试帧间。将 `FRAME_VLCKIT_PACKAGE` 指向包含 `VLCKit.xcframework` 和 `COPYING.txt` 的目录，然后执行 `bash build.sh`。重新分发框架时，请同时遵守 VLCKit 及其依赖的许可与对应源码提供要求。
