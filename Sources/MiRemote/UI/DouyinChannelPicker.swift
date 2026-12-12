import AppKit
import SwiftUI

/// A fresh request clears candidates before publishing its loading state. This
/// prevents OK from opening an old channel's room while a new tab is loading.
struct DouyinChannelPickerState {
    var channel: DouyinChannelBrowser.Channel = .recommended
    var rooms: [DouyinChannelBrowser.Room] = []
    // A nil row puts the remote's focus on the active tab.
    var focusedRow: Int?
    var isLoading = false
    var opening: String?
    var error: String?
    var notice: String?
    var emptyMessage: String?

    var isOpening: Bool { opening != nil }

    var selectedRoom: DouyinChannelBrowser.Room? {
        guard let focusedRow, rooms.indices.contains(focusedRow) else { return nil }
        return rooms[focusedRow]
    }

    mutating func beginLoading(_ channel: DouyinChannelBrowser.Channel) {
        self.channel = channel
        rooms = []
        focusedRow = nil
        isLoading = true
        opening = nil
        error = nil
        notice = nil
        emptyMessage = nil
    }

    mutating func receive(_ listing: DouyinChannelBrowser.Listing) {
        guard listing.channel == channel else { return }
        rooms = listing.rooms
        isLoading = false
        error = nil
        notice = listing.notice
        emptyMessage = listing.emptyMessage
    }

    mutating func fail(_ message: String) {
        isLoading = false
        opening = nil
        error = message
    }

    mutating func beginOpening(_ message: String) {
        isLoading = false
        opening = message
        error = nil
    }

    func adjacentChannel(_ key: RemoteKey) -> DouyinChannelBrowser.Channel {
        let channels = DouyinChannelBrowser.Channel.allCases
        guard let index = channels.firstIndex(of: channel) else { return .recommended }
        let target = min(max(index + (key == .left ? -1 : 1), 0), channels.count - 1)
        return channels[target]
    }

    mutating func move(_ key: RemoteKey) {
        guard !isLoading, !isOpening, !rooms.isEmpty else { return }
        switch key {
        case .up:
            if let focusedRow { self.focusedRow = focusedRow > 0 ? focusedRow - 1 : nil }
        case .down:
            focusedRow = min((focusedRow ?? -1) + 1, rooms.count - 1)
        default: break
        }
    }

    static func selfCheck() -> Bool {
        var state = Self()
        let rooms = ["1", "2"].map { DouyinChannelBrowser.Room(id: $0, title: $0, channel: .following) }
        state.beginLoading(.following)
        state.receive(.init(channel: .following, rooms: rooms, emptyMessage: nil))
        guard state.focusedRow == nil else { return false }
        state.move(.down)
        guard state.selectedRoom?.id == "1" else { return false }
        state.move(.down)
        guard state.selectedRoom?.id == "2" else { return false }
        state.move(.up)
        state.move(.up)
        guard state.focusedRow == nil else { return false }
        state.move(.down)
        state.beginLoading(state.adjacentChannel(.left))
        state.receive(.init(channel: .following, rooms: rooms, emptyMessage: nil))
        guard state.channel == .recommended, state.focusedRow == nil, state.rooms.isEmpty, state.isLoading else { return false }
        state.beginOpening("正在打开推荐页")
        return state.isOpening && !state.isLoading && state.selectedRoom == nil
    }
}

/// Same top-tab and vertical-row vocabulary as CodexSessionsView. The containing
/// NSPanel owns focus and remote input; buttons also permit ordinary mouse use.
struct DouyinChannelPicker: View {
    let state: DouyinChannelPickerState
    let onChannel: (DouyinChannelBrowser.Channel) -> Void
    let onRoom: (Int) -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var listHeight: CGFloat {
        min(360, max(150, (NSScreen.main?.visibleFrame.height ?? 800) - 300))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "play.rectangle")
                Text("抖音直播").font(.headline)
                Spacer()
                if let progress = state.opening ?? (state.isLoading ? "读取中…" : nil) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                        .font(.callout).foregroundStyle(.secondary)
                } else if let row = state.focusedRow {
                    Text("\(row + 1) / \(state.rooms.count)")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("关闭直播列表")
                    .accessibilityLabel("关闭直播列表")
            }
            HStack(spacing: 8) {
                ForEach(DouyinChannelBrowser.Channel.allCases, id: \.self) { channel in
                    tab(channel)
                }
            }
            .padding(.horizontal, 4).padding(.vertical, 5)
            if state.rooms.isEmpty {
                emptyState.frame(maxWidth: .infinity).frame(height: listHeight)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(state.rooms.enumerated()), id: \.element.id) { index, room in
                                Button { onRoom(index) } label: { row(room, selected: index == state.focusedRow) }
                                    .buttonStyle(.plain).disabled(state.isOpening)
                                    .id(room.id)
                            }
                        }
                        .padding(.horizontal, 4).padding(.vertical, 5)
                    }
                    .frame(height: listHeight)
                    .onAppear { scroll(proxy) }
                    .onChange(of: state.focusedRow) { _, _ in scroll(proxy) }
                }
            }
            if let notice = state.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if let error = state.error, !state.rooms.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(state.focusedRow == nil
                 ? (state.rooms.isEmpty ? "←→ 选频道 · OK 打开抖音页面" : "←→ 选频道 · OK 打开抖音页面 · ↓ 选直播间")
                 : "↑↓ 选直播间 · 首行按 ↑ 回频道 · OK 进房")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(Spacing.sheetPadding)
        .frame(width: min(742, (NSScreen.main?.visibleFrame.width ?? 782) - 40))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.overlay))
        .overlay(RoundedRectangle(cornerRadius: Radius.overlay)
            .stroke(Color(nsColor: .separatorColor), lineWidth: 1))
        .shadow(radius: 24, y: 8)
    }

    private func tab(_ channel: DouyinChannelBrowser.Channel) -> some View {
        let selected = channel == state.channel
        let focused = selected && state.focusedRow == nil
        return Button { onChannel(channel) } label: {
            HStack(spacing: 7) {
                Image(systemName: channel == .following ? "heart" : channel == .live ? "dot.radiowaves.left.and.right" : "sparkles")
                Text(channel.rawValue).fontWeight(selected ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .center)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: Radius.small))
            .overlay(RoundedRectangle(cornerRadius: Radius.small)
                .stroke(focused ? Color.accentColor : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .disabled(state.isOpening)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "打开抖音\(channel.rawValue)页" : "切换到\(channel.rawValue)频道")
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: state.error == nil ? "play.rectangle" : "exclamationmark.bubble")
                .font(.system(size: 30)).foregroundStyle(.secondary)
            Text(state.isLoading ? "正在读取\(state.channel.rawValue)直播…"
                 : state.error == nil ? "暂无可打开的直播间" : "无法读取直播间")
                .font(.body)
            if let message = state.error ?? state.emptyMessage, !state.isLoading {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
            }
            if state.error != nil, !state.isOpening {
                Button("刷新列表", action: onRetry).buttonStyle(.bordered)
            }
        }
    }

    private func row(_ room: DouyinChannelBrowser.Room, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.body).foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(room.title).font(.body.weight(selected ? .semibold : .regular)).lineLimit(2)
                if let subtitle = room.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Radius.small))
        .overlay(RoundedRectangle(cornerRadius: Radius.small)
            .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let room = state.selectedRoom ?? state.rooms.first else { return }
        withAnimation(Motion.select) { proxy.scrollTo(room.id, anchor: state.focusedRow == nil ? .top : .center) }
    }
}
