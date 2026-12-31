import AVFoundation
import MediaPlayer
import SwiftUI

@MainActor @Observable
final class Speech: NSObject, AVSpeechSynthesizerDelegate {
    private let engine = AVSpeechSynthesizer()
    private let audio = AVAudioSession.sharedInstance()
    private var current: AVSpeechUtterance?
    private var phrase = 0
    private var part = NSRange(location: 0, length: 0)
    private var retune: Task<Void, Never>?
    private var policy = PlaybackPolicy()
    private var timer: Task<Void, Never>?
    private var handlers: [(MPRemoteCommand, Any)] = []
    private(set) var title = ""
    private var ownership = UUID()
    private var observers: [NSObjectProtocol] = []
    private var interrupted = false
    private var advancing = false
    private(set) var paused = false
    private(set) var queue: Narration?
    var playing: Bool { queue != nil }
    var run = PlaybackRun()
    var next: () -> Void = {}
    var failed: (String) -> Void = { _ in }
    var highlight: (NSRange) -> Void = { _ in }
    var allowed: () -> Bool = { true }
    var settings =
        (try? JSONDecoder().decode(
            Prosody.self, from: AppWords.preferences.data(forKey: "speech.settings") ?? Data()))
        ?? Prosody()
    {
        didSet {
            AppWords.preferences.set(try? JSONEncoder().encode(settings), forKey: "speech.settings")
            guard settings != oldValue, playing, !advancing else { return }
            retune?.cancel()
            let owner = ownership
            silence()
            phrase = 0
            retune = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.ownership == owner, self.playing, self.current == nil else { return }
                self.play()
            }
        }
    }

    override init() {
        super.init()
        engine.delegate = self
        engine.usesApplicationAudioSession = true
    }

    private func observeAudio() {
        guard observers.isEmpty else { return }
        let owner = ownership
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: audio, queue: .main
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, self.ownership == owner, self.playing else { return }
                self.handleInterruption(type, options: raw)
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: audio, queue: .main
        ) { [weak self] note in
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            else { return }
            Task { @MainActor in
                guard let self, self.ownership == owner else { return }
                self.pause(true)
            }
        })
    }

    func sleepAfter(_ minutes: Int) {
        timer?.cancel()
        policy.setSleep(minutes: minutes)
        if minutes > 0 {
            let id = ownership
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
                if self?.ownership == id { self?.stop() }
            }
        }
    }

    private func command(_ command: MPRemoteCommand, perform: @escaping (Speech) -> Void) {
        let id = ownership
        let token = command.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing, self.ownership == id else { return }
                perform(self)
            }
            return .success
        }
        handlers.append((command, token))
    }

    private func mediaControls() {
        let center = MPRemoteCommandCenter.shared()
        if handlers.isEmpty {
            command(center.playCommand) { $0.pause(false) }
            command(center.pauseCommand) { $0.pause(true) }
            command(center.togglePlayPauseCommand) { $0.toggle() }
            command(center.stopCommand) { $0.stop() }
            command(center.previousTrackCommand) { $0.jump(-1) }
            command(center.nextTrackCommand) { $0.jump(1) }
        }
        guard let queue else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPNowPlayingInfoPropertyPlaybackProgress: Double(queue.index) / Double(queue.ranges.count),
            MPMediaItemPropertyAlbumTitle: "\(queue.index + 1) / \(queue.ranges.count)",
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : settings.rate,
        ]
    }

    func speak(_ narration: Narration?, title: String) {
        guard let narration else {
            stop()
            failed(Failure.invalid.localizedDescription)
            return
        }
        observeAudio()
        self.title = title
        advancing = false
        phrase = 0
        queue = narration
        play()
    }

    private func play() {
        guard let queue, policy.mayContinue(), allowed() else {
            stop()
            return
        }
        guard !advancing, !paused, !interrupted else { return }
        do {
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            let parts = settings.phrases(queue.sentence)
            guard parts.indices.contains(phrase) else { throw Failure.invalid }
            part = parts[phrase]
            let piece = (queue.sentence as NSString).substring(with: part)
            let line = AVSpeechUtterance(string: piece)
            let adjusted = settings.adjusted(queue.sentence)
            if !adjusted.voice.isEmpty { line.voice = AVSpeechSynthesisVoice(identifier: adjusted.voice) }
            line.rate = min(
                AVSpeechUtteranceMaximumSpeechRate,
                AVSpeechUtteranceDefaultSpeechRate * Float(adjusted.rate))
            line.pitchMultiplier = Float(adjusted.pitch)
            line.postUtteranceDelay = phrase + 1 < parts.count ? settings.innerPause(after: piece) : adjusted.gap
            current = line
            mediaControls()
            engine.speak(line)
        } catch {
            stop()
            failed(error.localizedDescription)
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            guard current === utterance, let queue else { return }
            highlight(NSRange(location: queue.range.location + part.location, length: part.length))
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            guard current === utterance, let index = queue?.index else { return }
            current = nil
            guard policy.mayContinue(), allowed() else {
                stop()
                return
            }
            if let queue, phrase + 1 < settings.phrases(queue.sentence).count {
                phrase += 1
                play()
                return
            }
            phrase = 0
            if queue?.seek(index + 1) == true {
                play()
            } else {
                advancing = true
                next()
            }
        }
    }

    private func silence() {
        current = nil
        engine.stopSpeaking(at: .immediate)
    }

    func seek(_ target: Int) {
        guard !advancing, queue?.seek(target) == true else { return }
        retune?.cancel()
        silence()
        phrase = 0
        if paused, let queue {
            highlight(queue.range)
            mediaControls()
        } else {
            play()
        }
    }

    func jump(_ step: Int) {
        if let index = queue?.paragraph(step) { seek(index) }
    }

    func stop() {
        run.cancel()
        ownership = UUID()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        next = {}
        timer?.cancel()
        retune?.cancel()
        phrase = 0
        policy = PlaybackPolicy()
        interrupted = false
        paused = false
        guard playing else { return }
        queue = nil
        silence()
        highlight(NSRange(location: 0, length: 0))
        highlight = { _ in }
        for (command, token) in handlers { command.removeTarget(token) }
        handlers.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? audio.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func toggle() { pause(!paused) }

    private func pause(_ value: Bool) {
        if value { policy.interrupted(wasPlaying: false) }
        guard playing, paused != value, value || !interrupted else { return }
        paused = value
        if value {
            if current != nil && !engine.pauseSpeaking(at: .immediate) { silence() }
            mediaControls()
        } else if !allowed() || !policy.mayContinue() {
            stop()
        } else if current != nil && engine.continueSpeaking() {
            mediaControls()
        } else {
            silence()
            play()
        }
    }

    private func handleInterruption(_ type: UInt, options: UInt) {
        if type == AVAudioSession.InterruptionType.began.rawValue {
            guard !interrupted else { return }
            let resume = !paused
            interrupted = true
            pause(true)
            policy.interrupted(wasPlaying: resume)
        } else if type == AVAudioSession.InterruptionType.ended.rawValue, interrupted {
            interrupted = false
            if policy.resume(allowed: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)) {
                pause(false)
            }
        }
    }
}

struct SpeechBar: View {
    @Bindable var speech: Speech
    var minimize: (() -> Void)? = nil
    var cover: UIImage? = nil
    @State private var expanded = false
    @State private var compact = false
    @State private var voices = [AVSpeechSynthesisVoice]()
    @State private var y = 0.0
    @State private var dockRight = true
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { bounds in
            if let queue = speech.queue {
                let width = min(compact ? 98 : 320, max(1, bounds.size.width - 12))
                let left = width / 2 + 6
                let right = max(left, bounds.size.width - left)
                VStack(spacing: 5) {
                    if !compact {
                        Text(speech.title).font(.caption).lineLimit(1)
                    }
                    HStack(spacing: 13) {
                    Button {
                        compact.toggle()
                    } label: {
                        if compact {
                            ZStack {
                                if let cover {
                                    Image(uiImage: cover).resizable().scaledToFill()
                                        .frame(width: 36, height: 36).clipShape(Circle())
                                } else {
                                    Image(systemName: "book.circle.fill").font(.title)
                                }
                                Circle().trim(from: 0, to: CGFloat(queue.index + 1) / CGFloat(queue.ranges.count))
                                    .stroke(Color.gold, lineWidth: 3).rotationEffect(.degrees(-90))
                            }.frame(width: 42, height: 42)
                        } else {
                            Image(systemName: "chevron.down")
                        }
                    }.accessibilityLabel(tr("朗读"))
                    if !compact {
                        Button {
                            speech.jump(-1)
                        } label: {
                            Image(systemName: "backward.end.fill")
                        }
                        .accessibilityLabel(tr("上一段")).disabled(queue.paragraph(-1) == nil)
                    }
                    Button {
                        speech.toggle()
                    } label: {
                        Image(systemName: speech.paused ? "play.fill" : "pause.fill")
                    }.accessibilityLabel(speech.paused ? tr("继续") : tr("暂停"))
                    if !compact {
                        Button {
                            speech.jump(1)
                        } label: {
                            Image(systemName: "forward.end.fill")
                        }
                        .accessibilityLabel(tr("下一段")).disabled(queue.paragraph(1) == nil)
                        if let minimize {
                            Button(action: minimize) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                                .accessibilityLabel(tr("收起到书库"))
                        }
                        Button { expanded = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel(tr("朗读设置"))
                        Button(tr("停止")) { speech.stop() }
                    }
                    }.font(.subheadline).lineLimit(1).minimumScaleFactor(0.7)
                }
                    .padding(.horizontal, 10)
                    .frame(width: width, height: compact ? 56 : 68)
                    .background(Color.panel, in: Capsule())
                    .overlay(Capsule().stroke(Color.gold.opacity(0.32)))
                    .shadow(radius: 5)
                    .position(
                        x: min(right, max(left, (dockRight ? right : left) + drag.width)),
                        y: min(max(38, bounds.size.height - 40 + y + drag.height), bounds.size.height - 38)
                    )
                    .simultaneousGesture(
                        DragGesture(coordinateSpace: .named("speechArea")).updating($drag) { value, state, _ in
                            state = value.translation
                        }.onEnded { value in
                            dockRight = value.location.x >= bounds.size.width / 2
                            y = min(0, max(78 - bounds.size.height, y + value.translation.height))
                        }
                    )
                    .sheet(isPresented: $expanded) {
                        NavigationStack {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    if let current = speech.queue, current.ranges.count > 1 {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack {
                                                Text(tr("句子位置"))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                Spacer()
                                                Text("\(current.index + 1) / \(current.ranges.count)")
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            Slider(
                                                value: Binding(
                                                    get: { Double(current.index) },
                                                    set: { speech.seek(Int($0)) }
                                                ),
                                                in: 0...Double(current.ranges.count - 1),
                                                step: 1
                                            )
                                            .tint(Color.gold)
                                            .accessibilityLabel(tr("句子位置"))
                                        }
                                        .padding(14)
                                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                                    }

                                    VStack(alignment: .leading, spacing: 12) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(tr("语气")).font(.caption).foregroundStyle(.secondary)
                                            HarmonyChoiceBar(
                                                items: Prosody.Style.allCases.map { ($0, $0.name) },
                                                selection: Binding(
                                                    get: { speech.settings.style ?? .plain },
                                                    set: { speech.settings.style = $0 }
                                                )
                                            )
                                        }
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(tr("语速")).font(.caption).foregroundStyle(.secondary)
                                            HarmonyChoiceBar(
                                                items: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].map { rate in
                                                    (rate, rate.formatted(.number.locale(AppWords.locale)) + "×")
                                                },
                                                selection: $speech.settings.rate,
                                                scrollable: true
                                            )
                                        }
                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack {
                                                Text(tr("音调")).font(.caption).foregroundStyle(.secondary)
                                                Spacer()
                                                Text(speech.settings.pitch.formatted(.number.precision(.fractionLength(2))))
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            HarmonyChoiceBar(
                                                items: [(0.9, tr("低")), (1.0, tr("标准")), (1.1, tr("高"))],
                                                selection: $speech.settings.pitch
                                            )
                                            Slider(value: $speech.settings.pitch, in: 0.5...2)
                                                .tint(Color.gold)
                                        }
                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack {
                                                Text(tr("句间停顿")).font(.caption).foregroundStyle(.secondary)
                                                Spacer()
                                                Text(speech.settings.gap.formatted(.number.precision(.fractionLength(2))))
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            Slider(value: $speech.settings.gap, in: 0...1.2)
                                                .tint(Color.gold)
                                        }
                                        Divider().opacity(0.45)
                                        Toggle(tr("自动语气"), isOn: $speech.settings.automatic)
                                            .tint(Color.gold)
                                        if speech.settings.automatic {
                                            VStack(alignment: .leading, spacing: 6) {
                                                HStack {
                                                    Text(tr("强调")).font(.caption).foregroundStyle(.secondary)
                                                    Spacer()
                                                    Text(speech.settings.emphasis.formatted(.number.precision(.fractionLength(2))))
                                                        .font(.caption.monospacedDigit())
                                                        .foregroundStyle(.secondary)
                                                }
                                                Slider(value: $speech.settings.emphasis, in: 0...1)
                                                    .tint(Color.gold)
                                            }
                                        }
                                    }
                                    .padding(14)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))

                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text(tr("音色"))
                                                .font(.subheadline)
                                            Spacer()
                                            Picker(tr("音色"), selection: $speech.settings.voice) {
                                                Text(tr("系统")).tag("")
                                                ForEach(voices, id: \.identifier) { voice in
                                                    Text(voice.name + " · " + voice.language).tag(voice.identifier)
                                                }
                                            }
                                            .pickerStyle(.menu)
                                            .tint(Color.gold)
                                        }
                                        .padding(12)
                                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                                        if voices.isEmpty {
                                            Button(tr("重试")) {
                                                voices = AVSpeechSynthesisVoice.speechVoices()
                                            }
                                            .buttonStyle(.bordered)
                                            .font(.caption)
                                        }
                                        Divider().opacity(0.45)
                                        Menu {
                                            ForEach([15, 30, 60], id: \.self) { minutes in
                                                Button(tr("# 分钟", minutes)) { speech.sleepAfter(minutes) }
                                            }
                                            Button(tr("取消定时")) { speech.sleepAfter(0) }
                                        } label: {
                                            HStack {
                                                Text(tr("定时"))
                                                    .font(.subheadline)
                                                    .foregroundStyle(Color(uiColor: .label))
                                                Spacer()
                                                Image(systemName: "chevron.up.chevron.down")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(12)
                                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                                        }
                                    }
                                    .padding(14)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                                }
                                .padding(16)
                            }
                            .background(Color.paper)
                            .navigationTitle(tr("朗读设置"))
                            .toolbar { Button(tr("完成")) { expanded = false } }
                            .onAppear { voices = AVSpeechSynthesisVoice.speechVoices() }
                        }
                    }
            }
        }.coordinateSpace(name: "speechArea")
    }
}

struct NarrationButton: View {
    let host: ReaderWeb
    let start: (Int?) -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Label(tr("朗读"), systemImage: "speaker.wave.2")
            .foregroundStyle(enabled ? Color.gold : .secondary)
            .contentShape(Rectangle())
            .gesture(LongPressGesture(minimumDuration: 0.45).exclusively(before: TapGesture())
                .onEnded { result in
                    switch result {
                    case .first:
                        Task {
                            if let offset = try? await host.visibleOffset() { start(offset) }
                        }
                    case .second:
                        start(nil)
                    }
                })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { start(nil) }
    }
}
