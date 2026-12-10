import Foundation
import os
import UIKit

/// Evidence for "the UI froze and nothing responds to taps" — which has two
/// different causes worth telling apart:
/// - the main thread is blocked (a hang): a background watchdog notices when
///   the main queue stops answering and logs how long it was stuck;
/// - the app runs but something invisible covers it (e.g. a leftover
///   full-screen video window): on every return to the foreground, the
///   windows above the app's own are logged.
/// Logged under subsystem `app.streamcenter`, category `freeze` — readable from
/// a plugged-in device (Console.app, or `log collect`).
enum FreezeMonitor {
  private static let log = Logger(subsystem: "app.streamcenter", category: "freeze")
  private static let stallThreshold: TimeInterval = 2

  static func start() {
    let thread = Thread {
      while true {
        let answered = DispatchSemaphore(value: 0)
        let asked = Date()
        DispatchQueue.main.async { answered.signal() }
        if answered.wait(timeout: .now() + stallThreshold) == .timedOut {
          answered.wait()
          let stuck = Date().timeIntervalSince(asked)
          log.error("main thread stalled for \(stuck, format: .fixed(precision: 1)) s")
        }
        Thread.sleep(forTimeInterval: 1)
      }
    }
    thread.name = "FreezeMonitor"
    thread.qualityOfService = .utility
    thread.start()
  }

  /// Windows other than the app's main one that are showing and can take
  /// touches — candidates for an invisible layer swallowing taps.
  @MainActor
  static func logOverlayWindows() {
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
      let extra = scene.windows.filter { !$0.isKeyWindow && !$0.isHidden && $0.isUserInteractionEnabled && $0.alpha > 0 }
      for w in extra {
        log.notice("visible extra window on return: \(String(describing: type(of: w)), privacy: .public) level \(w.windowLevel.rawValue) frame \(String(describing: w.frame), privacy: .public)")
      }
    }
  }
}
