import Foundation

/// 访达扩展回传的 `niche://pin?path=<目录>&path=<目录>` 解析。
/// 独立成类型，避免这段跨进程契约只能靠手点验证。
enum PinURLParser {
    static func paths(from url: URL) -> [String] {
        guard url.scheme == "niche", url.host == "pin",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        return (components.queryItems ?? [])
            .filter { $0.name == "path" }
            .compactMap(\.value)
            .filter { !$0.isEmpty }
    }
}