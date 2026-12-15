import AppKit
import Darwin
import Foundation
import UsageBarCore

umask(0o077)

let sessionStore = SessionStore()
do {
  try sessionStore.ensureHardenedDirectory()
} catch {
  fputs("UsageBar failed to prepare config directory: \(error.localizedDescription)\n", stderr)
  exit(1)
}

let lockPath = sessionStore.lockURL().path
let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
guard lockFD >= 0 else {
  fputs("UsageBar failed to open lock file.\n", stderr)
  exit(1)
}
if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
  DistributedNotificationCenter.default().postNotificationName(
    reopenNotificationName,
    object: nil,
    userInfo: nil,
    deliverImmediately: true
  )
  close(lockFD)
  exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
