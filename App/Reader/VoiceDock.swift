import SwiftUI

@MainActor @Observable
final class VoiceDock {
    private(set) var parked: Reading?
    var showingReader = false
    var checking = false
    var message = ""

    func minimize(_ reader: Reading) -> Bool {
        guard reader.canMinimize else { return false }
        if parked !== reader { stop() }
        guard reader.minimize() else { return false }
        parked = reader
        showingReader = false
        message = ""
        return true
    }

    func stop() {
        let previous = parked
        parked = nil
        showingReader = false
        checking = false
        message = ""
        previous?.close()
    }

    func restore(_ account: Account) async {
        guard let reader = parked, !checking, !showingReader else { return }
        guard reader.account.id == account.id else {
            stop()
            return
        }
        checking = true
        defer {
            if parked === reader { checking = false }
        }
        do {
            try await reader.checkReturn()
            guard parked === reader else { return }
            showingReader = true
            message = ""
        } catch {
            guard parked === reader else { return }
            if reader.revoked || account.session.ticket == nil {
                stop()
            } else {
                message = error.localizedDescription
            }
        }
    }
}

struct DockedReader: ViewModifier {
    let account: Account
    let privateReading: Bool
    @State private var dock = VoiceDock()
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .environment(dock)
            .overlay(alignment: .bottom) {
                if let reader = dock.parked, !dock.showingReader, !reader.revoked, reader.speech.playing {
                    VStack {
                        if !dock.message.isEmpty { Text(dock.message).font(.caption) }
                        VoiceReturnBar(speech: reader.speech, open: {
                            Task { await dock.restore(account) }
                        }, stop: dock.stop)
                    }.padding(.horizontal).padding(.bottom, 84)
                }
            }
            .onChange(of: dock.parked?.speech.playing) {
                if !dock.showingReader, dock.parked?.speech.playing == false { dock.stop() }
            }
            .onChange(of: privateReading) { if privateReading { dock.stop() } }
            .onChange(of: phase) {
                guard let reader = dock.parked, !dock.showingReader else { return }
                let visible = phase == .active
                Task { await reader.visibility(visible) }
            }
            .fullScreenCover(isPresented: $dock.showingReader, onDismiss: {
                if dock.parked?.minimized == false { dock.stop() }
            }) {
                if let reader = dock.parked {
                    Reader(resuming: reader).environment(dock)
                }
            }
    }
}

struct VoiceReturnBar: View {
    let speech: Speech
    let open, stop: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            Button(action: open) {
                VStack(alignment: .leading) {
                    Text(tr("返回朗读正文")).font(.caption)
                    Text(speech.title).font(.headline).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: speech.toggle) {
                Image(systemName: speech.paused ? "play.fill" : "pause.fill")
            }.accessibilityLabel(speech.paused ? tr("继续") : tr("暂停"))
            Button(action: stop) { Image(systemName: "stop.fill") }.accessibilityLabel(tr("停止"))
        }.buttonStyle(.borderless).padding(14)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.gold.opacity(0.32)))
            .shadow(radius: 6)
    }
}
