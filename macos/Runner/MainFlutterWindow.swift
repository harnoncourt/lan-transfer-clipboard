import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.title = "LAN Transfer"
    self.minSize = NSSize(width: 980, height: 640)
    self.setFrame(windowFrame, display: true)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    let platform = FlutterMethodChannel(
      name: "app.local.lan_transfer_clipboard/platform",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    platform.setMethodCallHandler { call, result in
      guard call.method == "availableBytes" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let path = call.arguments as? String,
            let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
            let free = attrs[.systemFreeSize] as? NSNumber else {
        result(FlutterError(code: "space_unavailable", message: nil, details: nil))
        return
      }
      result(free.int64Value)
    }

    super.awakeFromNib()
  }
}
