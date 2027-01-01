import AVFAudio
import UIKit
import WebKit

/// The keyboard's microphone. iOS gives a keyboard no microphone of its own, so a hidden web page
/// records through WebKit, under TalkMate's microphone permission, and hands the audio over as it
/// arrives. The page loads without the microphone: iOS shows its microphone indicator only from
/// `start` to `stop`. The approach is Hex's (github.com/anomalyco/hex).
@MainActor
final class KeyboardMicrophone: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Event {
        /// The microphone is on, at this sample rate, with iOS's name for it, such as "iPhone Microphone".
        case started(sampleRate: Double, device: String)
        /// Queued audio still belongs to the recording, but only new buffers confirm a restart.
        case samples(Data, current: Bool)
        /// iOS kept the microphone, such as for a phone call, or ended the page that records.
        case interrupted
        /// The microphone did not start. `denied` when TalkMate may not use it.
        case failed(denied: Bool)
    }

    var onEvent: ((Event) -> Void)?
    var onStopped: (() -> Void)?
    private let webView: WKWebView
    private var appearance = 0
    private var loaded = false
    private var loading = false
    private(set) var isTornDown = false
    private struct PendingStart {
        let preferredName: String?
        let builtInFallback: Bool
    }
    /// A start asked for before the page finished loading.
    private var pendingStart: PendingStart?

    /// `host` is the keyboard's view. WebKit only records for a page that is in a window, so the
    /// page sits there, too small and faint to see.
    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakMessageHandler(self), name: "talkmate")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
        host.addSubview(webView)
        // WebKit offers the microphone only to a page from a secure address.
        loading = true
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard.talkmate.local/"))
    }

    /// Switches the microphone on, matching `preferredName` first (resolved from `AVAudioSession`),
    /// then falling back to the device's own microphone when `builtInFallback` is true.
    func start(preferredName: String?, builtInFallback: Bool) {
        guard !isTornDown else { return }
        KeyboardDictationLog.write("microphone: start asked, page \(loaded ? "loaded" : "loading"), in window \(webView.window != nil)")
        guard loaded else {
            pendingStart = PendingStart(preferredName: preferredName, builtInFallback: builtInFallback)
            if !loading {
                loading = true
                webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard.talkmate.local/"))
            }
            return
        }
        let label = preferredName
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        webView.evaluateJavaScript("void start(\(label), \(builtInFallback))") { _, error in
            if let error { KeyboardDictationLog.write("microphone: start not run: \(error.localizedDescription)") }
        }
    }

    /// Switches the microphone off. Audio already handed over is all there is.
    func stop() {
        pendingStart = nil
        guard loaded, !isTornDown else {
            onStopped?()
            return
        }
        webView.evaluateJavaScript("void stop()") { [weak self] _, error in
            if let error {
                KeyboardDictationLog.write("microphone: stop not run: \(error.localizedDescription)")
                Task { @MainActor in self?.onStopped?() }
            }
        }
    }

    /// WebKit can run while the keyboard process is suspended. Bound capture there too,
    /// and never request a new microphone while the keyboard is off screen.
    func setHiddenDeadline(_ deadline: Date?) {
        guard loaded, !isTornDown else { return }
        let milliseconds = (deadline?.timeIntervalSince1970 ?? 0) * 1000
        appearance += 1
        webView.evaluateJavaScript("void (hiddenUntil = \(milliseconds), appearance = \(appearance))")
    }

    /// Moves the page into `host`, the view of the keyboard now on screen.
    func attach(to host: UIView) {
        guard !isTornDown else { return }
        if webView.superview !== host { host.addSubview(webView) }
    }

    /// Removes the page from its host keyboard view when the keyboard disappears so WebKit never
    /// retains dismissed `KeyboardViewController` instances.
    func detach() {
        pendingStart = nil
        webView.removeFromSuperview()
    }

    /// Dismantles the `WKWebView` cleanly on a memory warning or after process termination.
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        pendingStart = nil
        loaded = false
        loading = false
        onEvent = nil
        onStopped = nil
        webView.evaluateJavaScript("void stop()")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "talkmate")
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isTornDown else { return }
        loaded = true
        loading = false
        KeyboardDictationLog.write("microphone: page loaded")
        if let pending = pendingStart {
            pendingStart = nil
            start(preferredName: pending.preferredName, builtInFallback: pending.builtInFallback)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        KeyboardDictationLog.write("microphone: page did not load: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        KeyboardDictationLog.write("microphone: page did not start loading: \(error.localizedDescription)")
    }

    /// The page is TalkMate's own, so it gets the microphone without WebKit's prompt.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    /// iOS ended the page's process, such as under memory pressure. Leave it unloaded rather than
    /// reloading immediately while idle or low on memory; the next active dictation reloads it.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false
        loading = false
        pendingStart = nil
        KeyboardDictationLog.write("microphone: iOS ended the page")
        onStopped?()
        onEvent?(.interrupted)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "started":
            KeyboardDictationLog.write("microphone: \(body["device"] as? String ?? "") of [\(body["listed"] as? String ?? "")]")
            onEvent?(.started(sampleRate: body["rate"] as? Double ?? 48_000, device: body["device"] as? String ?? ""))
        case "step":
            KeyboardDictationLog.write("microphone: step \(body["name"] as? String ?? "")")
        case "pcm":
            guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else { return }
            onEvent?(.samples(data, current: body["appearance"] as? Int == appearance))
        case "stopped":
            onStopped?()
        case "interrupted":
            KeyboardDictationLog.write("microphone: interrupted")
            onEvent?(.interrupted)
        case "failed":
            KeyboardDictationLog.write("microphone: failed \(body["name"] as? String ?? "") \(body["message"] as? String ?? "")")
            onEvent?(.failed(denied: body["name"] as? String == "NotAllowedError"))
        default: break
        }
    }

    /// Each `start` gets a number. A later `start` or `stop` changes it, so anything an earlier
    /// start still has in progress lets go of what it opened instead of going on.
    private static let page = """
    <!doctype html><meta charset="utf-8"><script>
    let ctx, stream, source, node, healing, run = 0, hiddenUntil = 0, appearance = 0, listed = "";
    const post = (message) => webkit.messageHandlers.talkmate.postMessage(message);
    const drop = (s, c) => {
      if (s) s.getTracks().forEach((t) => t.stop());
      if (c) c.close().catch(() => {});
    };
    function release() {
      hiddenUntil = 0;
      clearInterval(healing);
      try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
      drop(stream, ctx);
      ctx = stream = source = node = null;
    }
    const normalize = (value) => (value || "").trim().toLowerCase();
    const own = (d) => /iphone|ipad|built-in/i.test(d.label || "");
    // Matches the resolved AVAudioSession port name first (case-insensitive trimmed exact match),
    // falling back to the built-in label pattern when `builtInFallback` is true. Names are
    // readable only once the page has had the microphone.
    async function chosenMicrophone(preferredName, builtInFallback) {
      const inputs = (await navigator.mediaDevices.enumerateDevices()).filter((d) => d.kind === "audioinput" && d.label);
      listed = inputs.map((d) => d.label).join(", ");
      const target = normalize(preferredName);
      const found = (target && inputs.find((d) => normalize(d.label) === target))
        || (builtInFallback && inputs.find(own));
      return found ? found.deviceId : null;
    }
    async function start(preferredName, builtInFallback) {
      const mine = ++run;
      release();
      // Speech recognition wants the voice as the microphone hears it.
      const audio = { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false };
      let s = null, c = null;
      try {
        // The microphone `id`, or the page's own choice without one. A microphone that cannot be
        // had must not stop the dictation, so the page's own choice records then too.
        const open = async (id) => {
          if (id) {
            try { return await navigator.mediaDevices.getUserMedia({ audio: { ...audio, deviceId: { exact: id } } }); }
            catch (error) { listed += " (refused: " + ((error && error.name) || "") + ")"; }
          }
          return navigator.mediaDevices.getUserMedia({ audio });
        };
        const target = normalize(preferredName);
        const choosing = !!target || builtInFallback;
        let id = choosing ? await chosenMicrophone(preferredName, builtInFallback) : null;
        if (mine !== run) return;
        post({ type: "step", name: "listed [" + listed + "]" });
        s = await open(id);
        if (mine !== run) return drop(s);
        post({ type: "step", name: "opened" });
        // The page's first recording learns the names only now, and opens again if it got another microphone.
        const openedTrack = s.getAudioTracks()[0];
        const openedLabel = (openedTrack && openedTrack.label) || "";
        const alreadyMatches = target
          ? normalize(openedLabel) === target
          : (builtInFallback && /iphone|ipad|built-in/i.test(openedLabel));
        if (choosing && !id && !alreadyMatches) {
          id = await chosenMicrophone(preferredName, builtInFallback);
          if (mine !== run) return drop(s);
          if (id && openedTrack && openedTrack.getSettings().deviceId !== id) {
            drop(s);
            s = await open(id);
            if (mine !== run) return drop(s);
          }
        }
        const finalId = id || (s.getAudioTracks()[0] && s.getAudioTracks()[0].getSettings().deviceId) || null;
        c = new AudioContext();
        // Held from here, so a stop while the context starts lets both go.
        stream = s;
        ctx = c;
        post({ type: "step", name: "context " + c.state });
        await c.resume();
        if (mine !== run) return;
        post({ type: "step", name: "resumed " + c.state });
        const interrupted = (why) => { if (mine === run) { run++; release(); post({ type: "step", name: "interrupted by " + why }); post({ type: "interrupted" }); } };
        // Another sound, such as a notification's, takes the iPhone's audio for a moment: WebKit
        // then pauses the audio and mutes the microphone, may close it, and may leave either so
        // once the sound is over. So every 250 ms the page asks for the audio back, and opens the
        // microphone again when it closed or stayed muted 3 s, trying again after 1, 2, 4, then
        // every 8 s. The same recording carries on. A call or an alarm outlasts the 15 s it waits.
        const constraints = { audio: finalId ? { ...audio, deviceId: { ideal: finalId } } : audio };
        let said = "running", since = 0, mutedAt = 0, reopening = false, nextReopen = 0, backoff = 1000;
        const heal = async () => {
          if (mine !== run) return;
          if (hiddenUntil) {
            if (Date.now() >= hiddenUntil) interrupted("keyboard hidden");
            return;
          }
          const track = stream.getAudioTracks()[0];
          const ended = !track || track.readyState === "ended";
          const muted = !ended && track.muted;
          const state = c.state + (ended ? ", microphone closed" : muted ? ", microphone muted" : "");
          if (state !== said) post({ type: "step", name: "audio " + state });
          said = state;
          mutedAt = muted ? mutedAt || Date.now() : 0;
          if (state === "running") { since = 0; return; }
          since = since || Date.now();
          if (Date.now() - since >= 15000) return interrupted(state);
          if (c.state !== "running") { c.resume().catch(() => {}); return; }
          if (!ended && Date.now() - mutedAt < 3000) return;
          if (reopening || Date.now() < nextReopen) return;
          reopening = true;
          try {
            const next = await navigator.mediaDevices.getUserMedia(constraints);
            if (mine !== run) return drop(next);
            const old = stream;
            try { source.disconnect(); } catch (e) {}
            stream = next;
            source = c.createMediaStreamSource(next);
            source.connect(node);
            mutedAt = 0;
            if (!next.getAudioTracks()[0].muted) backoff = 1000;
            drop(old);
            post({ type: "step", name: "microphone opened again" });
          } catch (error) {
            post({ type: "step", name: "microphone not opened again: " + ((error && error.name) || "") });
          } finally {
            reopening = false;
            nextReopen = Date.now() + backoff;
            backoff = Math.min(8000, backoff * 2);
          }
        };
        source = c.createMediaStreamSource(s);
        node = c.createScriptProcessor(2048, 1, 1);
        node.onaudioprocess = (event) => {
          if (mine !== run) return;
          // A muted track can still deliver buffers of zeros. They are not proof of a live mic.
          const track = stream.getAudioTracks()[0];
          if (!track || track.muted || track.readyState === "ended") return;
          if (hiddenUntil && Date.now() >= hiddenUntil) return interrupted("keyboard hidden");
          const input = event.inputBuffer.getChannelData(0);
          const pcm = new Int16Array(input.length);
          for (let i = 0; i < input.length; i++) {
            const sample = Math.max(-1, Math.min(1, input[i]));
            pcm[i] = sample < 0 ? sample * 0x8000 : sample * 0x7fff;
          }
          post({ type: "pcm", appearance, data: btoa(String.fromCharCode.apply(null, new Uint8Array(pcm.buffer))) });
        };
        source.connect(node);
        node.connect(c.destination);
        healing = setInterval(heal, 250);
        post({ type: "started", rate: c.sampleRate, device: s.getAudioTracks()[0].label, listed });
      } catch (error) {
        drop(s, c);
        if (mine !== run) return;
        release();
        post({ type: "failed", name: (error && error.name) || "", message: (error && error.message) || "" });
      }
    }
    async function stop() {
      const mine = ++run;
      const c = ctx;
      clearInterval(healing);
      try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
      if (stream) stream.getTracks().forEach((t) => t.stop());
      ctx = stream = source = node = null;
      if (c) { try { await c.close(); } catch (e) {} }
      if (mine === run) post({ type: "stopped" });
    }
    </script>
    """
}

/// Turns the microphone's 16-bit audio, at whatever rate it records, into the 16 kHz samples
/// speech recognition takes. One per recording: it carries the filter's state from chunk to chunk.
final class SpeechResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output: AVAudioFormat

    init?(sampleRate: Double) {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input
        self.output = output
        self.converter = converter
    }

    func convert(_ data: Data) -> [Float] {
        let frames = AVAudioFrameCount(data.count / 2)
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames) else { return [] }
        source.frameLength = frames
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let target = source.int16ChannelData?[0] else { return }
            memcpy(target, base, Int(frames) * 2)
        }
        let capacity = AVAudioFrameCount(Double(frames) * output.sampleRate / input.sampleRate) + 64
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        // The converter asks for input until the output is full; this chunk is all there is for now.
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = source
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            guard let chunk = pending else { status.pointee = .noDataNow; return nil }
            pending = nil
            status.pointee = .haveData
            return chunk
        }
        guard error == nil, let samples = result.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: samples, count: Int(result.frameLength)))
    }
}
