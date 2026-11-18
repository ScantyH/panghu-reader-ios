# 胖虎阅读 iOS

胖虎阅读的 iOS 客户端：**SwiftUI 原生外壳 + 服务端下发的手机版网页**（做法参照 MoviePilot-App）。
同一套网页既服务电脑浏览器，也服务 App，所以后端功能一个不落；网页更新只需部署后端，App 不用重新签名。

```
iPhone ── SwiftUI 外壳（连接/登录、WKWebView、设置、错误页）
              │ 加载 {实例}/bookshelf?token=…&app=1
              ▼
          胖虎阅读网页（手机布局）
              │ /reader3/*  HTTPS
              ▼
          reader-panghu 后端（进度服务端权威、双向同步）
```

## 安装（自己签名）

1. 在 GitHub Actions 下载 `PanghuReader-unsigned.ipa`（或 Release 附件）。
2. 用 Sideloadly / SideStore / AltStore 重签安装，Bundle ID 保持你自己的即可。
3. 免费 Apple 账号签名有效期约 7 天；SideStore 可自动续签。

## 首次使用

- 实例地址默认 `https://phyd.179613.xyz:16666`，账号密码与网页端相同。
- 登录后 App 会加载该实例的手机版页面，阅读进度由后端统一裁决，与网页双向同步。

## 开发

```bash
# 只在 macOS 上：
cd ios && xcodegen generate && open PanghuReader.xcodeproj
```

Windows 上没有 Xcode，构建交给 GitHub Actions（`.github/workflows/ios-build.yml`）：
推 `main` 出 Artifact，打 `v*` 标签额外发布到 Release。

## 网页侧契约（外壳依赖）

| 项 | 说明 |
|---|---|
| `?token=…&app=1` | 首屏带 token 进入，网页读取后写入 localStorage 并清理地址栏 |
| `window.__PANGHU_APP__` | 文档开始即注入，网页可据此隐藏「退出登录」等重复入口 |
| `window.__panghuNative.post(action, payload)` | 网页 → 原生：`settings` / `logout` / `reload` / `share` / `open` / `token` |
| `window.__panghuFlushProgress()` | App 切后台前调用，网页立即提交当前阅读进度 |
| 自定义 UA | 追加 `PanghuReader/<版本>`，便于服务端区分 |

## 目录

```
ios/
  project.yml                  XcodeGen 工程描述
  PanghuReader/App/            入口、状态、Keychain、后端客户端
  PanghuReader/Views/          连接页、WebView 容器、设置、启动/错误页
  PanghuReader/Resources/      Info.plist、图标与启动图
.github/workflows/ios-build.yml
```
