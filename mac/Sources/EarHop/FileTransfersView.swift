import SwiftUI

struct FileTransfersView: View {
    @ObservedObject var queue: FileQueue
    let compact: Bool
    @State private var expanded = false
    @State private var confirmClear = false

    var body: some View {
        let active = queue.rows.filter { $0.state.canCancel || $0.state == .receiving }
        let history = queue.rows.reversed().filter { !$0.state.canCancel && $0.state != .receiving }
        let needsAttention = history.filter { !$0.incoming && $0.state == .failed }
        let completed = history.filter(\.inHistory)
        let visibleHistory = compact && !expanded ? Array(completed.prefix(3)) : completed
        VStack(alignment: .leading, spacing: 10) {
            SGroup("In Progress") { transferRows(active, empty: "No active transfers.") }
            if !needsAttention.isEmpty {
                SGroup("Needs Attention") { transferRows(needsAttention) }
            }
            SGroup("History", headerButton: completed.isEmpty ? nil : Button("Clear History") { confirmClear = true }) {
                transferRows(visibleHistory, empty: "No completed transfers.")
                if compact && completed.count > 3 {
                    Button(expanded ? "Show Fewer" : "Show All \(completed.count)") { expanded.toggle() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
        .alert("Clear transfer history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) {
                queue.clearHistory()
                expanded = false
            }
        } message: {
            Text("This removes all entries under History on this Mac. Your files, active transfers and transfers that need attention will stay.")
        }
    }

    @ViewBuilder private func transferRows(_ files: [FileDelivery], empty: String? = nil) -> some View {
        if files.isEmpty, let empty { Text(empty).font(.callout).foregroundStyle(.secondary) }
        ForEach(files) { row($0) }
    }

    private func row(_ file: FileDelivery) -> some View {
        let peer = DeviceName.pretty(file.peer)
        let size = file.size < 0 ? "Source unavailable" : ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                if let url = file.location, file.state == .received || file.state == .sent {
                    TransferIcon(url: url)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .help(file.name)
                    HStack(spacing: 4) {
                        Text(file.state.rawValue)
                            .foregroundStyle(file.state == .failed ? Color.orange : Color.secondary)
                        Text("· \(file.incoming ? "From" : "To") \(peer) · \(size)")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
                Spacer(minLength: 0)
                if !file.incoming, file.state.canCancel {
                    Button("Cancel") { queue.cancel(file.id) }
                        .accessibilityLabel("Cancel \(file.name) to \(peer)")
                        .help("Stop sending this file. A file already saved on the other device stays there.")
                } else if !file.incoming, file.state == .failed {
                    if queue.canRetry(file.id) {
                        Button("Retry") { queue.retry(file.id) }
                            .accessibilityLabel("Resend \(file.name) to \(peer)")
                    }
                    Button("Discard") { queue.discard(file.id) }
                        .accessibilityLabel("Discard failed transfer of \(file.name)")
                        .help("Remove this transfer and its staged copy. Your original file stays where it is.")
                } else if file.state == .received || file.state == .sent, let url = file.location {
                    Button("Open") { Notifier.openFile(url) }
                        .accessibilityLabel("Open \(file.name)")
                        .contextMenu { Button("Show in Finder") { Notifier.openFile(url, reveal: true) } }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if let url = file.location, file.state == .received || file.state == .sent { Notifier.openFile(url) }
            }
            if file.state.showsProgress, let fraction = file.fraction {
                HStack(spacing: 8) {
                    ProgressView(value: fraction)
                        .accessibilityLabel("\(file.state.rawValue) \(file.name)")
                    Text("\(Int(fraction * 100))%")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .controlSize(.small)
    }
}

private struct TransferIcon: View {
    let url: URL
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage:image).resizable().scaledToFill() }
            else { Image(systemName:"doc").foregroundStyle(.secondary) }
        }.frame(width:42,height:42).clipShape(RoundedRectangle(cornerRadius:8))
        .accessibilityHidden(true)
        .task(id:url) {
            image = await Task.detached(priority:.utility) { transferPreview(url) }.value
        }
    }
}
