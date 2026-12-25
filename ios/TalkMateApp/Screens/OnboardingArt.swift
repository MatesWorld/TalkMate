import Network
import SwiftUI
import TalkMateCore

/// Bars rising and falling like a voice.
struct Waveform: View {
    var bars = 11
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<bars, id: \.self) { index in
                    let voice = abs(sin(time * 3 + Double(index) * 0.7) * cos(time * 1.7 + Double(index) * 0.31))
                    Capsule().frame(width: 3, height: 22 * (0.3 + 0.7 * voice))
                }
            }
            .frame(height: 22)
        }
    }
}

/// TalkMate's cleanup at work: speech arrives word by word, then what TalkMate writes appears under
/// it. All through setup, spoken words are italic serif and written words are sans. Each example
/// is real cleanup output.
struct CleanupDemo: View {
    static let examples: [(spoken: String, written: String)] = [
        ("um, let’s meet at three, actually four", "Let’s meet at 4."),
        ("things I need from the store eggs milk and bread", "Things I need from the store:\n- Eggs\n- Milk\n- Bread"),
        ("the total comes to a hundred and twenty four dollars fifty", "The total comes to $124.50."),
    ]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0
    @State private var words = 0
    @State private var cleaned = false

    var body: some View {
        let example = Self.examples[index]
        let all = example.spoken.split(separator: " ").map(String.init)
        let heard = all.prefix(words).joined(separator: " ")
        let rest = all.dropFirst(words).joined(separator: " ")
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .leading) {
                Waveform().opacity(cleaned ? 0 : 1)
                Icon(.sparkle, size: 24).opacity(cleaned ? 1 : 0)
            }
            .foregroundStyle(TalkMateBrand.accentDark)
            .frame(height: 24)
            VStack(alignment: .leading, spacing: 8) {
                // The heard words hold their place, so the line doesn't rewrap as they arrive.
                Text("\(Text(heard)) \(Text(rest).foregroundStyle(.clear))")
                    .font(.serifItalic(.title3))
                    .strikethrough(cleaned)
                    .foregroundStyle(SetupInk.secondary)
                if cleaned {
                    Text(example.written)
                        .font(.sans(.title3, .semibold))
                        .foregroundStyle(Palette.onInk)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(20)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.black.opacity(0.34))
        }
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.1)))
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
        .task { await play() }
    }

    private func play() async {
        guard !reduceMotion else { words = .max; cleaned = true; return }
        while !Task.isCancelled {
            for position in Self.examples.indices {
                index = position
                words = 0
                cleaned = false
                for count in 1...Self.examples[position].spoken.split(separator: " ").count {
                    words = count
                    try? await Task.sleep(for: .milliseconds(210))
                }
                try? await Task.sleep(for: .milliseconds(500))
                withAnimation(.easeInOut(duration: 0.35)) { cleaned = true }
                try? await Task.sleep(for: .seconds(2.6))
            }
        }
    }
}

/// The microphone, plainly a picture: nothing here is on until the person allows it.
struct MicrophoneArt: View {
    var body: some View {
        ZStack {
            ForEach(1...3, id: \.self) { ring in
                Circle()
                    .strokeBorder(TalkMateBrand.accentDark.opacity(0.32 / Double(ring)), lineWidth: 1)
                    .frame(width: 84 + CGFloat(ring) * 58, height: 84 + CGFloat(ring) * 58)
            }
            Circle().fill(TalkMateBrand.accentDark.opacity(0.12)).frame(width: 112, height: 112)
            Icon(.mic, filled: true, size: 50, fixed: true).foregroundStyle(TalkMateBrand.accentDark)
        }
        .accessibilityHidden(true)
    }
}

/// A small picture of the keyboard with the globe key's menu open and TalkMate picked, the globe
/// circled in the same corner as the real one below. iOS keeps the real keyboard out of reach, so
/// nothing can be drawn on the key itself.
struct GlobeDemo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chosen = true

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 5) {
                ForEach([10, 9, 7, 3], id: \.self) { keys in
                    HStack(spacing: 3) {
                        ForEach(0..<keys, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(.white.opacity(0.16)).frame(height: 21)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(width: 236, height: 158)
            .setupCard(radius: 18)
            VStack(alignment: .leading, spacing: 0) {
                row("Keyboard Settings…")
                row("English (US)")
                row("TalkMate", chosen: chosen)
            }
            .padding(4)
            .frame(width: 148)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: UIColor(hex: 0x2A2A2A))))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.14)))
            .padding(.leading, 8)
            .padding(.bottom, 42)
            Image(systemName: "globe")
                .font(.subheadline)
                .foregroundStyle(Palette.text)
                .frame(width: 32, height: 32)
                .overlay(Circle().strokeBorder(TalkMateBrand.accentDark, lineWidth: 2))
                .padding(.leading, 8)
                .padding(.bottom, 6)
        }
        .accessibilityHidden(true)
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(chosen ? 2.4 : 0.9))
                withAnimation(.easeInOut(duration: 0.3)) { chosen.toggle() }
            }
        }
    }

    private func row(_ title: String, chosen: Bool = false) -> some View {
        Text(title)
            .font(.caption.weight(chosen ? .semibold : .regular))
            .foregroundStyle(chosen ? TalkMateBrand.onAccentDark : Palette.secondary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(chosen ? TalkMateBrand.accentDark : .clear))
    }
}

/// Whether there's no network at all, the nearest thing to Airplane Mode an app can see: iOS doesn't
/// report it, so Airplane Mode with Wi-Fi turned back on reads as online.
enum NetworkWatch {
    static func offline() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield($0.status != .satisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "setup.network"))
        }
    }
}

/// The kind of app a sentence belongs in, drawn around the field the words land in.
enum PracticePlace {
    case messages, notes, mail, offline
}

struct PracticeCard<Field: View>: View {
    let place: PracticePlace
    @ViewBuilder let field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            chrome
            // Always in this one spot, whatever the place: moving it would lose the keyboard.
            field
                .padding(.horizontal, place == .messages ? 14 : 0)
                .padding(.vertical, place == .messages ? 8 : 0)
                .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(.white.opacity(place == .messages ? 0.18 : 0)))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .setupCard()
    }

    @ViewBuilder private var chrome: some View {
        switch place {
        case .messages:
            VStack(alignment: .leading, spacing: 12) {
                VStack(spacing: 3) {
                    Text("S")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(TalkMateBrand.onAccentDark)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(TalkMateBrand.accentDark))
                    Text("Sam").font(.caption).foregroundStyle(SetupInk.secondary)
                }
                .frame(maxWidth: .infinity)
                Text("What time works?")
                    .font(.body)
                    .foregroundStyle(Palette.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.14)))
            }
            .accessibilityHidden(true)
        case .notes:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text("Notes")
                    Spacer()
                    Image(systemName: "square.and.arrow.up").padding(.trailing, 10)
                    Image(systemName: "ellipsis.circle")
                }
                .font(.callout)
                .foregroundStyle(SetupInk.quiet)
                Text(Date.now.formatted(.dateTime.day().month(.wide).year().hour().minute()))
                    .font(.caption)
                    .foregroundStyle(SetupInk.quiet)
                    .frame(maxWidth: .infinity)
                Text("Groceries").font(.title3.weight(.bold)).foregroundStyle(Palette.text)
            }
            .accessibilityHidden(true)
        case .mail:
            VStack(alignment: .leading, spacing: 8) {
                mailRow("To:", "Sarah")
                Divider()
                mailRow("Subject:", "The numbers")
                Divider()
            }
            .accessibilityHidden(true)
        case .offline:
            EmptyView()
        }
    }

    private func mailRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(SetupInk.quiet)
            Text(value).foregroundStyle(Palette.text)
        }
        .font(.subheadline)
    }
}

/// How far the reveal of a practice dictation has played: what was said, the words cleanup removes
/// struck, those words gone and the added ones in, then the clean text.
enum RevealStage: Comparable {
    case said, struck, gone, done
}

/// What the person said, word for word, with cleanup working on it: the words it removes are struck
/// and drop out, and the ones it adds come in, written as TalkMate writes.
struct SaidText: View {
    let reveal: CleanupReveal
    let stage: RevealStage

    var body: some View {
        FlowLayout(spacing: 5) {
            ForEach(Array(reveal.changes.enumerated()), id: \.offset) { _, change in
                switch change.kind {
                case .keep:
                    Text(change.text).font(.serifItalic(.body)).foregroundStyle(SetupInk.secondary)
                case .drop:
                    if stage < .gone {
                        Text(change.text).font(.serifItalic(.body))
                            .strikethrough(stage == .struck)
                            .foregroundStyle(stage == .struck ? SetupInk.removed : SetupInk.secondary)
                            .transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                case .add:
                    if stage >= .gone {
                        Text(change.text).font(.body.weight(.medium)).foregroundStyle(SetupInk.added)
                            .transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                }
            }
        }
    }
}

/// The words cleanup removed, resting under the clean text. They fall in as cleanup takes them out,
/// unless Reduce Motion is on.
struct RemovedPile: View {
    /// The most removed phrases the pile shows, in one row so it never squeezes the text above it.
    static let most = 4
    /// The beat between one phrase falling and the next.
    static let stagger = 0.12
    /// How fallen phrases rest, as lift and tilt, so they read as a pile.
    private static let rests: [(lift: CGFloat, tilt: Double)] = [(2, -7), (5, 9), (0, 12), (4, -11)]

    let phrases: [String]
    let falls: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(phrases.prefix(Self.most).enumerated()), id: \.offset) { index, phrase in
                Fallen(phrase: phrase, rest: Self.rests[index % Self.rests.count], delay: Double(index) * Self.stagger, falls: falls)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Removed: \(phrases.joined(separator: ", "))")
    }

    private struct Fallen: View {
        let phrase: String
        let rest: (lift: CGFloat, tilt: Double)
        let delay: Double
        @State private var landed: Bool

        init(phrase: String, rest: (lift: CGFloat, tilt: Double), delay: Double, falls: Bool) {
            self.phrase = phrase
            self.rest = rest
            self.delay = delay
            _landed = State(initialValue: !falls)
        }

        var body: some View {
            Text(phrase)
                .font(.serifItalic(.footnote))
                .strikethrough()
                .lineLimit(1)
                .foregroundStyle(SetupInk.removed)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(SetupInk.removed.opacity(0.12)))
                .rotationEffect(.degrees(landed ? rest.tilt : rest.tilt - 30))
                .offset(y: landed ? 0 : -70)
                .opacity(landed ? 1 : 0)
                .padding(.bottom, rest.lift)
                .onAppear {
                    // A little bounce as each lands.
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.6).delay(delay)) { landed = true }
                }
        }
    }
}

extension View {
    /// Setup's card: glass over the backdrop.
    func setupCard(radius: CGFloat = 20) -> some View {
        glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
