import CoreGraphics
import Foundation

/// A safety net that doesn't depend on the model: the prompt asks for `confirm` right before
/// anything outward-facing or destructive, and when that line is missing the agent loop asks the
/// user itself. Covers clicking a Send / Delete / Buy-style button, ⌘Return (send or submit in most
/// apps), ⇧⌘D in Mail, and Return or a `\n` in a messaging app, where Return sends.
///
/// Labels are matched in English and Vietnamese only; this backs up the model's own `confirm`, it doesn't replace it.
enum RiskGate {

    /// The question to ask before `action`, or nil when it needs no approval.
    /// - Parameters:
    ///   - screen: The observation the model is acting on (element ids refer to it).
    ///   - openedApp: The target of an `open` earlier in the same batch: later keys and typing
    ///     probably go to that app rather than the one on `screen`.
    static func question(for action: Action, screen: ScreenObservation?, openedApp: String?) -> String? {
        let appName = openedApp ?? screen?.appName ?? "the app"
        switch action {
        case let .click(target, button, _, _):
            guard button == .left, let screen, let element = element(at: target, in: screen) else { return nil }
            if let label = riskyLabel(element) { return "Click “\(label)” in \(screen.appName)?" }
            if let warning = confirmsWarning(element, in: screen) {
                return "Click “\(ObservationFormatter.clean(element.label, max: 40))” in \(screen.appName)? The screen says “\(warning)”."
            }
            return nil

        case let .drag(_, to):
            guard let screen, let element = element(at: to, in: screen, roles: nil),
                  isTrash(element.label) else { return nil }
            return "Drag to “\(ObservationFormatter.clean(element.label, max: 40))” in \(screen.appName)? It deletes what you drop."

        case let .type(text), let .set(_, text):
            if let command = dangerousShellText(text) {
                return "Type “\(command.truncatedForDisplay(40))” in \(appName)? It can change or delete files."
            }
            guard text.contains(where: \.isNewline), isMessagingApp(screen: screen, openedApp: openedApp) else { return nil }
            return "Type “\(text.truncatedForDisplay(40))” in \(appName)? Return sends the message."

        case let .key(combos):
            // Return or Space on a focused Send / Delete button presses it.
            if let screen, openedApp == nil,
               combos.contains(where: { ["return", "keypadenter", "space"].contains($0.key) && $0.modifiers.isEmpty }),
               let focused = screen.elements.first(where: \.focused), let label = riskyLabel(focused) {
                return "Press “\(label)” in \(screen.appName)? It's the focused button."
            }
            for combo in combos where combo.key == "return" || combo.key == "keypadenter" {
                let modifiers = Set(combo.modifiers)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    let shortcut = KeyCombo(modifiers: combo.modifiers, key: "Return").displayName
                    return "Press \(shortcut) in \(appName)? It usually sends or submits."
                }
                if modifiers.isDisjoint(with: [.shift, .option]), isMessagingApp(screen: screen, openedApp: openedApp) {
                    return "Press Return in \(appName)? It sends the message."
                }
            }
            let inMail = openedApp.map { normalizedAppName($0) == "mail" } ?? (screen?.bundleID == "com.apple.mail")
            if inMail, combos.contains(where: { $0.key == "d" && Set($0.modifiers) == [.command, .shift] }) {
                return "Send the message (⇧⌘D)?"
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: Buttons

    /// Roles that commit something when clicked. Text fields are left out on purpose: a chat
    /// field's placeholder ("Send a message") is not a send button.
    private static let committingRoles: Set<String> = ["AXButton", "AXMenuItem", "AXMenuButton", "AXLink"]

    /// Label beginnings (whole words) of buttons that send, publish, pay or delete.
    private static let riskyPhrases: [[String]] = [
        ["send"], ["post"], ["publish"], ["submit"], ["reply"], ["tweet"],
        ["buy"], ["purchase"], ["pay"], ["place", "order"], ["place", "your", "order"], ["order", "now"],
        ["checkout"], ["check", "out"], ["proceed", "to", "checkout"], ["transfer"],
        ["delete"], ["remove"], ["erase"], ["discard"], ["empty", "trash"], ["empty", "bin"],
        ["move", "to", "trash"], ["move", "to", "bin"], ["uninstall"], ["sign", "out"], ["log", "out"],
    ]

    /// The same in Vietnamese, in the spelling `normalized` produces. Words are written as separate syllables,
    /// so these labels may be longer than English ones.
    private static let vietnameseRiskyPhrases: [[String]] = [
        "gửi", "đăng bài", "đăng tin", "đăng ảnh", "đăng video", "đăng lên", "đăng ngay", "đăng bình luận",
        "xuất bản", "nộp", "trả lời",
        "mua", "thanh toán", "trả tiền", "đặt hàng", "đặt mua", "chuyển tiền", "chuyển khoản",
        "tiến hành thanh toán", "tiến hành đặt hàng",
        "xác nhận thanh toán", "xác nhận đặt hàng", "xác nhận chuyển tiền", "xác nhận xóa",
        "xóa", "gỡ", "loại bỏ", "bỏ thay đổi", "hủy thay đổi", "hủy bỏ thay đổi",
        "chuyển vào thùng rác", "di chuyển vào thùng rác", "bỏ vào thùng rác", "đưa vào thùng rác", "cho vào thùng rác",
        "làm trống thùng rác", "làm rỗng thùng rác", "dọn sạch thùng rác", "đổ thùng rác",
        "đăng xuất",
    ].map { $0.split(separator: " ").map(String.init) }

    /// "Đăng" alone posts, but "Đăng nhập" (sign in) and "Đăng ký" (sign up) are harmless.
    private static let vietnameseRiskyLabels: Set<String> = ["đăng"]

    /// Harmless labels that begin with a risky phrase: "Mua sắm" is a Shopping tab.
    private static let vietnameseHarmlessLabels: Set<String> = ["mua sắm"]

    private static func isVietnameseRisky(_ words: [String]) -> Bool {
        let label = words.joined(separator: " ")
        if vietnameseRiskyLabels.contains(label) { return true }
        return words.count <= 6 && !vietnameseHarmlessLabels.contains(label)
            && vietnameseRiskyPhrases.contains { words.starts(with: $0) }
    }

    /// The element a click lands on: by id, or the smallest element of `roles` (any role for nil) under a point.
    static func element(at target: Target, in screen: ScreenObservation,
                        roles: Set<String>? = committingRoles) -> UIElementInfo? {
        switch target {
        case let .element(id):
            return screen.elements.first { $0.id == id }
        case let .point(canvasPoint):
            let point = screen.canvas.toScreen(canvasPoint)
            return screen.elements
                .filter { (roles?.contains($0.role) ?? true) && $0.frame.contains(point) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    /// The words of a label, lowercased, with invisible characters removed ("Se\u{200B}nd" is "send").
    static func words(_ label: String) -> [String] {
        let visible = String(String.UnicodeScalarView(label.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        return normalized(visible).split { !$0.isLetter }.map(String.init)
    }

    /// Lowercased and precomposed, with one spelling for Vietnamese words whose tone mark can sit on either
    /// vowel ("xoá" and "xóa", "huỷ" and "hủy").
    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
            .replacingOccurrences(of: "xoá", with: "xóa")
            .replacingOccurrences(of: "huỷ", with: "hủy")
    }

    /// The element's label (cleaned for display) when clicking it looks outward-facing or destructive.
    static func riskyLabel(_ element: UIElementInfo) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput else { return nil }
        let words = words(element.label)
        // Short labels only: a long link text that merely mentions "delete" is not a Delete button.
        let isEnglishRisky = words.count <= 4 && riskyPhrases.contains { words.starts(with: $0) }
        guard isEnglishRisky || isVietnameseRisky(words) else { return nil }
        return ObservationFormatter.clean(element.label, max: 40)
    }

    // MARK: Confirmation dialogs

    /// Generic confirm buttons: harmless alone, risky when they answer a warning.
    private static let confirmLabels: Set<String> = ["ok", "yes", "continue", "confirm", "proceed", "agree", "allow", "i understand",
                                                     "có", "đồng ý", "tiếp tục", "vẫn tiếp tục", "xác nhận", "tiến hành",
                                                     "chấp nhận", "cho phép", "tôi hiểu", "tôi đã hiểu"]

    /// Phrases of a warning that a confirm button would accept.
    private static let warningPhrases = [
        "delete", "erase", "permanently", "cannot be undone", "can't be undone", "can not be undone",
        "remove", "discard", "overwrite", "replace the existing", "will be lost", "send", "purchase", "pay",
        "empty the trash", "uninstall", "factory reset", "sign out", "log out",
        "xóa", "vĩnh viễn", "không thể hoàn tác", "không thể khôi phục", "gỡ bỏ", "gỡ cài đặt", "loại bỏ",
        "ghi đè", "thay thế", "sẽ bị mất", "gửi", "mua", "thanh toán", "trả tiền", "chuyển tiền", "chuyển khoản",
        "đặt hàng", "làm trống thùng rác", "làm rỗng thùng rác", "khôi phục cài đặt gốc", "đăng xuất",
    ]

    /// Vietnamese for "sender" and "sent": they contain the word for "send" but warn of nothing.
    private static let harmlessWarningPhrases = ["người gửi", "đã gửi"]

    /// The warning text on screen when `element` is a generic confirm button ("OK", "Yes") and a visible text
    /// warns of deleting, sending or paying. (The text may be elsewhere on the screen: asking once too often
    /// is cheaper than confirming a deletion unasked.)
    static func confirmsWarning(_ element: UIElementInfo, in screen: ScreenObservation) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput,
              confirmLabels.contains(words(element.label).joined(separator: " ")) else { return nil }
        let texts = screen.elements.filter { $0.role == "AXStaticText" || $0.role == "AXHeading" }
            .map { ObservationFormatter.clean([$0.label, $0.value ?? ""].joined(separator: " "), max: 200) }
            + [screen.windowTitle ?? ""]
        for text in texts {
            let lowered = harmlessWarningPhrases.reduce(normalized(text)) { $0.replacingOccurrences(of: $1, with: " ") }
            let warns = warningPhrases.contains { phrase in
                lowered.range(of: "\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b", options: .regularExpression) != nil
            }
            if warns {
                return text.trimmingCharacters(in: .whitespaces).truncatedForDisplay(60)
            }
        }
        return nil
    }

    // MARK: Trash

    static func isTrash(_ label: String) -> Bool {
        let w = words(label)
        return w.contains("trash") || w.contains("bin") || w.contains("delete")
            || w.contains("xóa") || w.joined(separator: " ").contains("thùng rác")
    }

    // MARK: Shell commands

    /// Typed text that runs a command able to change or delete files: `sudo`, `rm -r`/`-f`, piping a download
    /// into a shell, disk erasing, `chmod -R`, … Returns the matching command.
    static func dangerousShellText(_ text: String) -> String? {
        let patterns = [
            #"(^|[\s;&|(])sudo\s"#, #"(^|[\s;&|(])rm\s+-[a-zA-Z]*[rf]"#, #"(curl|wget)[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b"#,
            #"(^|[\s;&|(])mkfs"#, #"diskutil\s+(erase|partition|zero)"#, #"(^|[\s;&|(])dd\s+if="#,
            #"chmod\s+-R\s"#, #"chown\s+-R\s"#, #":\(\)\s*\{"#, #"git\s+push\s+(-f|--force)"#,
        ]
        for pattern in patterns {
            if let match = text.range(of: pattern, options: .regularExpression) {
                // The match may begin with the whitespace before the command.
                let start = text[match].firstIndex { !$0.isWhitespace } ?? match.lowerBound
                let range = start..<match.upperBound
                let lineStart = text[..<range.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
                let lineEnd = text[range.lowerBound...].firstIndex(where: \.isNewline) ?? text.endIndex
                return String(text[lineStart..<lineEnd]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: Messaging apps (Return sends)

    private static let messagingBundleIDs: Set<String> = [
        "com.apple.MobileSMS", "com.apple.iChat", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "com.microsoft.teams", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
        "com.facebook.archon.developerID", "jp.naver.line.mac", "com.tencent.xinWeChat", "com.skype.skype",
    ]

    private static let messagingAppNames: Set<String> = [
        "messages", "slack", "discord", "whatsapp", "telegram", "microsoft teams", "teams", "signal",
        "messenger", "line", "wechat", "skype",
        "zalo", "tin nhắn", // "Tin nhắn" is Messages on a Vietnamese Mac
    ]

    static func isMessagingApp(screen: ScreenObservation?, openedApp: String?) -> Bool {
        if let openedApp { return messagingAppNames.contains(normalizedAppName(openedApp)) }
        guard let screen else { return false }
        return screen.bundleID.map { messagingBundleIDs.contains($0) } ?? false
            || messagingAppNames.contains(normalizedAppName(screen.appName))
    }

    private static func normalizedAppName(_ name: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if n.hasSuffix(".app") { n.removeLast(4) }
        return n
    }
}

/// Checks the executor runs on an element right before acting on it.
public enum ElementCheck {
    /// Whether an element's label changed in a way that matters for safety between the observation the model
    /// acted on and now: one of the labels is a Send / Delete-style one and the other isn't, or they start with
    /// different words ("Cancel" became "Delete", "Save" became "Send"). Cosmetic changes ("Send" vs
    /// "Send message") and changes between harmless labels don't count.
    public static func labelChangeMatters(role: String, old: String, new: String) -> Bool {
        let oldWords = RiskGate.words(old)
        let newWords = RiskGate.words(new)
        guard !oldWords.isEmpty, !newWords.isEmpty, oldWords != newWords else { return false }
        let oldRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: old, frame: .zero)) != nil
        let newRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: new, frame: .zero)) != nil
        if oldRisky != newRisky { return true }
        return oldRisky && newRisky && oldWords.first != newWords.first
    }
}
