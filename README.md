<p align="center"><img src="Resources/AppIcon.png" width="94" alt="帧间图标"></p>
<h1 align="center">帧间 · ZhenJian</h1>
<p align="center">在 Mac 上一起浏览照片、整理相簿、接着看上次的视频。</p>
<p align="center">macOS 13+ · Apple Silicon 与 Intel · MIT</p>
<p align="center"><a href="https://github.com/xuehanyuan/ZhenJian/releases">下载 macOS 通用版</a> · <a href="https://github.com/xuehanyuan/ZhenJian">查看源码</a></p>

![帧间媒体库，照片和视频按网格混合排列](docs/library.jpg)

## 开始使用

从媒体库右上角的文件夹按钮添加照片和视频，也可以把文件直接拖进主页。选择「照片」逐张查看，切到「视频」浏览宽幅预览。点击「继续观看」可以回到上次停下的位置。

- **整理媒体**　右键卡片可以重命名、收藏、调整顺序、在 Finder 中显示或移出媒体库。
- **创建相簿**　在「相簿」里点「新建相簿」，输入名称并选取照片和视频。在相簿中播放时，播放列表只包含这本相簿里的视频。
- **后台播放**　在「设置 → 播放」开启后台播放。视频播放时返回媒体库或关闭窗口，声音会继续。点击 Dock 图标可重新打开窗口，按 ⌘Q 退出应用。
- **播放控制**　空格播放或暂停，⌘O 打开视频，⌃⌘F 切换全屏，⌘, 打开设置。

![相簿列表，封面来自各相簿中的媒体](docs/albums.jpg)

以上截图使用程序生成的风景插画和视频。

## 本地文件与隐私

帧间在本机记录文件路径、相簿、收藏、显示名称和播放进度。添加媒体时会保留原文件的位置。重命名只改变库内的显示名称，移出媒体库或删除相簿不会删除磁盘上的原文件。移动文件后，帧间可能需要你重新定位它。

## 从源码构建

在 Mac 上准备 Xcode 命令行工具、Node.js 24（含 npm）和通过 rustup 安装的 Rust 1.85 或更高版本。构建脚本会同时编译两种架构。

```sh
git clone https://github.com/xuehanyuan/ZhenJian.git
cd ZhenJian
rustup target add aarch64-apple-darwin x86_64-apple-darwin
npm ci
npm run typecheck
npm run build
open Build/帧间.app
```

首次构建会从 VideoLAN 下载 VLCKit 3.7.3 并校验 SHA-256，缓存保存在 `Build/`。GitHub Releases 提供 Apple Silicon 与 Intel 通用版应用压缩包。应用采用临时签名，未经 Apple 公证，首次打开时 macOS 可能需要你在系统设置中允许打开。应用使用 Swift 和 AppKit 管理窗口与播放，内嵌 WebKit 呈现 React 界面，Rust 静态库提供播放逻辑。实际可播放的格式取决于文件编码和系统支持。

## 运行测试

```sh
cargo test --locked --manifest-path Engine/Cargo.toml
npm test
```

`npm test` 需要先构建应用，并安装带 libx264 的 FFmpeg。它会生成临时 MP4 和 MKV，打开独立的测试窗口，验证播放、续播、后台播放、照片和相簿。测试时请保持桌面会话可用。

另外可以运行 `bash Tests/run.sh controls` 检查窄窗口控件布局，或将参数换成 `geometry`、`geometry-mkv` 和 `perf`，分别检查两种播放路径的画面对齐及缩放性能。

## 许可

原创代码采用 [MIT 许可证](LICENSE)。依赖及再分发说明见[第三方组件](THIRD_PARTY.md)。
