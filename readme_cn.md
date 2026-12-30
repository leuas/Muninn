# Muninn

[English](README.md) | **简体中文**

**在 Mac 上指向任意单词，按下 `⌘D`，即可在语境中查词、获取 AI 释义，并一键制成带高亮截图的 Anki 记忆卡片。**

`macOS 13+` · `纯原生 Swift` · `零第三方依赖` · [MIT License](https://www.google.com/search?q=LICENSE)

Muninn 是一款轻量级原生 macOS 状态栏查词、本地 OCR 划词与 Anki 制卡工具——灵感来自 [Lookupper for Windows](https://lookupper.com/)，名字取自北欧神话中象征「记忆」的奥丁渡鸦。

## 效果演示

在屏幕任意位置指向单词并按下 `⌘D`，即刻弹出词典与语境释义，按 `⌘S` 一键收藏带高亮截图的生词卡：

<p align="center">
  <img src="docs/demo-lookup.gif" alt="Muninn 查词浮窗演示" />
</p>

无法精确指到单词时，直接用画笔在屏幕上涂抹任意文字——短语或整句话——Muninn 通过本地 OCR 识别后给出语境释义，并自动收藏到生词本：

<p align="center">
  <img src="docs/demo-brush-phrase.gif" alt="涂抹短语 topped her wish with a cherry 获取语境释义并自动收藏" />
</p>

连续涂抹多段文字，在托盘中确认后合并保存为一张卡片：

<p align="center">
  <img src="docs/demo-brush-multi.gif" alt="连续涂抹两段文字，在 Look-up mode 托盘中点击保存，获得语境释义并收藏" />
</p>

在生词本中集中回顾、编辑上下文例句与高亮截图，并直接导出为 Anki 牌组：

<p align="center">
  <img src="docs/demo-collection.gif" alt="Muninn 生词本与 Anki 卡片演示" />
</p>

一张卡片可以包含多张截图：拖动调整位置、缩放、用滑块裁剪边缘，并在上下堆叠与左右并排之间切换版式：

<p align="center">
  <img src="docs/demo-edit-screenshots.png" width="80%" alt="编辑截图对话框：三张堆叠的截图、拖动缩放、边缘裁剪滑块以及堆叠 / 并排版式切换" />
</p>

顶部状态栏一键快速查词、全屏可点 OCR、打开生词本或调整设置：

<p align="center">
  <img src="docs/demo-menu.gif" width="46%" alt="Muninn 状态栏菜单演示" />
</p>

## 核心特性

- **全场景取词（含不可复制文字）**：优先通过 macOS 辅助功能读取选中文本及上下文（浏览器 / Electron 应用自动无损剪贴板回退）；在游戏、图片、视频字幕或扫描版 PDF 上，自动调用系统本地 **Apple Vision OCR** 识别光标下的单词。
- **全屏可点 OCR 覆盖层**：在空白处按 `⌘D`（或点击 **Scan Screen**），冻结当前屏幕并框出所有识别到的单词，点哪个查哪个；也可以用画笔刷过一段短语或整句。
- **画笔划词翻译（短语 / 整句，支持跨字幕帧）**：按住 `⌃⌥` 再按住 `D`，画笔会跟随指针涂抹单词；松开 `D` 暂停，移到下一行再按住 `D` 继续。松开 `⌃⌥` 后，刷过的内容会加入当前卡片，并保持查词模式：屏幕边缘出现发光边框，顶部显示片段列表，不会遮挡画面；鼠标和 `空格` 仍可控制视频播放，可以继续刷下一帧字幕。按 `回车`（或小键盘 `Enter`）结束本次查词：所有片段会作为一句话翻译（保留原文标点），存为一张卡片（各帧截图自动堆叠），并弹出结果窗口，同时退出查词模式；`Esc` 则放弃。画笔快捷键可自定义；句子翻译需要在设置中开启 AI 翻译。
- **专为真实阅读优化**：自动拼接**跨行连字符断词**（如 `bar-` + `coded` → `barcoded`、`fault-` + `tolerant` → `fault-tolerant`），按文本栏自动过滤侧边栏干扰，并按段落边缘自适应紧致裁剪截图，同时在截图和例句中高亮目标词。
- **流畅无闪烁查词**：内置内存缓存，优先拉取结构化英英词典（[Free Dictionary API](https://dictionaryapi.dev/) + [Wiktionary](https://www.wiktionary.org/)，离线自动回退至 **macOS 系统词典**），同时后台并行请求可选的 **BYOK AI** 语境翻译，互不阻塞。
- **完整的 Anki 制卡闭环**：弹窗内按 `⌘S` 收藏生词，在生词本中搜索、筛选并编辑任意卡片字段；支持直接导出带精美浅/深色排版与内嵌高亮截图的 **`.apkg`** 牌组包，以及 `.tsv`、`.csv` 和 **AnkiConnect** 一键同步。
- **原生轻量、隐私本地化**：纯 Swift / AppKit / SwiftUI 编写（应用体积仅约 4 MB），零第三方库、零遥测，所有生词与截图均保存在本地 `~/Library/Application Support/Muninn/`。

## 快速开始

### 方式一：直接下载预编译版本（推荐）

1. 前往 [GitHub 最新发布页](https://github.com/leuas/Muninn/releases/latest) 下载 `Muninn.zip`。
2. 解压后将 **Muninn.app** 拖入 `/Applications/`（应用程序）文件夹。
3. 由于应用采用本地自签名（未购买 Apple 开发者公证），首次运行前在终端执行一次解除隔离命令即可打开：

```bash
xattr -cr /Applications/Muninn.app
open /Applications/Muninn.app
```

### 方式二：从源码编译

环境要求：**macOS 13 (Ventura) 或更高版本**，以及 **Xcode Command Line Tools**（`xcode-select --install`）。无需安装完整版 Xcode、CocoaPods 或任何第三方依赖。

```bash
git clone https://github.com/leuas/Muninn.git
cd Muninn
chmod +x build_app.sh
./build_app.sh
open build/Muninn.app
```

安装到应用程序目录：

```bash
cp -R build/Muninn.app /Applications/
```

## 系统权限

请在 **系统设置 → 隐私与安全性**（或直接在 **Muninn → Settings** 中点击快捷跳转）开启以下权限：

1. **辅助功能（Accessibility）**：按下 `⌘D` 时读取其他应用中的选中文字与上下文。
2. **录屏与系统录音（Screen Recording）**：用于光标 OCR、全屏可点 OCR 以及保存带高亮的卡片截图。

## 使用说明

| 快捷键 / 操作 | 功能说明 |
| :--- | :--- |
| **`⌘D`** *(可自定义)* | 查询选中单词或光标处的单词；若光标处无单词，则自动弹出全屏可点 OCR 覆盖层。 |
| **按住 `⌃⌥` + 按住 `D`** *(可自定义)* | 画笔：按住 `D` 时画笔跟随指针涂抹；松开 `D` 暂停并可移动到别处，再按住继续添加。松开 `⌃⌥` 将刷过的内容加入当前卡片（查词模式：屏幕边缘发光并显示片段列表，鼠标和 `空格` 仍可正常使用），之后可继续刷其他字幕帧。 |
| **`回车` / `Enter`** *(查词模式)* | 结束本次查词：将所有片段作为一句话翻译，存为一张卡片（各帧截图堆叠），弹出结果窗口并退出查词模式。使用 Muninn 自己的查词弹窗、生词本或设置窗口时，`回车` 和 `Esc` 在该窗口中正常使用，已刷的片段会保留。 |
| **`⌘S`** *(在查词弹窗内)* | 将当前单词、上下文例句、AI 语境释义及高亮截图保存到生词本。 |
| **`Esc`** | 关闭查词弹窗、全屏 OCR 覆盖层或画笔；在查词模式下放弃所有片段。 |
| **顶部状态栏图标** | 快速手动查词、触发**全屏扫描（OCR）**、打开**生词本与导出**或进入**设置**。 |

在 **Settings** 中可自由切换取词模式：**Auto（划词优先 → 光标 OCR 回退）**、**仅划词** 或 **仅 OCR**。

在 **Settings → About Muninn** 中可查看当前版本号、构建号和作者，也可以直接打开 GitHub 仓库。

### OCR 识别与纠错

- 在 **Settings → On-Device Text Recognition (OCR) → OCR Language** 中选择识别语言，不影响 AI 翻译设置。**Active OCR** 显示 Vision 当前模型实际支持的语言。精确识别（Accurate）失败后，正常重启即可尝试下一个兼容模型；勾选 **Retest Accurate OCR on next launch** 则会从版本 3 重新检测。
- 光标查词先识别 160pt 高的区域，没命中、大字号或跨行断词时，再从同一帧扩到 640pt。快速识别在密集正文中跳过反色处理，在稀疏文字和字幕场景中保留反色补识别。
- 在弹窗点击 **Correct OCR…** 可修改识别结果和上下文，点击 **Apply & Look Up** 重新查词。截图不变，本次查询已收藏的卡片会原位更新，不会新增一张。顶部搜索框仍用于另查新词。
- 画笔模式按回车或弹窗按 `⌘S` 后，先保存原文，再后台生成截图、补充词典和翻译结果。连续查询不会取消已收藏卡片的补全；退出时会等已保存的图片处理完毕，不等待网络请求。

本地测速和准确率评估方法见 [OCR 基准测试](Benchmarks/README.md)。

## AI 语境翻译配置（可选）

Muninn 开箱即用，也支持在 **Settings → AI Translation & Context API** 中填入自己的 API Key，结合上下文给出精准释义与任意目标语言翻译。API Key 保存在 macOS 登录钥匙串中（安装新版本后，系统可能会询问一次是否允许 Muninn 读取，选择「始终允许」即可）：

- **一键预设**：内置 **OpenAI**（`gpt-4o-mini`）、**Gemini**（`gemini-2.5-flash`）、**DeepSeek**（`deepseek-chat`）与 **本地 Ollama**（`llama3.2`）快捷填充，也兼容任意 OpenAI 格式接口。
- **内置连通性测试**：点击 **Test API Connection** 即可即时验证 API Key 和模型是否可用。
- **自定义 Prompt 模板**：支持自由编辑提示词并实时替换以下占位符：

| 占位符 | 替换内容 |
| :--- | :--- |
| `{{word}}` | 当前查询的单词 |
| `{{context}}` | 捕获到的上下文例句 |
| `{{contextClause}}` | 上下文例句（若未捕获则自动填充默认提示） |
| `{{targetLanguage}}` | 源单词语言（如 `English`） |
| `{{nativeLanguage}}` | 翻译目标语言（如 `Chinese`、`Japanese`） |

随时可点击 **Reset** 恢复默认提示词。

## 导出到 Anki

从状态栏打开 **Word Collection**，可搜索、按状态筛选（**全部 / 未导出 / 已导出**）、预览高亮截图并编辑卡片字段。截图的 **Edit** 可分别拖动、滚轮/捏合缩放每张图并裁剪边缘；跨多帧刷取的卡片还可选择 **Stacked（堆叠）** 或 **Side by Side（并排）**，Anki 中得到的是合成后的一张图。支持 4 种导出方式：

| 导出格式 | 适用场景 |
| :--- | :--- |
| **Anki 牌组包（`.apkg`）** | 双击即可直接导入 Anki。内置 `Muninn v2` 卡片模板（支持浅/深色模式）、例句关键词自动高亮与内嵌上下文截图。 |
| **Anki 文本导入（`.tsv`）** | 附带 Anki 2.1.54+ 标准文件头（`#separator:tab`、`#html:true`、`#deck`），在 Anki 中选择「文件 → 导入」即可自动映射字段。 |
| **CSV 表格（`.csv`）** | 导出完整字段，方便导入 Excel、Notion 或 Quizlet。 |
| **AnkiConnect** | 保持 Anki 桌面端运行（`http://127.0.0.1:8765`），一键直接同步入库。 |

## Q&A

### 这是不是又是拿AI做的app？

是的

### 为什么会有这个项目

因为Lookupper的mac版不好用

### 我怎么知道里面没病毒

扔给AI，让AI分析

## 开源协议

MIT — 详见 [LICENSE](https://www.google.com/search?q=LICENSE)。
