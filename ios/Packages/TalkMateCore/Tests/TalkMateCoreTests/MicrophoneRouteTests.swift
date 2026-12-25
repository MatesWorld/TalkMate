import Testing
@testable import TalkMateCore

@Suite struct MicrophoneRouteTests {
    @Test func builtInPlanKeepsA2DPStereoAndExcludesBluetoothHFP() {
        let plan = MicrophoneRoute.plan(allowBluetooth: false)
        #expect(plan.mode == .measurement)
        #expect(!plan.allowBluetoothHFP)
        #expect(!plan.bluetoothHighQualityRecording)
        #expect(plan.allowBluetoothA2DP)
        #expect(plan.mixWithOthers)
        #expect(plan.defaultToSpeaker)
        #expect(plan.fallbackWithoutHighQuality == nil)
    }

    @Test func builtInPickInputAlwaysChoosesBuiltInMicOverBluetooth() {
        let airPods = MicrophoneInput(id: "bt-1", name: "AirPods Pro", kind: .bluetoothHFP)
        let airPodsLE = MicrophoneInput(id: "bt-le", name: "AirPods Pro LE", kind: .bluetoothLE)
        let wired = MicrophoneInput(id: "wired-1", name: "Headset Microphone", kind: .headsetMic)
        let builtIn = MicrophoneInput(id: "builtin-1", name: "iPhone Microphone", kind: .builtInMic)

        #expect(MicrophoneRoute.pickInput(from: [airPods, airPodsLE, wired, builtIn], allowBluetooth: false) == builtIn)
        #expect(MicrophoneRoute.pickInput(from: [airPods, airPodsLE], allowBluetooth: false) == nil)
    }

    @Test func headsetPlanRequestsHighQualityBluetoothWithMeasurementFallback() {
        let plan = MicrophoneRoute.plan(allowBluetooth: true, highQualityAvailable: true)
        #expect(plan.mode == .standard)
        #expect(plan.allowBluetoothHFP)
        #expect(plan.bluetoothHighQualityRecording)
        #expect(plan.allowBluetoothA2DP)
        #expect(plan.mixWithOthers)
        #expect(plan.defaultToSpeaker)

        let fallback = plan.fallbackWithoutHighQuality
        #expect(fallback == MicrophoneRoute.plan(allowBluetooth: true, highQualityAvailable: false))
        #expect(fallback?.mode == .measurement)
        #expect(fallback?.allowBluetoothHFP == true)
        #expect(fallback?.bluetoothHighQualityRecording == false)
        #expect(fallback?.allowBluetoothA2DP == true)
        #expect(fallback?.mixWithOthers == true)
        #expect(fallback?.defaultToSpeaker == true)
        #expect(fallback?.fallbackWithoutHighQuality == nil)
    }

    @Test func headsetPickInputHonorsPriorityOrder() {
        let builtIn = MicrophoneInput(id: "builtin", name: "iPhone Microphone", kind: .builtInMic)
        let ble = MicrophoneInput(id: "ble", name: "Bluetooth LE Mic", kind: .bluetoothLE)
        let hfp = MicrophoneInput(id: "hfp", name: "AirPods Pro", kind: .bluetoothHFP)
        let car = MicrophoneInput(id: "car", name: "CarPlay", kind: .carAudio)
        let usb = MicrophoneInput(id: "usb", name: "USB-C Mic", kind: .usbAudio)
        let headset = MicrophoneInput(id: "wired", name: "Wired Headset", kind: .headsetMic)
        let other = MicrophoneInput(id: "other", name: "Unknown", kind: .other)

        #expect(MicrophoneRoute.pickInput(from: [other, builtIn, ble, hfp, car, usb, headset], allowBluetooth: true) == headset)
        #expect(MicrophoneRoute.pickInput(from: [other, builtIn, ble, hfp, car, usb], allowBluetooth: true) == usb)
        #expect(MicrophoneRoute.pickInput(from: [other, builtIn, ble, hfp, car], allowBluetooth: true) == car)
        #expect(MicrophoneRoute.pickInput(from: [other, builtIn, ble, hfp], allowBluetooth: true) == hfp)
        #expect(MicrophoneRoute.pickInput(from: [other, builtIn, ble], allowBluetooth: true) == ble)
        #expect(MicrophoneRoute.pickInput(from: [other, builtIn], allowBluetooth: true) == builtIn)
        #expect(MicrophoneRoute.pickInput(from: [other], allowBluetooth: true) == nil)
    }

    @Test func interruptedAudioRestoreCoversAllStateCombinations() {
        #expect(InterruptedAudioRestore.restore(wasPlayingAtStart: false, isOtherAudioPlayingNow: false) == nil)
        #expect(InterruptedAudioRestore.restore(wasPlayingAtStart: false, isOtherAudioPlayingNow: true) == nil)
        #expect(InterruptedAudioRestore.restore(wasPlayingAtStart: true, isOtherAudioPlayingNow: true) == .mixAndDeactivate)
        #expect(InterruptedAudioRestore.restore(wasPlayingAtStart: true, isOtherAudioPlayingNow: false) == .activateAndDeactivate)
    }
}
