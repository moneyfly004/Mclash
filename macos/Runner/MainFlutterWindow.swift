import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
    override func awakeFromNib() {
        let flutterViewController = FlutterViewController()
        let windowFrame = self.frame
        self.contentViewController = flutterViewController
        self.setFrame(windowFrame, display: false)
        self.setContentSize(NSSize(width: 400, height: 700))
        // 启动阶段先把窗口设成完全透明：Flutter 引擎/首帧还没画出来时，
        // 用户会看到一块纯黑窗口（真机反馈「打开后黑屏好几秒」）。
        // Dart 侧首帧渲染完成后会调 windowManager.setOpacity(1.0) 再显示窗口，
        // 因此窗口出现时已经是正常界面，不会再有黑屏。
        self.alphaValue = 0
        self.backgroundColor = NSColor.windowBackgroundColor
        RegisterGeneratedPlugins(registry: flutterViewController)

        super.awakeFromNib()
    }
}
