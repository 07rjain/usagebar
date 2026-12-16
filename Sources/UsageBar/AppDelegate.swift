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

    button.image = makeMenuBarIcon(
      peakUsedPercent: agg.peakUsedPercent,
      anyPairRequired: feedStore.anyPairRequired
    )
    button.title = ""
    button.imagePosition = .imageOnly

    var lines = ["UsageBar v\(feedStore.appVersion)"]
    if let update = feedStore.availableUpdate {
      lines.append("Update available: \(update.tagName)")
    }
    for snap in feedStore.activeSnapshots {
      lines.append("\(snap.label): \(snap.state.shortLabel)")
    }
    if let peak = agg.peakUsedPercent {
      let band = UsageBand(usedPercent: peak)
      lines.append("Peak limit: \(Int(peak.rounded()))% used (\(band.rangeLabel))")
    }
    button.toolTip = lines.joined(separator: "\n")
  }

  private func makeMenuBarIcon(peakUsedPercent: Double?, anyPairRequired: Bool) -> NSImage {
    let iconSize = NSSize(width: 18, height: 18)

    if anyPairRequired {
      let symbol =
        NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "UsageBar — Pair required")
        ?? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "UsageBar — Pair required")
      if let symbol {
        let image = NSImage(size: iconSize, flipped: false) { rect in
          let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
          let tint = isDark
            ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)
            : NSColor(srgbRed: 0.90, green: 0.45, blue: 0.0, alpha: 1.0)
          let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
          let rendered = symbol.withSymbolConfiguration(config) ?? symbol
          let drawRect = NSRect(
            x: (rect.width - rendered.size.width) / 2,
            y: (rect.height - rendered.size.height) / 2,
            width: rendered.size.width,
            height: rendered.size.height
          )
          rendered.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
          return true
        }
        image.isTemplate = false
        return image
      }
    }

    let image = NSImage(size: iconSize, flipped: false) { rect in
      let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      let center = NSPoint(x: rect.midX, y: rect.midY)
      let radius: CGFloat = 6.2
      let lineWidth: CGFloat = 2.35

      guard let peak = peakUsedPercent else {
        // Connecting / no readings yet: subtle neutral ring + center dot
        let trackColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.50 : 0.45)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        trackColor.setStroke()
        track.stroke()

        let dotRect = NSRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6)
        NSColor.labelColor.withAlphaComponent(isDark ? 0.65 : 0.55).setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        return true
      }

      let clamped = min(100, max(0, peak.isFinite ? peak : 0))
      let band = UsageBand(usedPercent: clamped)
      let activeColor = Self.menuBarColor(for: band, isDark: isDark)

      // Full tinted background track so the circle silhouette & color band stay clear at any %
      let track = NSBezierPath()
      track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
      track.lineWidth = lineWidth
      activeColor.withAlphaComponent(isDark ? 0.30 : 0.28).setStroke()
      track.stroke()

      // Active clockwise progress arc from 12 o'clock (minimum 8% sweep so 0% remains legible)
      let fraction = max(0.08, clamped / 100.0)
      let arc = NSBezierPath()
      if fraction >= 0.999 {
        arc.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
      } else {
        let startAngle: CGFloat = 90
        let endAngle: CGFloat = 90 - CGFloat(fraction) * 360
        arc.appendArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
      }
      arc.lineWidth = lineWidth
      arc.lineCapStyle = .round
      activeColor.setStroke()
      arc.stroke()

      // Subtle center dot in the active band color
      let dotRadius: CGFloat = 1.9
      let dotRect = NSRect(
        x: center.x - dotRadius,
        y: center.y - dotRadius,
        width: dotRadius * 2,
        height: dotRadius * 2
      )
      activeColor.setFill()
      NSBezierPath(ovalIn: dotRect).fill()

      return true
    }
    image.isTemplate = false
    return image
  }

  private static func menuBarColor(for band: UsageBand, isDark: Bool) -> NSColor {
    switch band {
    case .low:
      // 0–25% used: Green
      return isDark
        ? NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
        : NSColor(srgbRed: 0.12, green: 0.68, blue: 0.27, alpha: 1.0)
    case .moderate:
      // 25–50% used: Warm Yellow / Amber
      return isDark
        ? NSColor(srgbRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0)
        : NSColor(srgbRed: 0.85, green: 0.61, blue: 0.0, alpha: 1.0)
    case .high:
      // 50–75% used: Orange
      return isDark
        ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)
        : NSColor(srgbRed: 0.94, green: 0.47, blue: 0.0, alpha: 1.0)
    case .critical:
      // 75–100% used: Red
      return isDark
        ? NSColor(srgbRed: 1.0, green: 0.27, blue: 0.23, alpha: 1.0)
        : NSColor(srgbRed: 0.90, green: 0.20, blue: 0.16, alpha: 1.0)
    }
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
