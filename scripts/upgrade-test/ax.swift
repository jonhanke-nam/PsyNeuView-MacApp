// Reads and presses what is on screen in the installed app (#130), the way
// VoiceOver does: the page's own buttons and the app's menus, through macOS
// accessibility. Nothing inside the app helps it.
//
//   ax trusted                 1 if macOS lets this tool do that
//   ax text <bundle id>        every text and button in the app's windows
//   ax press <bundle id> <re>  press the first button whose name matches
//   ax panel <bundle id> <re>  the same, only in a panel over a window: a save
//                              panel, or an alert
//   ax menu <bundle id> <re>   choose the first menu bar item that matches
import AppKit
import ApplicationServices

func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func string(_ e: AXUIElement, _ name: String) -> String { attribute(e, name) as? String ?? "" }
func children(_ e: AXUIElement) -> [AXUIElement] { attribute(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }

/// The words of an element: its title, description or value, or of its children.
func name(_ e: AXUIElement, depth: Int = 3) -> String {
    for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
        let s = string(e, key)
        if !s.isEmpty { return s }
    }
    guard depth > 0 else { return "" }
    return children(e).map { name($0, depth: depth - 1) }.filter { !$0.isEmpty }.joined(separator: " ")
}

/// Visit every element under `roots`; stop when `visit` returns true.
func walk(_ roots: [AXUIElement], _ visit: (AXUIElement, String) -> Bool) {
    var queue = roots
    var seen = 0
    while !queue.isEmpty, seen < 20_000 {
        let e = queue.removeFirst()
        seen += 1
        if visit(e, string(e, kAXRoleAttribute)) { return }
        queue.append(contentsOf: children(e))
    }
}

let args = CommandLine.arguments
guard args.count > 1 else { exit(2) }
if args[1] == "trusted" {
    print(AXIsProcessTrusted() ? 1 : 0)
    exit(0)
}
guard args.count > 2, let app = NSRunningApplication.runningApplications(withBundleIdentifier: args[2]).first else {
    FileHandle.standardError.write(Data("not running\n".utf8))
    exit(3)
}
let root = AXUIElementCreateApplication(app.processIdentifier)
AXUIElementSetMessagingTimeout(root, 10)
let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []

func matches(_ s: String) -> Bool {
    args.count > 3 && s.range(of: args[3], options: .regularExpression) != nil
}

switch args[1] {
case "text":
    walk(windows) { e, role in
        if role == kAXStaticTextRole as String { print("text: \(name(e))") }
        if role == kAXButtonRole as String || role == kAXPopUpButtonRole as String || role == kAXMenuButtonRole as String {
            print("button: \(name(e))")
        }
        return false
    }
case "press", "panel":
    var roots = windows
    if args[1] == "panel" {
        roots = []
        walk(windows) { e, role in
            if role == kAXSheetRole as String { roots.append(e) }
            return false
        }
    }
    var found: AXUIElement?
    walk(roots) { e, role in
        guard role == kAXButtonRole as String, matches(name(e)) else { return false }
        found = e
        return true
    }
    guard let found else { exit(4) }
    print("pressed: \(name(found))")
    let result = AXUIElementPerformAction(found, kAXPressAction as CFString)
    // An action that opens an alert or quits the app can answer late.
    exit(result == .success || result == .cannotComplete ? 0 : 5)
case "menu":
    guard let bar = attribute(root, kAXMenuBarAttribute) else { exit(4) }
    var found: AXUIElement?
    walk([bar as! AXUIElement]) { e, role in
        guard role == kAXMenuItemRole as String, matches(name(e, depth: 0)) else { return false }
        found = e
        return true
    }
    guard let found else { exit(4) }
    // Choosing one that is greyed out does nothing, and macOS doesn't say so.
    let grey = attribute(found, kAXEnabledAttribute) as? Bool == false ? " (greyed out)" : ""
    print("chose: \(name(found, depth: 0))\(grey)")
    let result = AXUIElementPerformAction(found, kAXPressAction as CFString)
    exit(result == .success || result == .cannotComplete ? 0 : 5)
default:
    exit(2)
}
