# 小爱点歌台 iOS

原生 SwiftUI iOS App（**最低 iOS 15.0**，Bundle ID `com.xiaoai.jukebox`，Universal iPhone + iPad），黑白灰简洁界面、全中文。
链路：**App 内搜歌 → 手机本地 JavaScriptCore 运行你导入的 LX 音源取直链 → 本机播放，或同 Wi-Fi DLNA 投送小爱音箱（经手机 HTTP 中继，支持 Range/206）**。

不需要服务器、不需要域名、不需要登录小米账号，也不内置任何真实音源。

## 功能

- **搜歌**：移植旧版 `lib/search.js` 的四个平台接口：网易云 `wy`、酷我 `kw`、QQ音乐 `tx`、酷狗 `kg`，输出字段与 LX `musicInfo` 一致（name / singer / source / songmid / albumName / albumId / interval / img / types / hash / strMediaMid）。
- **简洁页面**：主界面只有三块——顶部搜索框 + 平台切换、中间歌曲列表、底部播放栏（封面 / 歌名 / 播放暂停 / 下一首 / 输出设备）。音源管理、设置与说明收进右上角一个按钮打开的 sheet。
- **iPad 适配**：regular width 左右分栏，左侧歌曲列表，右侧播放面板（大封面、进度、音量、队列、输出设备），内容最大宽度约束居中不拉伸；iPad 行高与字号加大，支持四方向与分屏（`UIRequiresFullScreen = false`）。
- **iPhone 横屏适配**：横屏自动切左右布局（左列表 + 右侧紧凑竖排播放栏），用 `horizontalSizeClass` / `verticalSizeClass` + `GeometryReader` + safe area 适配，不写死机型尺寸。
- **JS 音源管理**：完全由你导入，支持：
  - 文件导入 `.js`（系统文件选择器）
  - 粘贴代码导入
  - 填写 URL 下载
  - 内置一份「示例音源（仅验证链路）」，需手动添加且默认停用
  - 可启用 / 停用 / 删除，显示名称、版本、作者、支持平台与音质（解析头部 `@name` 等注释 + `inited` 声明）
  - 保存在 App 沙盒 `Documents/sources/`
- **LX 运行时（JavaScriptCore）**：
  - `globalThis.lx` / `window.lx`、`EVENT_NAMES { request, inited, updateAlert }`
  - `lx.on(EVENT_NAMES.request, handler)`、`lx.send(EVENT_NAMES.inited, { sources })`
  - `lx.request(url, options, callback)`：`method/headers/body/form/formData/binary/timeout`，返回取消函数
  - `lx.utils.crypto { md5, randomBytes, aesEncrypt, rsaEncrypt }`、`buffer { from, bufToString }`、`zlib { inflate, deflate }`
  - `lx.currentScriptInfo` / `lx.version = '2.0.0'` / `lx.env = 'desktop'`
  - `setTimeout/clearTimeout/setInterval/clearInterval`、`console`、`URL/URLSearchParams/TextEncoder/TextDecoder/atob/btoa` polyfill
  - 每个音源独立 JSContext，所有 JS 访问串行在专用队列；取链超时 20s，错误信息透传到界面
  - 取链策略：按启用顺序尝试支持该平台的音源，默认 320k，失败逐级回退（flac24bit→flac→320k→192k→128k），全部失败给出可读错误汇总
- **本机播放**：AVPlayer，播放 / 暂停 / 上一首 / 下一首 / 进度拖动 / 队列（点歌加入队列、可删可点播），后台播放 + 锁屏 Now Playing + 远程控制。
- **DLNA 投送**：SSDP 组播 + 广播 + 同网段单播扫描，支持手动输入音箱 IP；选设备后点歌直接投音箱，经手机 HTTP 中继拉流（Range / 206 / 尾部探测）；投送时本机静音续播保持队列 / 进度 / 后台，暂停继续 / 切歌 / 音量同步到音箱，断开恢复本机。界面有明确「本机 / 音箱名」输出切换。
- **设置**：版本 1.0.0 (1)、使用说明、默认音质（128k / 320k / flac / flac24bit，默认 320k）。

## 工程结构

```
project.yml                     XcodeGen 工程描述（iOS 15.0，TARGETED_DEVICE_FAMILY=1,2）
.github/workflows/build.yml     macos-latest 构建未签名 IPA + Release
XiaoAiJukebox/
  App/XiaoAiJukeboxApp.swift    App 入口与依赖注入
  Models/MusicInfo.swift        musicInfo / 平台 / 音源元信息模型
  Services/SearchService.swift  四平台搜歌
  Services/LXBridge.swift       JavaScriptCore LX 兼容层与原生桥接
  Services/SourceStore.swift    音源导入/启用/删除与取链回退
  Services/SettingsStore.swift  默认音质设置
  Services/PlayerService.swift  AVPlayer + 队列 + Now Playing
  Services/DLNACast.swift       DLNA 发现/SOAP/中继 + 输出控制
  Views/ContentView.swift       主界面（iPhone 竖屏 / 横屏、iPad 分栏）
  Views/PlayerViews.swift       底部播放栏、侧边播放面板、进度/音量/队列
  Views/OutputSheet.swift       输出设备弹窗
  Views/NowPlayingSheet.swift   正在播放 / 队列弹窗
  Views/ManageSheet.swift       音源管理与设置/说明 sheet
  Assets.xcassets               图标与灰色强调色
```

## 导入音源方法

1. 打开 App，点右上角齿轮按钮进入「音源与设置」。
2. 三种导入方式任选：
   - **文件导入**：从「文件」App 选一个 `.js` LX 音源脚本；
   - **粘贴代码**：把脚本全文粘贴进来保存；
   - **URL 下载**：填脚本直链（http/https）下载。
3. 导入成功后打开该音源右侧开关启用；卡片上会显示名称、版本、作者、支持的平台与音质。
4. 想先验证链路可点「添加示例音源（仅验证链路，默认停用）」，打开开关后任意搜歌都会返回同一首公开测试音频。

## 自签安装说明（未签名 IPA）

GitHub Actions 产出的是未签名 `XiaoAiJukebox.ipa`，需要用自己的 Apple ID 签名后安装，例如：

- **AltStore / SideStore**：把 IPA 拖进 AltStore，用 Apple ID 签名安装；
- **Sideloadly / 爱思助手 / 轻松签**：选择 IPA，填 Apple ID 自签安装；
- **TrollStore**（仅支持的系统版本）：可直接导入 IPA 安装；
- 或克隆工程用 Xcode 打开 `XiaoAiJukebox.xcodeproj`，在 Signing & Capabilities 选择自己的 Team 真机运行。

自签后如提示不受信任，到「设置 → 通用 → VPN 与设备管理」里信任对应证书。免费 Apple ID 签名有效期 7 天，到期需重签。首次打开 App 请允许「本地网络」权限，否则搜不到小爱音箱、也无法投送。

## 已知限制

- 不内置任何真实音源；LX 音源脚本由用户自行提供，脚本可用性、平台风控与版权归原作者。请只导入你信任的脚本。
- 搜歌走各平台公开接口，部分平台（尤其 QQ 音乐）可能受网络 / 地区限制搜不到，可换平台尝试。
- DLNA 投送需要手机与音箱同一 Wi-Fi，且小爱音箱在「小爱音箱」App 里打开「DLNA 音乐播放」；投送期间依赖手机中继音频流，请保持 App 在后台播放，不要强行上滑杀掉。
- 仅支持带 Range/206 的 HTTP 中继与系统 AVPlayer 支持的音频格式；部分特殊格式或加密音源可能无法播放。
- 音源直链可能是 http，App 已开启 `NSAllowsArbitraryLoads`；上架 App Store 前需自行评估。
- 未做账号、歌词、推荐、歌单等扩展功能，按简洁需求只保留搜歌 + 播放 + 队列。
