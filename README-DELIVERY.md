# 胖虎阅读 iOS · 交付说明

## 是什么

原生 SwiftUI 客户端，直接对接自家 reader-panghu 后端（`/reader3` 契约）。
用 **iOS 26 SDK** 构建，最低安装 **iOS 26.0**，标准导航栏/标签栏/Sheet 由系统渲染 Liquid Glass；
阅读器与书架的自定义悬浮控件也使用 `.glassEffect`。

- 仓库：`ScantyH/panghu-reader-ios`（private）
- 后端：`https://phyd.179613.xyz:16666`
- 构建：GitHub Actions（`macos-26` + Xcode 26），产出 **unsigned IPA**
- 签名：你自己用 Sideloadly / SideStore 重签，免费账号 7 天续签

## 安装

1. 在仓库 Actions 的最新成功构建里下载 `PanghuReader-unsigned-ipa`
   （或工作目录里 `F:\胖虎阅读\panghu-reader-ios-<版本>-unsigned.ipa`）。
2. 用 SideStore / Sideloadly 重签安装，Bundle ID 可保持 `com.panghu.reader`。
3. 打开 App：实例地址默认 `https://phyd.179613.xyz:16666`，输入后端账号密码。

## 功能覆盖（后端有什么，App 就有什么）

| 模块 | 状态 |
|---|---|
| 登录/多用户/改密/改用户名/用户管理（角色·配额·权限·分配书源） | 原生 |
| 书架（继续阅读、三列封面/列表、分组、多选批量移动/删除、长按删除、检查连载更新） | 原生 |
| 书籍详情（简介、进度、加入书架、编辑信息与封面、分组） | 原生 |
| 阅读器（定位还原、点按翻章/按页翻动、目录搜索+进度滑杆、字号/行距/段距/字距/页边距、五套主题+跟随外观、书签、笔记、段评、查找、换源、繁简、缓存、离线下载、朗读） | 原生 |
| 发现（流式多源搜索、按书源批次筛选、取消） | 原生 |
| 统计（今日/累计、近 30 天明细） | 原生 |
| 书源（列表、单源/整批开关、导入链接/粘贴 JSON、导出、编辑 JSON、分阶段调试、分类探索、可用性检测、清理失效、密钥） | 原生 |
| 书签 / 缓存管理 / 替换规则 / RSS（源·文章·正文）/ 本地书仓与分组 / WebDAV 备份与恢复 / 导出备份 | 原生 |
| 本地书仓（两种阅读模式共用）：本机导入 TXT / EPUB / DOCX / MOBI / AZW3 / PDF，本机分类、删除、进度保存，不上传后端、不依赖后端书仓权限 | 原生 |
| WebDAV 文件浏览 | 后端本身未实现，App 不伪造入口 |
| 诊断日志（接口错误 / 同步事件 / 离线命中，可一键复制） | 原生 |

## 进度同步

- 存储：`durChapterPos` = 章节纯文本字符偏移，与排版无关。
- 读取：打开书先 `GET /reader3/getBookProgress`，以服务端最新为准并提示「已跟随最新进度」。
- 写入：滚动/翻章 1.2 秒防抖写；切后台、退出阅读器立即写；离线写入在恢复后按 `clientUpdatedAt` 回放。
- 推送：阅读器常驻 `GET /reader3/progressSSE`，网页端写入后立即收到；断线由 15 秒轮询兜底并自动重连。
- 同章位置：用户停手超过 3 秒才跟随，避免打断正在阅读的人。
- 后端契约有独立验证脚本：`reader-panghu/scripts/verify-progress-sync.mjs`（两端模拟、过期写入拒绝、权威值校验）。

## 开发台（网页端实时预览）

后端仓库自带一个手机开发台，用来实时预览/调试**网页端**（桌面网页 + 可安装 PWA）；
原生 App 的界面不经过网页，由 CI 构建后在真机验收。

```bash
cd reader-panghu/apps/web
SERVER_PORT=18080 pnpm dev      # 或 node node_modules/vite/bin/vite.js --port 5173
# 打开 http://127.0.0.1:5173/preview.html
```

开发台提供：iPhone 13 Pro Max 机框、设备尺寸切换、网络请求表、页面日志、
「模拟另一台设备写入进度」按钮（验证网页↔App 的 SSE 同步），以及并排对照窗口。

## 构建（原生）

```bash
# 只在 macOS 上：
cd ios && xcodegen generate && open PanghuReader.xcodeproj
```

Windows 无需 Xcode：推送 `main` 触发 Actions，`macos-26` 上 `xcodebuild -sdk iphoneos CODE_SIGNING_ALLOWED=NO`，
打包 `Payload/*.app` 为 IPA 并上传 Artifact。打 `v*` 标签会额外发布到 Release。

目录：

```
ios/project.yml                 XcodeGen 工程描述
ios/PanghuReader/App/           入口、Keychain
ios/PanghuReader/Core/          Session、APIClient、模型、进度 SSE、搜索 SSE、本地缓存、通知
ios/PanghuReader/Features/      Shelf / Reader / Search / Stats / Me / Sources / Rss / Backup / Warehouse / Users / LocalBooks
ios/PanghuReader/Views/         登录、主标签、通用组件、玻璃与按压样式
docs/acceptance-checklist.md    60 项验收清单
```

## 版本策略

- 版本号单点维护在 `ios/project.yml`：`MARKETING_VERSION`（展示版本，如 1.9.81）
  与 `CURRENT_PROJECT_VERSION`（构建号，如 226），XcodeGen 生成工程时带入
  `CFBundleShortVersionString` / `CFBundleVersion`。
- 发版时两处一起改（展示版本按实际功能递增，构建号 +1），不要在文档或其他
  文件里另写版本号；验收清单标题的版本号只作快照参考，以当前 HEAD 为准。

## 三格式本地书源

- 本地模式与后端模式使用同一份 APP 本地书源，书源定义、启用状态、密钥和替换规则均由 APP 管理，不从后端同步。书仓、封面、简介等书籍元数据和账号进度仍可由后端提供。书源覆盖三种格式：
  - **WebView 源**（带 `html`）：离屏 WKWebView 执行书源 JS，原生桥接 http/cookie/cache/variable；起点类缓存键自动注入。
  - **规则源**（`searchUrl` + 规则）：内置 `rules-engine.js`（由后端规则引擎移植），支持 CSS/XPath/正则/JS、`||`/`&&`、`{{key}}/{{page}}`、`@put/@get`。
  - **Cay 源**（`.cay`）：由原生 Cay 引擎执行搜索、发现、目录、正文与两阶段评论，历史孤岛导入文件继续并入统一书源池。
- 书源变量（key/cookie/did）在本地书源列表用钥匙按钮设置；`_runtime.rewrites` 会应用到书源内容。
- 后端没有与后端书籍匹配的 APP 本地书源时，会明确提示先在书源管理导入或启用，不会改走后端书源。

## 已知边界

- 离线覆盖「读过的章节」与「手动下载的后 20 章」，没有整本预下载与断点续传；本地缓存最多 400 个章节文件。
- 诊断日志只保存在内存，重启 App 后清空。
- 阅读器是滚动式（含按页翻动），没有仿真书页翻页动画。
- 段评正文依赖上游书源返回，部分源只给数量不给内容。
- WebDAV 文件浏览后端未实现。
