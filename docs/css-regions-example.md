# 主题 CSS 分区域选择器示例（优化4 + ⑥消费层补齐）

每个区域一份 CSS：在主题 CSS 编辑器里先选区域，再把对应段落粘进去。
编辑器区域选择下方会列出当前区已接线的子选择器与上下文键，以那份
清单为准；本文只用已接线的子选择器与已登记的 ctx 键。

## 通用写法

- 子选择器直接写类名：`.item { color: #8A6D3B; }`
- 后代选择器：祖先写本区名或本区子选择器，如 `.menu .item`、
  `.header .title`、`.card .user`。祖先写别的区域名（如在菜单区写
  `.shelf .item`）整条不匹配，防串区。复合类祖先（`.menu.item`）
  不支持。
- 按子选择器/数据加条件：`[part=item]`、`[item=toc]`、
  `.text[likes>=100]`、`.menu[count>0] .item`。
- 脚本与模板里可用 `ctx.region` / `ctx.part`（当前区域名/子选择器
  名；整体求值时 `ctx.part` 为空串），如
  `color: js(ctx.part == 'item' ? '#E07B39' : '#333333');`
- 全区通用 ctx 键：`text / length / count / index / total / dark /
  width / height / pageMode / region / part`。调用方没传的取默认值
  （如 `index=0`、`total=1`），各区额外键见文末注册表。
- `pageMode` 是真实翻页模式（`reader.turnMode` 原值，如 `curl` /
  `scroll` 等九种 turnMode 取值），`[pageMode=scroll]` 只在滚动模式
  成立；此前恒为 `curl`，滚动条件永不成立，现已按真值求值。
- 注意：裸声明、`*`、`[条件]` 这类整体规则会作用于该区每个子选择器
  的求值（旧语义）；只想改整体请写 `body`（有 body 子选择器的区）
  或本区名（如 `.menu`），只想改某一部分请写该部分类名。

## 正文（content）

```css
/* 段落整体 */
p { color: #333333; }
/* 热门段落气泡变红：条件写在气泡本身上。气泡 color 是填充色，
   数字色用 -cay-bubble-number-color；background/background-color
   也作填充别名。滚动与卷页同口径（含形态/文案/图片/字号缩放/
   border-radius/display:none）。 */
.bubble[count>=500] { color: #e5484d; -cay-bubble-number-color: #fff; }
.content .bubble { border-radius: 8px; }
@dark { p { color: #D6D3D8; } }
```

## 标题（title）

```css
h1 { text-align: center; border-bottom: 1px solid #A9A9A9; padding-bottom: 8px; }
.title .text { color: #8A6D3B; }
```

## 热评（hot）

```css
.hot .label { color: #fff; background: #E07B39; border-radius: 6px; }
.user { color: #999999; }
.text { color: #5A4632; line-clamp: 2; }
body { background: #FFF8EC; border-radius: 14px; }
/* 作者本人的热评用户名换色 */
.user[author=1] { color: #E07B39; }
```

## 本章说（chapter）

```css
.chapter .header { color: #B48642; }
.count { color: #999999; }
.more { color: #E07B39; }
.text { color: #5A4632; line-clamp: 3; }
@dark { .header { color: #D9A55B; } .text { color: #D6D3D8; } }
```

## 作者说（author，新增区域）

```css
.header { color: #B48642; }
.user { color: #E07B39; }
.text { color: #5A4632; }
.more { color: #E07B39; }
body { background: #FFF8EC; border-radius: 16px; }
@dark { .text { color: #D9A55B; } }
```

旧主题包没有 author 键 = 空 CSS，行为不变。卷页作者说不在正文流，
author 区域只作用滚动/讨论页/全部评论页的作者说卡。

## 评论（comment）/ 楼中楼（replies）

```css
/* 评论区粘贴 */
.card { background: #FFF8EC; border-radius: 12px; }
.comment .user { color: #E07B39; }
/* 作者评论的用户名单独换色 */
.card[author=1] .user { color: #B48642; }
.text[likes>=100] { color: #8A6D3B; }
@dark { .card { background: #1C1C22; } }
```

```css
/* 楼中楼区粘贴 */
body { background: #FFF8EC; }
.card { background: #FFF8EC; border-radius: 10px; padding: 8px; }
.replies .user { color: #E07B39; }
.text { color: #5A4632; }
```

## 菜单（menu，阅读底栏）

```css
body { background: #FFFFFF; color: #333333; }
.menu .progress { color: #999999; }
.row { color: #333333; }
.menu .item { color: #8A6D3B; }
/* 单个菜单项：prevChapter / toc / appearance / settings / nextChapter */
[item=toc] { color: #E07B39; }
.item[item=settings] { opacity: 0.8; }
@dark { body { background: #1C1C22; color: #D6D3D8; } }
```

## 顶栏（header）

```css
body { background: #FFF8EC; color: #8A6D3B; }
.header .title { color: #5A4632; }
.subtitle { color: #999999; }
.back { color: #E07B39; }
.icon { color: #8A6D3B; }
/* 图标区分：bookmark / more；已加书签时 bookmarked=1 */
.icon[icon=bookmark][bookmarked=1] { color: #E07B39; }
```

## 底栏（footer，HUD）

```css
body { background: #FFF8EC; }
.footer .text { color: #E07B39; }
```

## 注册表（16 区子选择器与额外 ctx 键）

通用键每区都有（见上），下表只列子选择器与该区额外键。

| 区域 | 子选择器 | 额外 ctx 键 |
| --- | --- | --- |
| content 正文 | `.bubble` | — |
| title 标题 | `.text` | — |
| hot 热评 | `.body` `.label` `.user` `.text` | `user` `likes` `author` |
| chapter 本章说 | `.body` `.header` `.count` `.more` `.text` | — |
| author 作者说 | `.body` `.header` `.user` `.text` `.more` | `user` `likes` |
| shelf 书架 | `.body` `.header` `.menu` `.capsule` `.footer` `.card` `.title` `.author` | `layout` `group` `shelfProgressStyle` `selected` `name` `author` `kind` |
| detail 详情 | `.body` `.title` `.author` `.intro` | `book` `name` `author` `kind` |
| explore 发现 | `.body` | `mode` `source` `query` |
| menu 菜单 | `.body` `.progress` `.row` `.item` | `item` `itemIndex` `pageText` `progress` `progressPercent` |
| header 顶栏 | `.body` `.back` `.title` `.subtitle` `.icon` | `book` `chapter` `icon` `bookmarked` |
| footer 底栏 | `.body` `.text` | — |
| comment 评论 | `.body` `.card` `.user` `.text` | `tab` `paragraph` `user` `likes` `replies` `author` |
| replies 楼中楼 | `.body` `.card` `.user` `.text` | `user` `likes` `author` `replyTo` |
| player 播放卡片 | `.body` | `title` |
| audio 有声书页 | `.body` | `title` |
| tts 听书页 | `.body` | `speaking` `paused` `engine` |

## 旧主题兼容

- 行为变更（⑥）：`.replies` 的 `body`、`.main` 作 body 别名开始
  生效；comment `.card` 在段评面板/全章列表/作者说/有声书四处
  都吃 CSS（此前只有段评面板）；`pageMode` 按真实翻页模式求值；
  chapter/hot 的 `body` 容器（body 优先、整体兜底）与 shelf
  `.card` 登记生效。编辑器会对未接线子选择器给出警告。
- menu/header/footer 的 `body` color 是容器衬色/兜底色，玻璃底下
  文字色请写对应子选择器（`.progress`/`.row`/`.title`/`.text`）。
- `.card` / `.main`：旧写法按整体求值照常生效（如书架卡、热评卡）；
  新接线里 `part=card` 独立求值也认 `.card`，且不再串到
  `body` / `user` / `text` 等其它部分。评论/楼中楼卡此前被折叠成
  整体、会吃到 `body` 规则，本阶段起 `.card` 与 `body` 分开。
- `body` / 裸规则 / `*` / 优先级 / `!important`：语义不变。
- 本区名作末段（`.menu`、`menu`、`.header`）认作本区整体
  （`part=nil` 或 `body`），不串到子部分；此前这类写法不生效，
  现在生效。
- 祖先带条件真求值：`[count>=500] .bubble`、`.menu[count>0] .item`
  此前祖先条件被忽略（无条件生效），现在按条件成立与否生效，
  与写法本意一致；若旧主题靠「无条件生效」，把条件去掉即可。
- 区域未知时（直调解析没给区域）祖先按宽容口径放行任一区域名/
  子选择器名；编辑器预览与 MCP 测试已传当前区域，与实际一致。

## 本阶段未做

- explore / player / audio / tts 仍只有 `body` 一层，未拆子选择器
  （旧示例里的 `.card` / `.title` 在这几区本来就不生效，示例已改
  为 `body`）。
- 评论卡的标签/时间/点赞、本章说行内用户名/点赞、作者说图片
  未拆子选择器，只接了注册表里列出的部分。
- 复合类祖先（`.menu.item .x`）、兄弟选择器不支持。
- 未编译、未真机验证（本机无 Swift 编译器），需出包后真机核对
  各入口空 CSS 透传与分区域效果。
