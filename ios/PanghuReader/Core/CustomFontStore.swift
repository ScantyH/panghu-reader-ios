import CoreText
import Foundation
import UIKit

/// 用户导入的字体（1.9.97，第 16 条）：文件存在 Application Support/Fonts 里，
/// fontName 存 PostScript 名，与系统字体同一口径（CurlPageView / 正文
/// 渲染都按 UIFont(name:) 取，找不到就回落系统字体）。
/// CoreText 进程级注册不跨启动，每次启动在 PanghuReaderApp.init 里
/// 重新注册目录下全部字体。
enum CustomFontStore {
    struct FontInfo: Hashable {
        /// 选择器里显示的名字（全名，没有就用 PostScript 名）。
        let display: String
        /// PostScript 名：fontName 存的就是它。
        let name: String
    }

    enum ImportError: LocalizedError {
        case unsupportedExtension(String)
        case registerFailed
        case noFaceFound

        var errorDescription: String? {
            switch self {
            case .unsupportedExtension(let ext):
                return "不支持的字体文件（.\(ext)），只支持 ttf / otf / ttc"
            case .registerFailed:
                return "字体注册失败，文件可能已损坏"
            case .noFaceFound:
                return "这个文件里没有可用的字体"
            }
        }
    }

    private static let supportedExtensions: Set<String> = ["ttf", "otf", "ttc"]

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PanghuReader/Fonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 启动时注册目录下全部字体（进程级，不持久化）。
    static func registerAll() {
        for file in fontFiles() {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }

    /// 目录里的字体（显示名 + PostScript 名），按显示名排。
    static func customFonts() -> [FontInfo] {
        fontFiles()
            .flatMap { descriptors(for: $0) }
            .sorted { $0.display.localizedStandardCompare($1.display) == .orderedAscending }
    }

    /// 导入一个字体文件：校验扩展名 → 拷进目录 → 注册 → 返回字体信息。
    /// 同名文件先注销旧注册再覆盖（重导新版字体）；ttc 取全部字重。
    static func importFont(from url: URL) -> Result<FontInfo, Error> {
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            return .failure(ImportError.unsupportedExtension(ext))
        }
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        let accessGranted = url.startAccessingSecurityScopedResource()
        defer { if accessGranted { url.stopAccessingSecurityScopedResource() } }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                CTFontManagerUnregisterFontsForURL(destination as CFURL, .process, nil)
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: url, to: destination)
        } catch {
            return .failure(error)
        }
        var cfError: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &cfError)
        if !registered {
            // 同一文件已注册过不算失败（重导同一字体）；其他错误才删文件报错。
            let code = cfError.map { CFErrorGetCode($0.takeRetainedValue()) }
            // kCTFontManagerErrorAlreadyRegistered（= 105）已在新 SDK 里移除，改用数值比对。
            if code != 105 {
                try? FileManager.default.removeItem(at: destination)
                return .failure(ImportError.registerFailed)
            }
        }
        guard let info = descriptors(for: destination).first else {
            try? FileManager.default.removeItem(at: destination)
            return .failure(ImportError.noFaceFound)
        }
        return .success(info)
    }

    /// 按 PostScript 名删字体（ttc 整文件删）。当前正用的字体删掉后，
    /// 渲染按 UIFont(name:) 找不到回落系统字体，调用方顺手把 fontName
    /// 换回默认即可。
    static func deleteFont(named postscriptName: String) {
        for file in fontFiles()
        where descriptors(for: file).contains(where: { $0.name == postscriptName }) {
            CTFontManagerUnregisterFontsForURL(file as CFURL, .process, nil)
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func fontFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return files.filter { supportedExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func descriptors(for url: URL) -> [FontInfo] {
        guard let array = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else {
            return []
        }
        return array.compactMap { descriptor in
            guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else {
                return nil
            }
            let display = CTFontDescriptorCopyAttribute(descriptor, kCTFontDisplayNameAttribute) as? String ?? name
            return FontInfo(display: display, name: name)
        }
    }
}
