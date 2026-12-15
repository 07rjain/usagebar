import AppKit
import Combine
import SwiftUI
import UsageBarCore

public let reopenNotificationName = Notification.Name("wtf.subdomain.usagebar.reopen")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let popover = NSPopover()
  private let feedStore = FeedStore()
  private var fallbackAnchor: NSPanel?
  private var cancellables = Set<AnyCancellable>()

  func applicationDidFinishLaunching(_ notification: Notification) {
    installEditMainMenu()

    if let button = statusItem.button {
      button.target = self
      button.action = #selector(togglePopover)
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      updateStatusItemAppearance()
    }

    popover.delegate = self
    popover.behavior = .transient
    popover.animates = true
    let hosting = NSHostingController(rootView: UsagePanelView(store: feedStore))
    hosting.sizingOptions = .preferredContentSize
    popover.contentViewController = hosting

    NSWorkspace.shared.notificationCenter.addObserver(
      self,
      selector: #selector(didWake),
      name: NSWorkspace.didWakeNotification,
      object: nil
    )

    DistributedNotificationCenter.default().addObserver(
      self,
      selector: #selector(handleReopenNotification),
      name: reopenNotificationName,
      object: nil
    )

    feedStore.objectWillChange
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        DispatchQueue.main.async { [weak self] in
          self?.updateStatusItemAppearance()
        }
      }
      .store(in: &cancellables)

    feedStore.start()
  }

  @objc private func didWake() {
    feedStore.handleSystemWake()
  }

  @objc private func handleReopenNotification() {
    showPopover()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showPopover()
    return true
  }

  func popoverDidClose(_ notification: Notification) {
    cleanupFallbackAnchor()
  }

  @objc private func togglePopover() {
    if popover.isShown {
      popover.performClose(nil)
    } else {
      showPopover()
    }
  }

  private func updateStatusItemAppearance() {
    guard let button = statusItem.button else { return }
    let agg = feedStore.aggregated

    let symbolName: String
    if feedStore.anyPairRequired {
      symbolName = "exclamationmark.triangle"
    } else if let peak = agg.peakUsedPercent {
      if peak >= 90 {
        symbolName = "gauge.with.dots.needle.100percent"
      } else if peak >= 60 {
        symbolName = "gauge.with.dots.needle.67percent"
      } else if peak >= 25 {
        symbolName = "gauge.with.dots.needle.33percent"
      } else {
        symbolName = "gauge.with.dots.needle.0percent"
      }
    } else {
      symbolName = "gauge.with.dots.needle.33percent"
    }

    let image =
      NSImage(systemSymbolName: symbolName, accessibilityDescription: "UsageBar")
      ?? NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "UsageBar")
    image?.isTemplate = true
    button.image = image

    if let peak = agg.peakUsedPercent, peak >= 75 {
      button.title = " \(Int(peak.rounded()))%"
      button.imagePosition = .imageLeading
    } else {
      button.title = ""
      button.imagePosition = .imageOnly
    }

    var lines = ["UsageBar v\(feedStore.appVersion)"]
    if let update = feedStore.availableUpdate {
      lines.append("Update available: \(update.tagName)")
    }
    for snap in feedStore.activeSnapshots {
      lines.append("\(snap.label): \(snap.state.shortLabel)")
    }
    if let peak = agg.peakUsedPercent {
      lines.append("Peak limit: \(Int(peak.rounded()))% used")
    }
    button.toolTip = lines.joined(separator: "\n")
  }

  private func showPopover() {
    feedStore.popoverOpened()
    if popover.isShown { return }

    if let button = statusItem.button,
      let window = button.window,
      window.isVisible,
      window.occlusionState.contains(.visible),
      let screen = window.screen,
      isPointVisibleInMenuBar(window.frame.centerPoint, on: screen)
    {
      NSApp.activate(ignoringOtherApps: true)
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      return
    }

    cleanupFallbackAnchor()
    let targetScreen =
      NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
      ?? NSScreen.main
      ?? NSScreen.screens.first

    let anchorOrigin: NSPoint
    if let screen = targetScreen {
      let visible = screen.visibleFrame
      let mouse = NSEvent.mouseLocation
      let nearMenuBar = mouse.y >= visible.maxY - 40
      let rawX = nearMenuBar ? mouse.x : visible.maxX - 200
      let clampedX = min(max(rawX, visible.minX + 190), visible.maxX - 190)
      anchorOrigin = NSPoint(x: clampedX, y: visible.maxY - 2)
    } else {
      anchorOrigin = NSEvent.mouseLocation
    }

    let panel = NSPanel(
      contentRect: NSRect(origin: anchorOrigin, size: NSSize(width: 1, height: 1)),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .transient]
    panel.orderFrontRegardless()
    fallbackAnchor = panel

    NSApp.activate(ignoringOtherApps: true)
    if let contentView = panel.contentView {
      popover.show(relativeTo: contentView.bounds, of: contentView, preferredEdge: .minY)
    }
  }

  private func isPointVisibleInMenuBar(_ point: NSPoint, on screen: NSScreen) -> Bool {
    guard screen.frame.contains(point) else { return false }
    if screen.safeAreaInsets.top == 0 {
      return true
    }
    if screen.auxiliaryTopRightArea?.contains(point) == true {
      return true
    }
    if screen.auxiliaryTopLeftArea?.contains(point) == true {
      return true
    }
    return false
  }

  private func cleanupFallbackAnchor() {
    fallbackAnchor?.orderOut(nil)
    fallbackAnchor = nil
  }

  /// Accessory (`LSUIElement`) apps need an Edit menu on `NSApp.mainMenu` so ⌘V/⌘C/⌘X/⌘A/⌘Z work in text fields.
  private func installEditMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(
      withTitle: "Quit UsageBar",
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    )
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    NSApp.mainMenu = mainMenu
  }
}

private extension NSRect {
  var centerPoint: NSPoint { NSPoint(x: midX, y: midY) }
}
