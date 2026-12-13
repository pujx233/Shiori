# Shiori

常驻 macOS 菜单栏的日语漫画翻译工具，翻页后自动识字并在原位置显示中文译文。

| 浅色 | 深色 |
| --- | --- |
| ![浅色界面](Design/Shiori-panel-light.png) | ![深色界面](Design/Shiori-panel-dark.png) |

## 安装

支持 Apple Silicon，macOS 15 及以上。

1. 从 [Releases](https://github.com/pujx233/Shiori/releases/latest) 下载 DMG。
2. 打开后将 Shiori 拖到 Applications。
3. 启动 Shiori，安装识字组件，并按提示开启录屏和辅助功能权限。

Google 可直接使用。使用 Codex 需先安装并登录 Codex，点击「模型 ▸」可选择模型与推理档位。

### Mac 本地快速识字

安装识字组件时会下载 [manga-ocr-nar-small](https://huggingface.co/muscgab/manga-ocr-nar-small) 的 Core ML 模型和词表。权重采用 CC BY-NC-SA 4.0，仅限非商业用途。升级后如果提示组件缺失，请在「设置」中安装或修复。识字失败时会提示重试，不会切换模型。

首次使用时，Core ML 会在本机编译并缓存模型。之后 Shiori 按批次识字，翻页时复用已加载的模型。气泡定位、日文识别、系统文字复核和背景修复都在本机完成。翻译服务只接收文字及翻译所需的上下文。

## 使用

打开漫画，选好阅读软件和翻译服务，点击「开始阅读」；再次点击可暂停。切到其他软件时保留已有译文，回到漫画后继续翻译。

| 操作 | 快捷键 |
| --- | --- |
| 临时查看原图 | 按住 ⌥ |
| 临时查看译文 | 鼠标指向文字，按住 ⌃⇧ |
| 编辑气泡 | ⌃⌥E |
| 撤销修正 | ⌃⌥Z |
| 重做修正 | ⌃⌥⇧Z |

右键可重新翻译、编辑气泡、修改作品设置或打开设置。「阅读」菜单提供重新识字和复制译文。

Codex 默认整页一起翻译，逐个气泡显示译文。右键菜单栏图标可以切换以下功能。

- **快速模式（Fast）** 适用于 Shiori 中的所有 Codex 模型。切换模型会保留开关状态。默认关闭，开启后可能消耗更多额度。[查看 OpenAI 的用量说明](https://developers.openai.com/codex/speed/)
- **分批翻译** 在文字较多时先翻译开头的气泡。首批译文可能缺少后文信息。重新翻译时会使用整页上下文。

「作品设置」可统一人名和称呼，Codex 还可设置翻译风格。阅读时在内存里保留最近两页，气泡修正和作品用词会单独保存。

组件安装、旧版缓存清理和应用更新都在右键的「设置」中。

## 开发

构建需要 Apple Command Line Tools 和 [uv](https://github.com/astral-sh/uv)。

```sh
./SETUP_OCR.command
./BUILD.command
./build/Shiori.app/Contents/MacOS/Shiori --self-test
./INSTALL.command
```

应用生成在 `build/Shiori.app`，安装前退出正在运行的 Shiori。生成 DMG：

```sh
python3 Scripts/create_dmg.py build/Shiori.app
```

## 致谢

识字与去字使用 [manga-ocr-nar-small](https://huggingface.co/muscgab/manga-ocr-nar-small)、[Mokuro 的文字检测器](https://github.com/kha-white/mokuro)、[LaMa](https://github.com/advimman/lama) 和 [simple-lama-inpainting](https://github.com/enesmsahin/simple-lama-inpainting)。

功能与界面参考了 [BallonsTranslator](https://github.com/dmMaze/BallonsTranslator)、[Koharu](https://github.com/koharu-rs/koharu)、[manga-image-translator](https://github.com/zyddnys/manga-image-translator)、[manga-translator-ui](https://github.com/hgmzhn/manga-translator-ui)、[Mokuro Reader](https://github.com/Gnathonic/mokuro-reader)、[Easydict](https://github.com/tisfeng/Easydict)、[Ice](https://github.com/jordanbaird/Ice) 和 [Settings](https://github.com/sindresorhus/Settings)。
