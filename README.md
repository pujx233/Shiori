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

Google 无需登录，服务可能限流。使用 Codex 需先安装并登录 Codex，点击「模型 ▸」可选择模型与推理档位。

### 从 1.x 升级到 2.0

第一次跨版本请手动安装 DMG。1.x 内置更新器在新版启动失败时可能无法恢复旧版，因此旧版检查更新时可能提示「发行信息不完整」。

1. 退出 Shiori，在「应用程序」中选中 Shiori，右键选择「压缩」，保留旧版副本。
2. 打开 2.0 的 DMG，将 Shiori 拖进「应用程序」，选择替换。原有作品、词表和修正记录可以继续使用。
3. 启动并翻译一页漫画。若无法启动，解压旧版副本，将旧版 Shiori 放回「应用程序」并替换新版。

### Mac 本地快速识字

安装识字组件时会下载 [manga-ocr-nar-small](https://huggingface.co/muscgab/manga-ocr-nar-small) 的 Core ML 模型和词表。权重采用 CC BY-NC-SA 4.0，仅限非商业用途。升级后如果提示组件缺失，请在「设置」中安装或修复。识字失败时会提示重试，不会切换模型。

首次使用时，Core ML 会在本机编译并缓存模型。之后 Shiori 按批次识字，翻页时复用已加载的模型。气泡定位、日文识别、系统文字复核和背景修复都在本机完成。翻译服务只接收文字及翻译所需的上下文。

## 使用

打开漫画，选好阅读软件和翻译服务，点击「开始阅读」。再次点击可暂停。切到其他软件时保留已有译文，回到漫画后继续翻译。

| 操作 | 快捷键 |
| --- | --- |
| 临时查看原图 | 按住 ⌥ |
| 临时查看译文 | 鼠标指向文字，按住 ⌃⇧ |
| 编辑气泡或框选翻译 | ⌃⌥E |
| 撤销修正 | ⌃⌥Z |
| 重做修正 | ⌃⌥⇧Z |

按 ⌃⌥E 后，点击气泡可以校对原文和译文。漏掉的对白、旁白或拟声词可以直接拖框，整页没有检测到气泡也能框选。松开鼠标后，Shiori 在本机识别框内文字，再用当前服务试译。用 Codex 时会附上翻译所需的文字上下文。

点击「完成」保存到当前作品的这一页。手动画的框用半透明底显示译文，按住 ⌥ 可以对照原图。选中手动框后点「恢复原图」可移除它。点「取消」或按 Esc 不保存试译，已经发给翻译服务的请求仍可能计入用量。

右键菜单栏图标可重新翻译、复制本页译文、修改作品设置或打开设置。

遇到 Google 限流或 Codex 需要重新登录时，Shiori 会暂停自动翻译并保留本页已确认的译文。按提示等待或重新登录后，回到同一页，右键选择「补译本页」补齐缺句。如果没有一句译成功，可以直接重新开始阅读。

Codex 默认整页发一次请求，漏译时可能补发。一句译文和对应的去字图都准备好后，Shiori 就能把它画到原图上。无法安全去字的地方保留原图，按住 ⌃⇧ 并指向文字可以查看译文。

用 Codex 时，右键菜单栏图标可以调整以下选项。

- **逐个显示气泡** 默认开启。第一句准备好就显示。多句集中到达时，其余气泡按阅读顺序在约 0.42 秒内陆续出现，不增加请求次数。回看缓存页、编辑气泡或开启系统的「减少动态效果」时，直接显示已有译文。
- **快速模式（Fast）** 适用于 Shiori 中的所有 Codex 模型。切换模型会保留开关状态。默认关闭，开启后可能消耗更多额度。[查看 OpenAI 的用量说明](https://developers.openai.com/codex/speed/)
- **分批翻译** 默认关闭。开启后，密集页如果有足够的已核对气泡，会先发开头的 3 到 4 个，再发其余文字。这会多用一次请求。两批可能先后到达，也可能同时到达。首批缺少后文时，可用「重新翻译」按整页上下文重译。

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

应用生成在 `build/Shiori.app`，安装前退出正在运行的 Shiori。要保留现有构建，可指定独立目录并执行离线回归测试。

```sh
SHIORI_BUILD_DIR="$PWD/build/2.0-test" ./BUILD.command
SHIORI_TEST_APP="$PWD/build/2.0-test/Shiori.app" Tests/run.zsh
```

测试使用已有的本地识字环境，也可以用 `SHIORI_TEST_PYTHON` 指定安装了识字依赖的 Python。以下命令可在需要时另行生成 DMG。

```sh
python3 Scripts/create_dmg.py build/Shiori.app
```

在空目录中生成整套安装文件时，给上面的命令加 `--with-update` 和 `--output 目录/Shiori-2.0.0-macOS-arm64.dmg`。2.x 的应用内更新使用 `Shiori-<版本>-macOS-arm64-v2.zip` 和 `SHA256SUMS`。保留文件名中的 `-v2`，避免触发 1.x 的更新脚本。

## 致谢

识字与去字使用 [manga-ocr-nar-small](https://huggingface.co/muscgab/manga-ocr-nar-small)、[Mokuro 的文字检测器](https://github.com/kha-white/mokuro)、[LaMa](https://github.com/advimman/lama) 和 [simple-lama-inpainting](https://github.com/enesmsahin/simple-lama-inpainting)。

功能与界面参考了 [BallonsTranslator](https://github.com/dmMaze/BallonsTranslator)、[Koharu](https://github.com/koharu-rs/koharu)、[manga-image-translator](https://github.com/zyddnys/manga-image-translator)、[manga-translator-ui](https://github.com/hgmzhn/manga-translator-ui)、[Mokuro Reader](https://github.com/Gnathonic/mokuro-reader)、[Easydict](https://github.com/tisfeng/Easydict)、[Ice](https://github.com/jordanbaird/Ice) 和 [Settings](https://github.com/sindresorhus/Settings)。
