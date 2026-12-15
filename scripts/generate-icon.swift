#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
  fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
  exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: px,
    pixelsHigh: px,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
  )!
  rep.size = NSSize(width: px, height: px)

  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let rect = NSRect(x: 0, y: 0, width: px, height: px)
  let inset = CGFloat(px) * 0.08
  let rounded = NSBezierPath(
    roundedRect: rect.insetBy(dx: inset, dy: inset),
    xRadius: CGFloat(px) * 0.22,
    yRadius: CGFloat(px) * 0.22
  )

  let gradient = NSGradient(
    starting: NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.17, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0)
  )!
  gradient.draw(in: rounded, angle: -90)

  // Subtle top border highlight
  NSColor.white.withAlphaComponent(0.10).setStroke()
  rounded.lineWidth = max(1, CGFloat(px) * 0.012)
  rounded.stroke()

  // Gauge arc
  let center = NSPoint(x: CGFloat(px) / 2, y: CGFloat(px) * 0.43)
  let radius = CGFloat(px) * 0.28
  let track = NSBezierPath()
  track.appendArc(withCenter: center, radius: radius, startAngle: 205, endAngle: -25, clockwise: true)
  track.lineWidth = max(2, CGFloat(px) * 0.068)
  track.lineCapStyle = .round
  NSColor.white.withAlphaComponent(0.16).setStroke()
  track.stroke()

  let fill = NSBezierPath()
  fill.appendArc(withCenter: center, radius: radius, startAngle: 205, endAngle: 42, clockwise: true)
  fill.lineWidth = max(2, CGFloat(px) * 0.068)
  fill.lineCapStyle = .round
  NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0).setStroke()
  fill.stroke()

  // Needle
  let needle = NSBezierPath()
  let angleRad = 42.0 * Double.pi / 180.0
  needle.move(to: center)
  needle.line(
    to: NSPoint(
      x: center.x + CGFloat(cos(angleRad)) * radius * 0.72,
      y: center.y + CGFloat(sin(angleRad)) * radius * 0.72
    )
  )
  needle.lineWidth = max(1.5, CGFloat(px) * 0.046)
  needle.lineCapStyle = .round
  NSColor.white.setStroke()
  needle.stroke()

  let dotR = max(1.5, CGFloat(px) * 0.056)
  let dot = NSBezierPath(
    ovalIn: NSRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)
  )
  NSColor.white.setFill()
  dot.fill()

  NSGraphicsContext.restoreGraphicsState()

  let png = rep.representation(using: .png, properties: [:])!
  try png.write(to: outDir.appendingPathComponent(name))
}
