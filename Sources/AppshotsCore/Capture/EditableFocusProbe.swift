import ApplicationServices
import Foundation

// AX 对端可能无响应。元素留在独立 actor 内，不跨线程传递，也不读取文本值。
actor EditableFocusProbe {
    private let app: AXUIElement
    private var previous: AXUIElement?
    private var stability = FocusStability()

    init(pid: pid_t) {
        app = AXUIElementCreateApplication(pid)
    }

    func sample() -> Bool {
        accept(focusedEditor())
    }

    private func accept(_ candidate: AXUIElement?) -> Bool {
        guard let element = candidate else {
            previous = nil
            return stability.observe(editable: false, same: false)
        }
        let same = previous.map { CFEqual($0, element) } == true
        previous = element
        return stability.observe(editable: true, same: same)
    }

    private func focusedEditor() -> AXUIElement? {
        // 每次 IPC 最多请求 5 ms；树未就绪、只读或角色不明均走保守路径。
        var focused: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app, 0.005) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, let element = cuAXElement(from: focused),
              AXUIElementSetMessagingTimeout(element, 0.005) == .success else { return nil }
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXFocusedAttribute]
        var response: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &response) == .success,
              let values = response as? [Any], values.count == keys.count,
              let role = values[0] as? String, [kAXTextFieldRole, kAXTextAreaRole].contains(role),
              values[1] as? String != kAXSecureTextFieldSubrole,
              values[2] as? Bool == true, values[3] as? Bool == true else { return nil }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue else { return nil }
        return element
    }
}

struct FocusStability {
    private var matches = 0

    mutating func observe(editable: Bool, same: Bool) -> Bool {
        matches = editable ? (same ? matches + 1 : 1) : 0
        return matches >= 3
    }
}
