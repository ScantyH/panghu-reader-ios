# 胖虎阅读 iOS

胖虎阅读的 iOS 客户端：**原生 SwiftUI**，严格按 Apple HIG 排版，要求 iOS 26+，使用 iOS 26 SDK 构建，
系统标签栏/导航栏/Sheet 自动获得 Liquid Glass 材质。直接对接 reader-panghu 后端的 `/reader3` 契约。

```
iPhone ── SwiftUI 原生界面（书架 / 发现 / 统计 / 我的 / 阅读器）
             │ /reader3/*  HTTPS（token 存 Keychain）
             ▼
        reader-panghu 后端（进度服务端权威、双向同步）
```

## 已实现（原生）

| 模块 | 内容 |
|---|---|
| 登录 | 实例地址 + 账号密码；自动识别单用户实例；token 进 Keychain |
| 书架 | 继续阅读卡片、分组 chips、三列封面/列表切换、下拉刷新、长按删除 |
| 详情 | 封面、简介、进度、继续阅读、加入书架、分组 |
| 阅读器 | 原生滚动阅读、点击左右翻章/中间唤出控制条、目录搜索、字号行距、五套主题、朗读、进度自动保存 |
| 发现 | 系统搜索栏、按书源批次筛选、结果网格 |
| 统计 | 今日/累计指标卡 + 近 30 天柱状明细 |
| 我的 | 账号、书源/RSS/替换规则/备份/WebDAV/书仓入口、退出登录 |

书源调试、备份、WebDAV 等复杂管理页暂以原生导航包裹服务端网页（后续逐批转原生）。

## 进度同步

- 阅读位置存「章节内字符偏移」，与排版无关；网页（Vue）与 App 用同一个 `durChapterPos`。
- 打开书先拉 `/reader3/getBookProgress` 以服务端最新为准；阅读中 1.2 秒防抖写入，切后台立即写。
- 服务端按「最新者胜」裁决，网页端通过 SSE 实时跟随。

## 构建

- 工程由 XcodeGen 生成：`cd ios && xcodegen generate`
- CI：`.github/workflows/ios-build.yml`（`macos-26` + Xcode 26，无签名出 IPA）
- 最低安装版本 iOS 26.0；下载 Artifact `PanghuReader-unsigned-ipa`，用 Sideloadly / SideStore 自签安装（免费账号 7 天续签）

## 目录

```
ios/project.yml                 XcodeGen 工程描述
ios/PanghuReader/App/           入口与 Keychain
ios/PanghuReader/Core/          Session、APIClient、数据模型
ios/PanghuReader/Features/      Shelf / Reader / Search / Stats / Me / Web
ios/PanghuReader/Views/         Login、MainTab、通用组件
```
