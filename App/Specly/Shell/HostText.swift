import AppKit
import SwiftUI

/// A server address that never loses its port: the whole `host:port/path` when it fits;
/// otherwise the host gives way from its start (`…149.75:18082/api`) while the port and base
/// path stay whole. The host never shrinks below its last two labels (`…swagger.io`,
/// `…149.75`), so a narrow column still shows which server it is, never only `…:18082`. The
/// full value goes in the tooltip at the call site.
struct HostText: View {
    let address: String
    /// Text after the address that also stays whole (`· 78 endpoints`).
    var suffix: String = ""
    /// The font the text is drawn in; also measures the host's minimum width.
    var font: NSFont = NSFont.systemFont(ofSize: 11)

    var body: some View {
        let parts = Self.split(address)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                Text(verbatim: parts.host)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(minWidth: Self.minHostWidth(parts.host, font: font), alignment: .leading)
                Text(verbatim: parts.tail + suffix)
                    .lineLimit(1)
                    .fixedSize()
            }
            HStack(spacing: 0) {
                Text(verbatim: parts.host + parts.tail)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: suffix)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(verbatim: address + suffix)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(Font(font))
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    /// Width of the shortest host text allowed (`minimumShown`), rounded up so the truncated
    /// text never needs one more point.
    static func minHostWidth(_ host: String, font: NSFont) -> CGFloat {
        let width = (minimumShown(host) as NSString).size(withAttributes: [.font: font]).width
        return ceil(width) + 1
    }

    /// The host as it reads at its narrowest: `…` plus its last two labels (`…swagger.io`,
    /// `…2.10`), at most 16 characters of them; the whole host when it is that short already.
    static func minimumShown(_ host: String) -> String {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        var tail = labels.count > 2 ? labels.suffix(2).joined(separator: ".") : host
        if tail.count > 16 { tail = String(tail.suffix(16)) }
        return tail.count < host.count ? "…" + tail : host
    }

    /// `192.0.2.10:8080/api` → (`192.0.2.10`, `:8080/api`); a scheme is dropped;
    /// `[::1]:8080` keeps its brackets in the host.
    static func split(_ address: String) -> (host: String, tail: String) {
        var text = Substring(address)
        if let range = text.range(of: "://") { text = text[range.upperBound...] }
        let hostEnd: Substring.Index
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            hostEnd = text.index(after: close)
        } else {
            hostEnd = text.firstIndex(where: { $0 == ":" || $0 == "/" }) ?? text.endIndex
        }
        return (String(text[..<hostEnd]), String(text[hostEnd...]))
    }
}
