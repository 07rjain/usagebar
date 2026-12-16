import AppKit
import SwiftUI
import UsageBarCore

private enum PanelPage: Equatable {
  case usage
  case pair
  case settings
}

struct UsagePanelView: View {
  @Environment(\.colorScheme) private var colorScheme
  @ObservedObject var store: FeedStore
  @State private var page: PanelPage = .usage
  @State private var pairIsRemote = false

  var body: some View {
    let state = store.aggregated
    VStack(spacing: 0) {
      headerBar
      Divider()

      switch page {
      case .pair:
        PairHostView(store: store, isRemote: $pairIsRemote) {
          page = .usage
        }
      case .settings:
        SettingsAboutView(
          store: store,
          onPairLocal: {
            pairIsRemote = false
            page = .pair
          },
          onPairRemote: {
            pairIsRemote = true
            page = .pair
          },
          onBack: {
            page = .usage
          }
        )
      case .usage:
        contentScroll(state: state)
      }

      Divider()
      footerBar
    }
    .frame(width: 372)
    .frame(minHeight: 260, idealHeight: idealHeight(for: state), maxHeight: 590)
  }

  private func idealHeight(for state: AggregatedUsageState) -> CGFloat {
    switch page {
    case .pair:
      return 410
    case .settings:
      return 520
    case .usage:
      if state.accounts.isEmpty && state.notices.isEmpty && store.unpairedDiscoveredPeers.isEmpty
        && store.availableUpdate == nil
      {
        return 275
      }
      let accountHeight = state.accounts.reduce(CGFloat(0)) { acc, item in
        acc + 52 + CGFloat(item.limits.count) * 44
      }
      let noticeHeight = CGFloat(state.notices.count) * 58
      let bannerHeight: CGFloat =
        (store.unpairedDiscoveredPeers.isEmpty ? 0 : 72)
        + (store.availableUpdate == nil ? 0 : 66)
      return min(590, max(280, 118 + accountHeight + noticeHeight + bannerHeight))
    }
  }

  // MARK: - Header

  private var headerBar: some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(alignment: .leading, spacing: 5) {
        Text("UsageBar")
          .font(.system(size: 16, weight: .semibold))
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 10) {
            ForEach(store.activeSnapshots, id: \.host) { snap in
              hostBadge(snap)
            }
          }
        }
      }

      Spacer(minLength: 4)

      Button {
        store.refreshAll()
      } label: {
        Image(systemName: "arrow.clockwise")
          .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
          .animation(
            store.isRefreshing
              ? .linear(duration: 0.9).repeatForever(autoreverses: false)
              : .default,
            value: store.isRefreshing
          )
      }
      .buttonStyle(.borderless)
      .disabled(store.isRefreshing)
      .keyboardShortcut("r", modifiers: .command)
      .help("Refresh limits & sync linked machines (⌘R)")
      .accessibilityLabel("Refresh limits")

      Button {
        page = (page == .settings) ? .usage : .settings
      } label: {
        Image(systemName: page == .settings ? "gearshape.fill" : "gearshape")
          .overlay(alignment: .topTrailing) {
            if store.availableUpdate != nil && page != .settings {
              Circle()
                .fill(Color.green)
                .frame(width: 6, height: 6)
                .offset(x: 2, y: -2)
            }
          }
      }
      .buttonStyle(.borderless)
      .keyboardShortcut(",", modifiers: .command)
      .help("Settings & About (⌘,)")
      .accessibilityLabel("Settings and About")

      Menu {
        Button("Settings & About…") {
          page = .settings
        }
        Divider()
        Button("Sync Linked Machines") {
          store.syncLinkedPeers()
        }
        Button("Pair Local Mac…") {
          pairIsRemote = false
          page = .pair
        }
        Button("Add Remote Host…") {
          pairIsRemote = true
          page = .pair
        }
        if !store.remoteHosts.isEmpty {
          Menu("Remove Host") {
            ForEach(store.remoteHosts, id: \.host) { snap in
              Button(snap.label) {
                store.forgetHost(snap.host)
              }
            }
          }
        }
        Divider()
        if let update = store.availableUpdate {
          Button("Update to \(update.tagName)…") {
            store.installAvailableUpdate()
          }
          .disabled(store.isInstallingUpdate)
        } else {
          Button(store.isCheckingUpdates ? "Checking for Updates…" : "Check for Updates…") {
            Task { await store.checkForUpdates(userInitiated: true) }
          }
          .disabled(store.isCheckingUpdates || store.isInstallingUpdate)
        }
        Divider()
        Button("Quit UsageBar") {
          NSApp.terminate(nil)
        }
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .help("More options")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  private func hostBadge(_ snap: FeedSnapshot) -> some View {
    let dotColor: Color
    switch snap.state {
    case .live:
      dotColor = snap.lastRefreshError == nil ? .green : .orange
    case .connecting:
      dotColor = .yellow
    case .offline:
      dotColor = .orange
    case .idMismatch, .pairRequired:
      dotColor = .red
    }

    let suffix: String
    if snap.state.isLive {
      suffix = snap.lastRefreshError != nil ? " · Refresh error" : ""
    } else {
      suffix = " · \(snap.state.shortLabel)"
    }

    let tooltip = [snap.state.detail, snap.lastRefreshError].compactMap { $0 }.joined(separator: "\n")

    return HStack(spacing: 5) {
      Circle().fill(dotColor).frame(width: 7, height: 7)
      Text(snap.label + suffix)
        .lineLimit(1)
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .help(tooltip.isEmpty ? "\(snap.label): \(snap.state.shortLabel)" : tooltip)
  }

  // MARK: - Main Content

  private func contentScroll(state: AggregatedUsageState) -> some View {
    ScrollView {
      VStack(spacing: 11) {
        if let update = store.availableUpdate {
          updateAvailableBanner(update)
        } else if let statusMsg = store.updateStatusMessage {
          updateStatusBanner(statusMsg)
        }

        if store.anyPairRequired {
          pairRequiredBanner
        }

        if !store.unpairedDiscoveredPeers.isEmpty && !store.anyHostCanAutoPairPeers {
          discoveredPeersBanner(store.unpairedDiscoveredPeers)
        }

        if state.accounts.isEmpty && state.notices.isEmpty {
          emptyStateView
        } else {
          ForEach(state.accounts) { account in
            accountCard(account)
          }

          if !state.notices.isEmpty {
            ForEach(state.notices) { notice in
              noticeCard(notice)
            }
          }
        }
      }
      .padding(13)
    }
    .frame(maxHeight: .infinity)
  }

  private func updateAvailableBanner(_ release: ReleaseInfo) -> some View {
    HStack(alignment: .center, spacing: 8) {
      Image(systemName: "arrow.down.circle.fill")
        .foregroundStyle(.green)
      VStack(alignment: .leading, spacing: 2) {
        Text("Update available: \(release.tagName)")
          .font(.caption.weight(.semibold))
        Text(store.updateStatusMessage ?? "Current: v\(store.appVersion) · Verified via SHA-256")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
      Spacer(minLength: 4)
      Button(store.isInstallingUpdate ? "Updating…" : "Update") {
        store.installAvailableUpdate()
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
      .disabled(store.isInstallingUpdate)
    }
    .padding(10)
    .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
  }

  private func updateStatusBanner(_ message: String) -> some View {
    HStack(spacing: 6) {
      Image(systemName: "info.circle")
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(message)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
      Spacer()
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
  }

  private func discoveredPeersBanner(_ peers: [PeerLinkSummary]) -> some View {
    let names = peers.map(\.label).joined(separator: ", ")
    return HStack(alignment: .top, spacing: 8) {
      Image(systemName: "network")
        .foregroundStyle(.blue)
        .padding(.top, 2)
      VStack(alignment: .leading, spacing: 2) {
        Text("Found \(peers.count) linked \(peers.count == 1 ? "machine" : "machines")")
          .font(.caption.weight(.semibold))
        Text("\(names) — re-pair Mac once with Auto-pair enabled to connect all linked machines automatically.")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 4)
      Button("Enable") {
        pairIsRemote = false
        page = .pair
      }
      .controlSize(.small)
    }
    .padding(10)
    .background(Color.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
  }

  private var pairRequiredBanner: some View {
    let hostsNeedingPair = store.activeSnapshots.filter {
      if case .pairRequired = $0.state { return true }
      return false
    }
    let names = hostsNeedingPair.map(\.label).joined(separator: " & ")
    return HStack(spacing: 8) {
      Image(systemName: "key.slash")
        .foregroundStyle(.red)
      VStack(alignment: .leading, spacing: 2) {
        Text("\(names) needs pairing")
          .font(.caption.weight(.semibold))
        if let detail = hostsNeedingPair.first?.state.detail {
          Text(detail)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      Spacer()
      Button("Pair") {
        pairIsRemote = hostsNeedingPair.first?.host.isRemote ?? false
        page = .pair
      }
      .controlSize(.small)
    }
    .padding(10)
    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
  }

  private var emptyStateView: some View {
    VStack(spacing: 10) {
      Image(systemName: "gauge.with.dots.needle.33percent")
        .font(.title2)
        .foregroundStyle(.secondary)
      Text(
        store.anyPairRequired
          ? "Pair your Mac once to monitor all linked machines"
          : (store.allOffline ? "No connected servers" : "Waiting for usage limits…")
      )
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      if store.anyPairRequired {
        Button("Pair Host…") {
          pairIsRemote = false
          page = .pair
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 32)
  }

  private func accountCard(_ account: AggregatedAccount) -> some View {
    let cardShape = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let peakPercent = account.limits.map(\.usedPercent).max() ?? 0
    let accentColor = barTint(percent: peakPercent, isStale: account.isStale)
    let isDark = colorScheme == .dark

    return VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 5) {
        HStack(alignment: .center, spacing: 6) {
          Circle()
            .fill(accentColor)
            .frame(width: 7.5, height: 7.5)
            .shadow(color: account.isStale ? .clear : accentColor.opacity(0.45), radius: 2.5, x: 0, y: 0)

          Text(account.driverDisplayName)
            .font(.headline)

          if let plan = account.plan {
            Text(plan)
              .font(.caption2.weight(.medium))
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2)
              .background(.primary.opacity(isDark ? 0.09 : 0.065), in: Capsule())
              .overlay(Capsule().strokeBorder(.primary.opacity(isDark ? 0.10 : 0.06), lineWidth: 0.5))
              .foregroundStyle(.secondary)
          }

          Spacer()

          if account.isStale {
            Text("Stale")
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.orange.opacity(0.18), in: Capsule())
              .foregroundStyle(.orange)
          }

          if account.updatedAt != .distantPast {
            Text(relativeAge(account.updatedAt, relativeTo: store.now))
              .font(.caption)
              .foregroundStyle(.secondary)
              .help(account.updatedAt.formatted(date: .abbreviated, time: .shortened))
          }
        }

        HStack(spacing: 6) {
          if let subtitle = accountSubtitle(account) {
            Text(subtitle)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          provenancePills(account)
        }
      }

      Divider()
        .opacity(isDark ? 0.55 : 0.45)

      VStack(alignment: .leading, spacing: 9) {
        ForEach(account.limits, id: \.id) { window in
          VStack(alignment: .leading, spacing: 5) {
            HStack {
              Text(window.label)
                .font(.subheadline)
                .lineLimit(1)
              Spacer()
              Text(window.usedPercent.formatted(.number.precision(.fractionLength(0...1))) + "% used")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            }
            usageProgressBar(percent: window.usedPercent, isStale: account.isStale)
            if let reset = window.resetsAt {
              Text(resetDescription(reset, relativeTo: store.now))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    .padding(13)
    .background(
      cardShape.fill(
        LinearGradient(
          colors: isDark
            ? [
              Color.white.opacity(account.isStale ? 0.045 : 0.085),
              Color.white.opacity(account.isStale ? 0.025 : 0.038),
            ]
            : [
              Color(nsColor: .controlBackgroundColor).opacity(account.isStale ? 0.70 : 0.96),
              Color(nsColor: .controlBackgroundColor).opacity(account.isStale ? 0.58 : 0.84),
            ],
          startPoint: .top,
          endPoint: .bottom
        )
      )
    )
    .overlay(
      cardShape.strokeBorder(
        LinearGradient(
          colors: isDark
            ? [Color.white.opacity(account.isStale ? 0.10 : 0.19), Color.white.opacity(0.05)]
            : [Color.white.opacity(0.85), Color.black.opacity(0.11)],
          startPoint: .top,
          endPoint: .bottom
        ),
        lineWidth: 1
      )
    )
    .shadow(
      color: .black.opacity(isDark ? 0.30 : 0.055),
      radius: 1.5,
      x: 0,
      y: 1
    )
    .shadow(
      color: .black.opacity(isDark ? 0.22 : 0.08),
      radius: 6,
      x: 0,
      y: 3
    )
    .opacity(account.isStale ? 0.80 : 1.0)
  }

  private func usageProgressBar(percent: Double, isStale: Bool) -> some View {
    let clamped = min(100, max(0, percent.isFinite ? percent : 0))
    let tint = barTint(percent: clamped, isStale: isStale)
    let isDark = colorScheme == .dark

    return GeometryReader { geo in
      let fillWidth = clamped <= 0 ? 0 : max(6, geo.size.width * CGFloat(clamped / 100.0))
      ZStack(alignment: .leading) {
        Capsule()
          .fill(.primary.opacity(isDark ? 0.12 : 0.09))
          .overlay(
            Capsule()
              .strokeBorder(.primary.opacity(isDark ? 0.09 : 0.07), lineWidth: 0.5)
          )

        if fillWidth > 0 {
          Capsule()
            .fill(
              LinearGradient(
                colors: [tint.opacity(0.88), tint],
                startPoint: .leading,
                endPoint: .trailing
              )
            )
            .overlay(
              Capsule()
                .strokeBorder(Color.white.opacity(isDark ? 0.18 : 0.28), lineWidth: 0.5)
            )
            .frame(width: min(geo.size.width, fillWidth))
        }
      }
    }
    .frame(height: 6.5)
  }

  private func noticeCard(_ notice: AggregatedNotice) -> some View {
    let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
    return HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .font(.caption)
        .padding(.top, 2)
      VStack(alignment: .leading, spacing: 2) {
        HStack {
          Text(notice.title)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
          Spacer()
          Text(notice.hostLabels.joined(separator: " · "))
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        Text(notice.message)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(11)
    .background(Color.orange.opacity(0.08), in: shape)
    .overlay(shape.strokeBorder(Color.orange.opacity(0.22), lineWidth: 0.75))
  }

  private func provenancePills(_ account: AggregatedAccount) -> some View {
    let tags = account.hostLabels + account.sourceLabels
    return HStack(spacing: 4) {
      ForEach(tags, id: \.self) { tag in
        Text(tag)
          .font(.system(size: 10, weight: .medium))
          .padding(.horizontal, 5)
          .padding(.vertical, 1.5)
          .background(.primary.opacity(0.06), in: Capsule())
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
  }

  private func accountSubtitle(_ account: AggregatedAccount) -> String? {
    if let email = account.email {
      return store.showFullEmails ? email : maskEmail(email)
    }
    return account.displayName
  }

  private func maskEmail(_ email: String) -> String {
    let parts = email.split(separator: "@", maxSplits: 1)
    guard parts.count == 2 else { return email }
    let local = String(parts[0])
    let domain = String(parts[1])
    if local.count <= 2 {
      return "\(local)@\(domain)"
    }
    let prefix = local.prefix(2)
    let suffix = local.count >= 5 ? String(local.suffix(1)) : ""
    return "\(prefix)…\(suffix)@\(domain)"
  }

  private func barTint(percent: Double, isStale: Bool) -> Color {
    if isStale { return .secondary }
    let isDark = colorScheme == .dark
    switch UsageBand(usedPercent: percent) {
    case .low:
      return isDark
        ? Color(red: 0.19, green: 0.82, blue: 0.35)
        : Color(red: 0.12, green: 0.68, blue: 0.27)
    case .moderate:
      return isDark
        ? Color(red: 1.0, green: 0.84, blue: 0.04)
        : Color(red: 0.85, green: 0.61, blue: 0.0)
    case .high:
      return isDark
        ? Color(red: 1.0, green: 0.62, blue: 0.04)
        : Color(red: 0.94, green: 0.47, blue: 0.0)
    case .critical:
      return isDark
        ? Color(red: 1.0, green: 0.27, blue: 0.23)
        : Color(red: 0.90, green: 0.20, blue: 0.16)
    }
  }

  private func relativeAge(_ date: Date, relativeTo now: Date) -> String {
    let elapsed = Int(now.timeIntervalSince(date))
    if elapsed < 45 { return "Just now" }
    if elapsed < 3600 { return "\(elapsed / 60)m ago" }
    if elapsed < 86400 { return "\(elapsed / 3600)h ago" }
    return "\(elapsed / 86400)d ago"
  }

  private func resetDescription(_ reset: Date, relativeTo now: Date) -> String {
    let remaining = Int(reset.timeIntervalSince(now))
    let formattedDate = reset.formatted(.dateTime.weekday(.abbreviated).day().month().hour().minute())
    if remaining <= 0 {
      return "Resets soon · \(formattedDate)"
    }
    let days = remaining / 86400
    let hours = (remaining % 86400) / 3600
    let mins = (remaining % 3600) / 60
    let countdown: String
    if days > 0 {
      countdown = "in \(days)d \(hours)h"
    } else if hours > 0 {
      countdown = "in \(hours)h \(mins)m"
    } else {
      countdown = "in \(max(1, mins))m"
    }
    return "Resets \(countdown) (\(formattedDate))"
  }

  // MARK: - Footer

  private var footerBar: some View {
    HStack(spacing: 8) {
      Button {
        page = (page == .settings) ? .usage : .settings
      } label: {
        Text("v\(store.appVersion) · Local time")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Open Settings & About")

      Spacer()

      Button("Quit") {
        NSApp.terminate(nil)
      }
      .buttonStyle(.plain)
      .font(.caption)
      .foregroundStyle(.secondary)
      .keyboardShortcut("q", modifiers: .command)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
  }
}

// MARK: - Settings & About View

private struct SettingsAboutView: View {
  @ObservedObject var store: FeedStore
  let onPairLocal: () -> Void
  let onPairRemote: () -> Void
  let onBack: () -> Void

  @State private var copiedEmail = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Text("Settings & About")
            .font(.headline)
          Spacer()
          Button("Done") { onBack() }
            .buttonStyle(.borderless)
        }

        // Version & Updates Card
        VStack(alignment: .leading, spacing: 10) {
          HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Version & Updates")
                .font(.subheadline.weight(.semibold))
              Text("Installed: v\(store.appVersion)")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            versionStatusPill
          }

          if let msg = store.updateStatusMessage {
            Text(msg)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }

          HStack(spacing: 8) {
            Button {
              Task { await store.checkForUpdates(userInitiated: true) }
            } label: {
              HStack(spacing: 5) {
                if store.isCheckingUpdates {
                  ProgressView().controlSize(.mini)
                }
                Text(store.isCheckingUpdates ? "Checking…" : "Check for Updates")
              }
            }
            .controlSize(.small)
            .disabled(store.isCheckingUpdates || store.isInstallingUpdate)

            if let update = store.availableUpdate {
              Button(store.isInstallingUpdate ? "Updating…" : "Update to \(update.tagName)") {
                store.installAvailableUpdate()
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(store.isInstallingUpdate)
            }
          }
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))

        // Preferences Card
        VStack(alignment: .leading, spacing: 8) {
          Text("Preferences")
            .font(.subheadline.weight(.semibold))

          Toggle("Show full account emails", isOn: $store.showFullEmails)
            .font(.caption)
          Toggle(
            "Launch UsageBar at login",
            isOn: Binding(
              get: { store.launchAtLogin },
              set: { store.setLaunchAtLogin($0) }
            )
          )
          .font(.caption)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))

        // Hosts Card
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Connected Machines")
              .font(.subheadline.weight(.semibold))
            Spacer()
            Button("Sync Linked") {
              store.syncLinkedPeers()
            }
            .controlSize(.mini)
          }

          ForEach(store.activeSnapshots, id: \.host) { snap in
            HStack(spacing: 6) {
              Circle()
                .fill(snap.state.isLive ? Color.green : .orange)
                .frame(width: 7, height: 7)
              Text(snap.label)
                .font(.caption.weight(.medium))
              Text("· \(snap.state.shortLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
              if snap.host.isRemote {
                Button("Remove") {
                  store.forgetHost(snap.host)
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .foregroundStyle(.red)
              }
            }
          }

          HStack(spacing: 8) {
            Button("Pair Local Mac…") { onPairLocal() }
              .controlSize(.small)
            Button("Add Remote Host…") { onPairRemote() }
              .controlSize(.small)
          }
          .padding(.top, 2)
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))

        // About Card
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("About UsageBar")
              .font(.subheadline.weight(.semibold))
            Spacer()
            Text("MIT License")
              .font(.caption2.weight(.medium))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(.primary.opacity(0.07), in: Capsule())
              .foregroundStyle(.secondary)
          }

          Text(
            "UsageBar is an open-source macOS menu-bar app released under the MIT License. Contributions, issues, and feedback are always welcome."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)

          Divider()

          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
              Image(systemName: "envelope")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)
              Link("rishabh@mail.subdomain.wtf", destination: URL(string: "mailto:rishabh@mail.subdomain.wtf")!)
                .font(.caption)
              Spacer()
              Button(copiedEmail ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("rishabh@mail.subdomain.wtf", forType: .string)
                copiedEmail = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                  copiedEmail = false
                }
              }
              .buttonStyle(.borderless)
              .font(.caption2)
              .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
              Image(systemName: "at")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)
              Link("X: @ri_ish_abh (x.com/ri_ish_abh)", destination: URL(string: "https://x.com/ri_ish_abh")!)
                .font(.caption)
            }

            HStack(spacing: 6) {
              Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)
              Link("GitHub: 07rjain/usagebar", destination: URL(string: "https://github.com/07rjain/usagebar")!)
                .font(.caption)
            }
          }
        }
        .padding(12)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
      }
      .padding(14)
    }
    .frame(maxHeight: .infinity)
  }

  @ViewBuilder
  private var versionStatusPill: some View {
    if let update = store.availableUpdate {
      Text("\(update.tagName) available")
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.green.opacity(0.16), in: Capsule())
        .foregroundStyle(.green)
    } else if store.latestCheckedVersion != nil {
      Text("Latest")
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.green.opacity(0.14), in: Capsule())
        .foregroundStyle(.green)
    } else {
      Text("Not checked")
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(.primary.opacity(0.07), in: Capsule())
        .foregroundStyle(.secondary)
    }
  }
}

// MARK: - Inline Pairing Sheet

private struct PairHostView: View {
  @ObservedObject var store: FeedStore
  @Binding var isRemote: Bool
  let onDone: () -> Void

  @State private var remoteURL = ""
  @State private var hostLabel = ""
  @State private var credential = ""
  @State private var allowPeerAutoPair = true
  @State private var errorMessage: String?
  @State private var isSubmitting = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Pair Host")
          .font(.headline)
        Spacer()
        Button("Cancel") { onDone() }
          .buttonStyle(.borderless)
      }

      Picker("Host", selection: $isRemote) {
        Text("Mac (Local)").tag(false)
        Text("Remote (HTTPS)").tag(true)
      }
      .pickerStyle(.segmented)

      if isRemote {
        VStack(alignment: .leading, spacing: 4) {
          Text("Remote HTTPS Origin")
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack(spacing: 6) {
            TextField("https://your-host.example.com", text: $remoteURL)
              .textFieldStyle(.roundedBorder)
            Button {
              if let clip = NSPasteboard.general.string(forType: .string) {
                remoteURL = clip.trimmingCharacters(in: .whitespacesAndNewlines)
              }
            } label: {
              Image(systemName: "doc.on.clipboard")
            }
            .help("Paste URL from clipboard")
          }
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Label (optional)")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField("Ubuntu", text: $hostLabel)
            .textFieldStyle(.roundedBorder)
        }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text("One-time Pairing Token or Pairing Link")
          .font(.caption)
          .foregroundStyle(.secondary)
        HStack(spacing: 6) {
          SecureField("Paste token or pairing URL (⌘V)", text: $credential)
            .textFieldStyle(.roundedBorder)
          Button("Paste") {
            if let clip = NSPasteboard.general.string(forType: .string) {
              let cleaned = clip.trimmingCharacters(in: .whitespacesAndNewlines)
              credential = cleaned
              if isRemote && remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let (_, extractedOrigin) = parsePairingInput(cleaned)
                if let extractedOrigin {
                  remoteURL = extractedOrigin
                }
              }
            }
          }
          .controlSize(.small)
          .help("Paste pairing code from clipboard")
        }
      }

      Toggle(isOn: $allowPeerAutoPair) {
        VStack(alignment: .leading, spacing: 1) {
          Text("Auto-pair linked machines")
            .font(.caption.weight(.medium))
          Text(
            allowPeerAutoPair
              ? "Discovers all machines linked to this host and mints read-only Secure Enclave sessions for each."
              : "Strictly read-only (orchestration:read) on this host only."
          )
          .font(.caption2)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      .toggleStyle(.checkbox)

      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        Spacer()
        Button(isSubmitting ? "Pairing…" : "Save & Connect") {
          submit()
        }
        .buttonStyle(.borderedProminent)
        .disabled(isSubmitting || credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }

      Spacer()
    }
    .padding(14)
  }

  private func submit() {
    errorMessage = nil
    isSubmitting = true
    let (extractedToken, extractedOrigin) = parsePairingInput(credential)
    let urlToUse = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? extractedOrigin
      : remoteURL

    Task {
      do {
        try await store.pairHost(
          isRemote: isRemote,
          credential: extractedToken,
          remoteURLString: isRemote ? urlToUse : nil,
          customLabel: isRemote ? hostLabel : nil,
          allowPeerAutoPair: allowPeerAutoPair
        )
        await MainActor.run {
          isSubmitting = false
          onDone()
        }
      } catch {
        await MainActor.run {
          isSubmitting = false
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func parsePairingInput(_ input: String) -> (token: String, origin: String?) {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host
    else {
      return (trimmed, nil)
    }
    var originComps = URLComponents()
    originComps.scheme = scheme
    originComps.host = host
    originComps.port = url.port
    let origin = originComps.string

    if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      if let qToken = comps.queryItems?.first(where: { $0.name == "token" || $0.name == "credential" })?.value,
        !qToken.isEmpty
      {
        return (qToken, origin)
      }
      if let fragment = comps.fragment {
        var fragComps = URLComponents()
        fragComps.query = fragment
        if let fToken = fragComps.queryItems?.first(where: { $0.name == "token" || $0.name == "credential" })?.value,
          !fToken.isEmpty
        {
          return (fToken, origin)
        }
      }
    }
    return (trimmed, origin)
  }
}
