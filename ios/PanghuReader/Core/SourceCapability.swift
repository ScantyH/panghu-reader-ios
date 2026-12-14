import Foundation

/// 优化6 书源能力显式标注（参考孤岛 Cay）：不支持的能力标
/// 「不支持」并写明原因，拿不准的标「未验证」，不用空列表、
/// 空实现或无声消失冒充支持。判定只用静态可查的证据
/// （书源类型、规则字段、评论通道标志、后端下发字段），
/// 没有证据不标「支持」。
enum SourceCapabilityState: Equatable {
    case supported
    case unsupported
    case unverified

    var label: String {
        switch self {
        case .supported: return "支持"
        case .unsupported: return "不支持"
        case .unverified: return "未验证"
        }
    }
}

/// 一项能力的标注：名称 + 状态 + 依据/原因。
struct SourceCapability: Identifiable, Equatable {
    let name: String
    let state: SourceCapabilityState
    let reason: String

    var id: String { name }
}

extension OfflineSource {
    /// 段评/本章说能力：规则源没有评论通道（Legado 规则不含
    /// 段评），恒不支持；WebView 源带 qget 才能带签名直拉评论
    /// 接口；WebView 源没有 qget 时只能等正文出标记才知道，
    /// 标未验证，不冒充支持也不冒充不支持。
    var commentCapability: SourceCapability {
        if isRuleSource {
            return SourceCapability(
                name: "段评 / 本章说",
                state: .unsupported,
                reason: "规则源没有评论通道，规则里不含段评/本章说"
            )
        }
        if isWebViewSource {
            if html.contains("qget") {
                return SourceCapability(
                    name: "段评 / 本章说",
                    state: .supported,
                    reason: "书源带 qget 评论直拉通道"
                )
            }
            return SourceCapability(
                name: "段评 / 本章说",
                state: .unverified,
                reason: "书源未带 qget 通道，正文出段评标记才知道"
            )
        }
        return SourceCapability(
            name: "段评 / 本章说",
            state: .unsupported,
            reason: "书源不可执行（无 html 也无搜索规则）"
        )
    }

    /// rawJSON 里某个字符串字段是否非空（exploreUrl 等）。
    private func rawStringField(_ key: String) -> String {
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = dict[key] as? String else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 本地书源能力清单（书源详情页「支持能力」板块用）。
    var capabilities: [SourceCapability] {
        var list: [SourceCapability] = []
        list.append(SourceCapability(
            name: "搜索 / 阅读",
            state: isExecutable ? .supported : .unsupported,
            reason: isExecutable
                ? (isWebViewSource ? "WebView 源，在 App 内跑书源 JS" : "规则源，按规则抓取")
                : "无 html 也无搜索规则，不可执行"
        ))
        let explore = rawStringField("exploreUrl")
        list.append(SourceCapability(
            name: "分类探索",
            state: explore.isEmpty ? .unsupported : .supported,
            reason: explore.isEmpty ? "书源未提供 exploreUrl" : "书源带 exploreUrl"
        ))
        list.append(SourceCapability(
            name: "登录",
            state: loginUrl.isEmpty ? .unsupported : .supported,
            reason: loginUrl.isEmpty ? "书源未提供 loginUrl" : "书源带 loginUrl"
        ))
        list.append(commentCapability)
        list.append(SourceCapability(
            name: "楼中楼回复",
            state: .unsupported,
            reason: "本地模式只显示回复数，点不开完整楼中楼"
        ))
        list.append(SourceCapability(
            name: "线路检测",
            state: .supported,
            reason: "本机测线路"
        ))
        list.append(SourceCapability(
            name: "跨设备进度",
            state: .unsupported,
            reason: "本地进度只存本机"
        ))
        list.append(SourceCapability(
            name: "密钥",
            state: requiresKey ? .supported : .unsupported,
            reason: requiresKey ? "需要填写书源密钥才能用" : "无需密钥"
        ))
        return list
    }
}

extension BookSourceRow {
    /// 后端书源能力清单。后端列表接口不下发评论/探索能力字段，
    /// 拿不到证据的标未验证，不冒充支持；阅读时以正文实际
    /// 标记为准。
    var capabilities: [SourceCapability] {
        var list: [SourceCapability] = []
        list.append(SourceCapability(
            name: "搜索 / 阅读",
            state: invalid ? .unsupported : .supported,
            reason: invalid ? "书源已失效" : (type == "webview" ? "WebView 源，服务端跑书源 JS" : "规则源，服务端按规则抓取")
        ))
        list.append(SourceCapability(
            name: "分类探索",
            state: .unverified,
            reason: "后端列表接口未下发探索能力，打开分类探索才知道"
        ))
        list.append(SourceCapability(
            name: "段评 / 本章说",
            state: .unverified,
            reason: "后端未下发评论能力字段，阅读时以正文段评标记为准"
        ))
        list.append(SourceCapability(
            name: "线路检测",
            state: .supported,
            reason: "服务端测线路"
        ))
        list.append(SourceCapability(
            name: "跨设备进度",
            state: .supported,
            reason: "进度存在后端，多设备同步"
        ))
        list.append(SourceCapability(
            name: "密钥",
            state: requiresKey ? .supported : .unsupported,
            reason: requiresKey
                ? (hasKey ? "需要密钥，已设置" : "需要密钥，未设置")
                : "无需密钥"
        ))
        return list
    }
}

extension BookSourceLite {
    /// 轻量书源详情能力清单：hasExplore 是后端下发的实据，
    /// 据实标；评论能力后端仍未下发，标未验证。
    var capabilities: [SourceCapability] {
        var list: [SourceCapability] = []
        list.append(SourceCapability(
            name: "搜索 / 阅读",
            state: invalid ? .unsupported : .supported,
            reason: invalid ? "书源已失效" : (type == "webview" ? "WebView 源，服务端跑书源 JS" : "规则源，服务端按规则抓取")
        ))
        list.append(SourceCapability(
            name: "分类探索",
            state: hasExplore ? .supported : .unsupported,
            reason: hasExplore ? "后端标记带探索" : "后端标记无探索"
        ))
        list.append(SourceCapability(
            name: "段评 / 本章说",
            state: .unverified,
            reason: "后端未下发评论能力字段，阅读时以正文段评标记为准"
        ))
        list.append(SourceCapability(
            name: "线路检测",
            state: .supported,
            reason: "服务端测线路"
        ))
        list.append(SourceCapability(
            name: "跨设备进度",
            state: .supported,
            reason: "进度存在后端，多设备同步"
        ))
        list.append(SourceCapability(
            name: "密钥",
            state: requiresKey ? .supported : .unsupported,
            reason: requiresKey
                ? (hasKey ? "需要密钥，已设置" : "需要密钥，未设置")
                : "无需密钥"
        ))
        return list
    }
}

/// 本地文件书（TXT/EPUB 等导入文件）能力清单：没有对应书源，
/// 评论类能力全不支持，原因写明，不用空列表冒充。
enum LocalFileCapability {
    static let commentReason = "本地文件没有对应书源，没有段评/本章说数据"

    static var capabilities: [SourceCapability] {
        [
            SourceCapability(name: "阅读", state: .supported,
                             reason: "正文和目录来自本地文件"),
            SourceCapability(name: "段评 / 本章说", state: .unsupported,
                             reason: commentReason),
            SourceCapability(name: "热评", state: .unsupported,
                             reason: commentReason),
            SourceCapability(name: "换源", state: .unsupported,
                             reason: "本地文件没有可换的书源"),
            SourceCapability(name: "线路检测", state: .unsupported,
                             reason: "本地文件不走网络线路"),
            SourceCapability(name: "跨设备进度", state: .unsupported,
                             reason: "本地文件进度只存本机"),
        ]
    }
}
