import Darwin
import Foundation
import SystemConfiguration

/// 从 root LaunchDaemon 向当前桌面用户发送 macOS 系统通知（即使 App 未打开）。
enum UserNotificationSender {
    static func send(title: String, message: String) {
        guard let uid = activeConsoleUID() else { return }

        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = [
                "asuser",
                String(uid),
                "/usr/bin/osascript",
                "-e", "on run argv",
                "-e", "display notification (item 1 of argv) with title (item 2 of argv)",
                "-e", "end run",
                message,
                title,
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    private static func activeConsoleUID() -> uid_t? {
        var uid: uid_t = 0
        guard let user = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              !user.isEmpty,
              user != "loginwindow",
              uid != 0 else {
            return nil
        }
        return uid
    }
}
