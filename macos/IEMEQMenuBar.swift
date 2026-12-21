import AppKit
import AudioToolbox
import CoreAudio
import Foundation

struct AudioOutDevice {
    let id: AudioDeviceID
    let name: String
    let uid: String
}

struct HeadphoneContext {
    let targetDevice: AudioOutDevice?
    let fallbackDevice: AudioOutDevice?
    let headphonesConnected: Bool
    let isUnifiedBuiltIn: Bool
    let builtInDevice: AudioOutDevice?
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let iemEqPath = NSHomeDirectory() + "/.local/bin/iem-eq"
    private let stateFile = NSHomeDirectory() + "/.config/camilladsp/current_preset"
    private let proxyDeviceName = "AFUL Performer 5+2 EQ"
    private let blackHoleName = "BlackHole 2ch"
    private let headphonesName = "External Headphones"
    private let speakersName = "MacBook Pro Speakers"
    private let builtInOutputName = "Built-in Output"
    private let internalSpeakersSourceCode: UInt32 = 0x6973706B // 'ispk'

    private let autoEnableKey = "autoEnableOnHeadphonesPlug"
    private let eqManagedVolumeKey = "eqManagedHeadphoneVolume"
    private let pendingRestoreKey = "pendingHeadphoneVolumeRestore"
    private let lastSafeVolumeKey = "lastSafeHeadphoneVolume"
    private let tameAlertVolumeKey = "tameAlertVolumeWhenEQActive"
    private let didTameAlertVolumeKey = "didTameAlertVolume"
    private let savedAlertVolumeKey = "savedPreEQAlertVolume"
    private let safeCeilingKey = "iemSafeHardwareCeiling"
    private let ignoreJackSenseKey = "ignoreBuiltInJackDetection"
    private let lastSpeakerVolumeKey = "lastSpeakerVolume"
    private let lastSpeakerMutedKey = "lastSpeakerMuted"

    private let presets: [(key: String, title: String, subtitle: String)] = [
        ("harman", "Harman (Reference)", "Harman IE 2019 balanced target"),
        ("bass", "Bass Boost", "Harman + sub/mid-bass shelf"),
        ("warm", "Warm / Anti-Fatigue", "Tames 3–10 kHz brightness"),
        ("neutral", "Neutral (JM-1)", "Natural mids, gentler ear gain"),
        ("sub", "Stock + Sub-Bass", "Stock + 55 Hz shelf"),
        ("full", "Full / Instrumental", "Smooth vocals, richer body & instrumentals"),
        ("jpop", "J-Pop / Fast & Clear", "Clean mids & separation for dense tracks"),
    ]

    private let alertQueue = DispatchQueue(label: "com.aful.iem-eq.alertvol")
    private var headphonesWerePresent = false
    private var isUpdatingInternally = false
    private var eqActiveState = false
    private var monitoredBuiltInID: AudioDeviceID?

    private static let builtInDataSourceListener: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let delegate = Unmanaged<AppDelegate>.fromOpaque(clientData).takeUnretainedValue()
        DispatchQueue.main.async {
            delegate.handleBuiltInDataSourceChanged()
        }
        return noErr
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            autoEnableKey: true,
            eqManagedVolumeKey: false,
            pendingRestoreKey: false,
            lastSafeVolumeKey: Float(0.25),
            tameAlertVolumeKey: true,
            didTameAlertVolumeKey: false,
            savedAlertVolumeKey: 100,
            safeCeilingKey: false,
            ignoreJackSenseKey: false,
        ])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let ctx = resolveHeadphoneContext()
        headphonesWerePresent = ctx.headphonesConnected
        eqActiveState = UserDefaults.standard.bool(forKey: eqManagedVolumeKey)
        cacheSpeakerStateIfNeeded(ctx)

        installCoreAudioListeners()
        refreshBuiltInDataSourceListener(ctx.builtInDevice?.id)
        syncDSPWithCurrentOutput()
        updateStatusIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        restoreAlertVolumeIfNeeded(sync: true)
        restoreHeadphoneVolumeIfNeeded(unplugged: false)
        if let currentOut = currentDefaultOutputDevice(),
           currentOut.name == proxyDeviceName,
           let fallback = resolveHeadphoneContext().fallbackDevice ?? resolveHeadphoneContext().targetDevice {
            setDefaultOutputAndSystemDevice(fallback.id)
        }
        if isCamillaRunning() {
            stopCamillaSync()
        }
    }

    // MARK: - CoreAudio Helpers

    private func getStringProperty(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cfStr)
        if err == noErr, let s = cfStr?.takeRetainedValue() {
            return s as String
        }
        return nil
    }

    private func getUInt32Property(
        _ obj: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: UInt32 = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(obj, &addr) else { return nil }
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private func setUInt32Property(
        _ obj: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ value: UInt32,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: UInt32 = kAudioObjectPropertyElementMain
    ) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(obj, &addr),
              AudioObjectIsPropertySettable(obj, &addr, &settable) == noErr,
              settable.boolValue
        else { return false }
        var v = value
        return AudioObjectSetPropertyData(obj, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    private func hasOutputStreams(_ devID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, raw) == noErr else {
            return false
        }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private func listOutputDevices() -> [AudioOutDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard hasOutputStreams(id),
                  let name = getStringProperty(id, kAudioObjectPropertyName),
                  let uid = getStringProperty(id, kAudioDevicePropertyDeviceUID)
            else { return nil }
            return AudioOutDevice(id: id, name: name, uid: uid)
        }
    }

    private func outputDevice(named name: String, in devices: [AudioOutDevice]? = nil) -> AudioOutDevice? {
        (devices ?? listOutputDevices()).first { $0.name == name }
    }

    private func resolveHeadphoneContext() -> HeadphoneContext {
        let devices = listOutputDevices()
        let externalHP = outputDevice(named: headphonesName, in: devices)
        let macSpeakers = outputDevice(named: speakersName, in: devices)
        let builtIn = outputDevice(named: builtInOutputName, in: devices)

        if let hp = externalHP {
            return HeadphoneContext(
                targetDevice: hp,
                fallbackDevice: macSpeakers ?? hp,
                headphonesConnected: true,
                isUnifiedBuiltIn: false,
                builtInDevice: builtIn
            )
        }

        if let builtIn {
            let src = getUInt32Property(builtIn.id, kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput)
            let ignoreJack = UserDefaults.standard.bool(forKey: ignoreJackSenseKey)
            let jackActive = (src == nil) || (src != internalSpeakersSourceCode)
            return HeadphoneContext(
                targetDevice: builtIn,
                fallbackDevice: builtIn,
                headphonesConnected: jackActive || ignoreJack,
                isUnifiedBuiltIn: true,
                builtInDevice: builtIn
            )
        }

        let fallback = devices.first { $0.name != proxyDeviceName && $0.name != blackHoleName }
        return HeadphoneContext(
            targetDevice: nil,
            fallbackDevice: fallback,
            headphonesConnected: false,
            isUnifiedBuiltIn: false,
            builtInDevice: nil
        )
    }

    private func defaultDevice(for selector: AudioObjectPropertySelector) -> AudioOutDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown,
              let name = getStringProperty(devID, kAudioObjectPropertyName),
              let uid = getStringProperty(devID, kAudioDevicePropertyDeviceUID)
        else { return nil }
        return AudioOutDevice(id: devID, name: name, uid: uid)
    }

    private func currentDefaultOutputDevice() -> AudioOutDevice? {
        defaultDevice(for: kAudioHardwarePropertyDefaultOutputDevice)
    }

    private func currentDefaultSystemOutputDevice() -> AudioOutDevice? {
        defaultDevice(for: kAudioHardwarePropertyDefaultSystemOutputDevice)
    }

    private func setDefaultDevice(_ devID: AudioDeviceID, selector: AudioObjectPropertySelector) {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = devID
        AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &id
        )
    }

    private func setDefaultOutputAndSystemDevice(_ devID: AudioDeviceID) {
        setDefaultDevice(devID, selector: kAudioHardwarePropertyDefaultOutputDevice)
        setDefaultDevice(devID, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
    }

    private func getDeviceVolume(_ devID: AudioDeviceID) -> Float32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let err = AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &vol)
        return err == noErr ? vol : nil
    }

    private func setDeviceVolume(_ devID: AudioDeviceID, _ vol: Float32, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) {
        var v = max(Float32(0.0), min(Float32(1.0), vol))
        var setAny = false
        for ch: UInt32 in 0...2 {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: ch
            )
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(devID, &chAddr),
               AudioObjectIsPropertySettable(devID, &chAddr, &settable) == noErr,
               settable.boolValue {
                var cv = v
                if AudioObjectSetPropertyData(devID, &chAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &cv) == noErr {
                    setAny = true
                }
            }
        }
        if !setAny {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectSetPropertyData(devID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        }
    }

    private func getDeviceVolumeRangeDb(_ devID: AudioDeviceID) -> (min: Float32, max: Float32)? {
        for ch: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeRangeDecibels,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            guard AudioObjectHasProperty(devID, &addr) else { continue }
            var rng = AudioValueRange()
            var size = UInt32(MemoryLayout<AudioValueRange>.size)
            if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &rng) == noErr {
                return (Float32(rng.mMinimum), Float32(rng.mMaximum))
            }
        }
        return nil
    }

    private func getDeviceVolumeDb(_ devID: AudioDeviceID) -> Float32? {
        for ch: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            guard AudioObjectHasProperty(devID, &addr) else { continue }
            var db: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &db) == noErr {
                return db
            }
        }
        return nil
    }

    private func setDeviceVolumeDb(_ devID: AudioDeviceID, _ db: Float32) -> Bool {
        var setAny = false
        for ch: UInt32 in 0...2 {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(devID, &addr),
               AudioObjectIsPropertySettable(devID, &addr, &settable) == noErr,
               settable.boolValue {
                var val = db
                if AudioObjectSetPropertyData(devID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &val) == noErr {
                    setAny = true
                }
            }
        }
        return setAny
    }

    private func getDeviceMute(_ devID: AudioDeviceID) -> Bool {
        for ch: UInt32 in [0, 1] {
            if let v = getUInt32Property(devID, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, ch) {
                return v != 0
            }
        }
        return false
    }

    private func setDeviceMute(_ devID: AudioDeviceID, _ muted: Bool, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) {
        let val: UInt32 = muted ? 1 : 0
        for ch: UInt32 in 0...2 {
            _ = setUInt32Property(devID, kAudioDevicePropertyMute, val, scope, ch)
        }
    }

    private func ensureBlackHoleUnity() {
        guard let bhDev = outputDevice(named: blackHoleName) else { return }
        for scope in [kAudioDevicePropertyScopeOutput, kAudioDevicePropertyScopeInput] {
            setDeviceMute(bhDev.id, false, scope: scope)
            setDeviceVolume(bhDev.id, 1.0, scope: scope)
        }
    }

    private func installCoreAudioListeners() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            { _, _, _, clientData in
                guard let clientData else { return noErr }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(clientData).takeUnretainedValue()
                DispatchQueue.main.async {
                    delegate.handleDefaultOutputChanged()
                }
                return noErr
            },
            selfPtr
        )

        var defaultSysOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultSysOutAddr,
            { _, _, _, clientData in
                guard let clientData else { return noErr }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(clientData).takeUnretainedValue()
                DispatchQueue.main.async {
                    delegate.handleDefaultSystemOutputChanged()
                }
                return noErr
            },
            selfPtr
        )

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            { _, _, _, clientData in
                guard let clientData else { return noErr }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(clientData).takeUnretainedValue()
                DispatchQueue.main.async {
                    delegate.handleDeviceListChanged()
                }
                return noErr
            },
            selfPtr
        )
    }

    private func refreshBuiltInDataSourceListener(_ builtInID: AudioDeviceID?) {
        if monitoredBuiltInID == builtInID { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if let oldID = monitoredBuiltInID {
            AudioObjectRemovePropertyListener(oldID, &addr, Self.builtInDataSourceListener, selfPtr)
        }
        monitoredBuiltInID = builtInID
        if let newID = builtInID, AudioObjectHasProperty(newID, &addr) {
            AudioObjectAddPropertyListener(newID, &addr, Self.builtInDataSourceListener, selfPtr)
        }
    }

    // MARK: - Alert Volume Management

    private func runOsascript(_ script: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tameAlertVolumeIfNeeded() {
        guard UserDefaults.standard.bool(forKey: tameAlertVolumeKey) else { return }
        alertQueue.async {
            guard UserDefaults.standard.bool(forKey: self.tameAlertVolumeKey),
                  UserDefaults.standard.bool(forKey: self.eqManagedVolumeKey),
                  !UserDefaults.standard.bool(forKey: self.didTameAlertVolumeKey),
                  let raw = self.runOsascript("alert volume of (get volume settings)"),
                  let cur = Int(raw), cur > 25
            else { return }
            UserDefaults.standard.set(cur, forKey: self.savedAlertVolumeKey)
            UserDefaults.standard.set(true, forKey: self.didTameAlertVolumeKey)
            _ = self.runOsascript("set volume alert volume 20")
        }
    }

    private func restoreAlertVolumeIfNeeded(sync: Bool = false) {
        let work = {
            guard UserDefaults.standard.bool(forKey: self.didTameAlertVolumeKey) else { return }
            let saved = max(1, min(100, UserDefaults.standard.integer(forKey: self.savedAlertVolumeKey)))
            UserDefaults.standard.set(false, forKey: self.didTameAlertVolumeKey)
            _ = self.runOsascript("set volume alert volume \(saved)")
        }
        if sync {
            alertQueue.sync(execute: work)
        } else {
            alertQueue.async(execute: work)
        }
    }

    // MARK: - Volume Handoff

    private func desiredHardwareCeilingDb() -> Float32 {
        UserDefaults.standard.bool(forKey: safeCeilingKey) ? -15.0 : 0.0
    }

    private func cacheSpeakerStateIfNeeded(_ ctx: HeadphoneContext) {
        guard !eqActiveState, ctx.isUnifiedBuiltIn, !ctx.headphonesConnected, let dev = ctx.builtInDevice else { return }
        if let vol = getDeviceVolume(dev.id) {
            UserDefaults.standard.set(Float(vol), forKey: lastSpeakerVolumeKey)
            UserDefaults.standard.set(getDeviceMute(dev.id), forKey: lastSpeakerMutedKey)
        }
    }

    private func applyHardwareCeiling(_ hpDev: AudioOutDevice) {
        let ceilingDb = desiredHardwareCeilingDb()
        setDeviceMute(hpDev.id, false)
        if !setDeviceVolumeDb(hpDev.id, ceilingDb) {
            setDeviceVolume(hpDev.id, ceilingDb < -1.0 ? 0.75 : 1.0)
        }
    }

    private func clampVolume(_ vol: Float32) -> Float32 {
        guard vol.isFinite else { return 0.25 }
        return max(Float32(0.05), min(Float32(1.0), vol))
    }

    private func engageEQVolumeHandoff() {
        let ctx = resolveHeadphoneContext()
        guard let hpDev = ctx.targetDevice,
              let proxyDev = outputDevice(named: proxyDeviceName),
              let hpVol = getDeviceVolume(hpDev.id)
        else { return }

        let pendingRestore = UserDefaults.standard.bool(forKey: pendingRestoreKey)
        let managed = eqActiveState || pendingRestore
        let ceilingDb = desiredHardwareCeilingDb()
        let proxyVol = getDeviceVolume(proxyDev.id)
        let savedVol = Float32(UserDefaults.standard.float(forKey: lastSafeVolumeKey))
        let belowCeiling: Bool
        if let hpDb = getDeviceVolumeDb(hpDev.id) {
            belowCeiling = hpDb < ceilingDb - 1.0
        } else {
            belowCeiling = ceilingDb >= -0.5 && hpVol < 0.98
        }

        if !managed {
            let hpMuted = getDeviceMute(hpDev.id)
            let targetProxyVol: Float32
            if let hpDb = getDeviceVolumeDb(hpDev.id),
               setDeviceVolumeDb(proxyDev.id, hpDb - ceilingDb),
               let applied = getDeviceVolume(proxyDev.id) {
                targetProxyVol = clampVolume(applied)
            } else {
                targetProxyVol = clampVolume(hpVol)
                setDeviceVolume(proxyDev.id, targetProxyVol)
            }
            UserDefaults.standard.set(Float(targetProxyVol), forKey: lastSafeVolumeKey)
            setDeviceMute(proxyDev.id, hpMuted)
        } else if belowCeiling {
            let targetProxyVol = clampVolume(hpVol)
            UserDefaults.standard.set(Float(targetProxyVol), forKey: lastSafeVolumeKey)
            setDeviceVolume(proxyDev.id, targetProxyVol)
        } else if let pv = proxyVol, pv < 0.98 {
            // Keep proxy slider where the user set it, and heal any poisoned lastSafeVolumeKey (e.g. 1.0).
            UserDefaults.standard.set(Float(clampVolume(pv)), forKey: lastSafeVolumeKey)
        } else if savedVol.isFinite && savedVol > 0.0 && savedVol < 0.98 {
            // Pending restore after unplug/replug where External Headphones remembered the ceiling gain:
            // never let that unlocked gain overwrite the user's last safe volume.
            setDeviceVolume(proxyDev.id, clampVolume(savedVol))
        }

        // Route macOS alerts through the EQ proxy BEFORE raising hardware gain to the ceiling.
        if currentDefaultSystemOutputDevice()?.id != proxyDev.id {
            setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        }
        ensureBlackHoleUnity()
        applyHardwareCeiling(hpDev)

        eqActiveState = true
        UserDefaults.standard.set(true, forKey: eqManagedVolumeKey)
        UserDefaults.standard.set(false, forKey: pendingRestoreKey)
        tameAlertVolumeIfNeeded()
    }

    private func restoreHeadphoneVolumeIfNeeded(unplugged: Bool) {
        let pendingRestore = UserDefaults.standard.bool(forKey: pendingRestoreKey)
        guard eqActiveState || pendingRestore else {
            restoreAlertVolumeIfNeeded(sync: false)
            return
        }

        let ctx = resolveHeadphoneContext()
        let proxyDev = outputDevice(named: proxyDeviceName)
        let proxyVol = proxyDev.flatMap { getDeviceVolume($0.id) }
        let proxyMuted = proxyDev.map { getDeviceMute($0.id) } ?? false
        let savedVol = Float32(UserDefaults.standard.float(forKey: lastSafeVolumeKey))
        let safeVol: Float32
        if let pv = proxyVol, pv < 0.98 || !savedVol.isFinite || savedVol <= 0.0 || savedVol >= 0.98 {
            safeVol = clampVolume(pv)
        } else {
            safeVol = clampVolume(savedVol)
        }
        UserDefaults.standard.set(Float(safeVol), forKey: lastSafeVolumeKey)

        if let hpDev = ctx.targetDevice {
            if unplugged && ctx.isUnifiedBuiltIn && !ctx.headphonesConnected {
                // On Hackintosh/unified Built-in Output, AppleHDA switches back to Internal Speakers.
                // Restore cached speaker volume (or safeVol if hardware remained near the EQ ceiling).
                if UserDefaults.standard.object(forKey: lastSpeakerVolumeKey) != nil {
                    let spkVol = Float32(UserDefaults.standard.float(forKey: lastSpeakerVolumeKey))
                    let spkMuted = UserDefaults.standard.bool(forKey: lastSpeakerMutedKey)
                    setDeviceVolume(hpDev.id, spkVol)
                    setDeviceMute(hpDev.id, spkMuted)
                } else if let curVol = getDeviceVolume(hpDev.id), curVol >= 0.70 {
                    setDeviceVolume(hpDev.id, safeVol)
                    setDeviceMute(hpDev.id, proxyMuted)
                }
            } else {
                if let proxyDev, let proxyDb = getDeviceVolumeDb(proxyDev.id) {
                    let targetDb = proxyDb + desiredHardwareCeilingDb()
                    if !setDeviceVolumeDb(hpDev.id, targetDb) {
                        setDeviceVolume(hpDev.id, safeVol)
                    }
                } else {
                    setDeviceVolume(hpDev.id, safeVol)
                }
                setDeviceMute(hpDev.id, proxyMuted)
            }
            eqActiveState = false
            UserDefaults.standard.set(false, forKey: eqManagedVolumeKey)
            UserDefaults.standard.set(false, forKey: pendingRestoreKey)
        } else {
            // Headphones are currently unplugged, so CoreAudio still remembers the unlocked ceiling volume.
            // Keep the pending flag so replugging cannot poison lastSafeVolumeKey with 1.0.
            eqActiveState = true
            UserDefaults.standard.set(true, forKey: eqManagedVolumeKey)
            UserDefaults.standard.set(true, forKey: pendingRestoreKey)
        }

        restoreAlertVolumeIfNeeded(sync: false)
    }

    // MARK: - DSP & Device State

    private func isCamillaRunning() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-x", "camilladsp"]
        try? proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    private func runIemEq(_ arg: String, completion: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: self.iemEqPath)
            proc.arguments = [arg]
            proc.environment = [
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + NSHomeDirectory() + "/.local/bin",
                "HOME": NSHomeDirectory(),
            ]
            try? proc.run()
            proc.waitUntilExit()
            DispatchQueue.main.async {
                self.updateStatusIcon()
                completion?()
            }
        }
    }

    private func currentPresetKey() -> String {
        (try? String(contentsOfFile: stateFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "harman"
    }

    private func processHeadphoneTransition(from wasPresent: Bool, to ctx: HeadphoneContext) {
        let pluggedIn = !wasPresent && ctx.headphonesConnected
        let unplugged = wasPresent && !ctx.headphonesConnected
        headphonesWerePresent = ctx.headphonesConnected

        if pluggedIn {
            if UserDefaults.standard.bool(forKey: autoEnableKey) {
                engageEQVolumeHandoff()
                isUpdatingInternally = true
                runIemEq("on") {
                    self.isUpdatingInternally = false
                    if self.currentDefaultOutputDevice()?.name == self.proxyDeviceName,
                       let proxyDev = self.outputDevice(named: self.proxyDeviceName) {
                        self.setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
                    }
                }
            } else {
                restoreHeadphoneVolumeIfNeeded(unplugged: false)
            }
        } else if unplugged {
            if let proxyDev = outputDevice(named: proxyDeviceName), let pv = getDeviceVolume(proxyDev.id), pv < 0.98 {
                UserDefaults.standard.set(Float(clampVolume(pv)), forKey: lastSafeVolumeKey)
            }
            syncDSPWithCurrentOutput(unplugged: true)
        } else {
            cacheSpeakerStateIfNeeded(ctx)
        }
        updateStatusIcon()
    }

    private func handleDeviceListChanged() {
        let ctx = resolveHeadphoneContext()
        refreshBuiltInDataSourceListener(ctx.builtInDevice?.id)
        processHeadphoneTransition(from: headphonesWerePresent, to: ctx)
    }

    private func handleBuiltInDataSourceChanged() {
        let ctx = resolveHeadphoneContext()
        processHeadphoneTransition(from: headphonesWerePresent, to: ctx)
    }

    private func handleDefaultOutputChanged() {
        if !isUpdatingInternally {
            syncDSPWithCurrentOutput(unplugged: false)
        }
        updateStatusIcon()
    }

    private func handleDefaultSystemOutputChanged() {
        guard !isUpdatingInternally else { return }
        if currentDefaultOutputDevice()?.name == proxyDeviceName,
           let proxyDev = outputDevice(named: proxyDeviceName),
           currentDefaultSystemOutputDevice()?.id != proxyDev.id {
            // Keep macOS alert sounds routed through ProxyAudioDevice so they never hit 100%-gain hardware directly.
            setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        }
    }

    private func syncDSPWithCurrentOutput(unplugged: Bool = false) {
        let currentOut = currentDefaultOutputDevice()
        let currentName = currentOut?.name ?? ""
        let ctx = resolveHeadphoneContext()

        if currentName == proxyDeviceName {
            if !ctx.headphonesConnected {
                restoreHeadphoneVolumeIfNeeded(unplugged: unplugged)
                if let fallback = ctx.fallbackDevice {
                    setDefaultOutputAndSystemDevice(fallback.id)
                }
                if isCamillaRunning() {
                    stopCamillaOnly()
                }
            } else {
                if let proxyDev = outputDevice(named: proxyDeviceName),
                   currentDefaultSystemOutputDevice()?.id != proxyDev.id {
                    setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
                }
                engageEQVolumeHandoff()
                if !isCamillaRunning() {
                    isUpdatingInternally = true
                    runIemEq("on") {
                        self.isUpdatingInternally = false
                        if self.currentDefaultOutputDevice()?.name == self.proxyDeviceName,
                           let proxyDev = self.outputDevice(named: self.proxyDeviceName) {
                            self.setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
                        }
                    }
                }
            }
        } else {
            if currentDefaultSystemOutputDevice()?.name == proxyDeviceName,
               let directID = currentOut?.id ?? ctx.fallbackDevice?.id {
                setDefaultDevice(directID, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
            }
            restoreHeadphoneVolumeIfNeeded(unplugged: unplugged)
            if isCamillaRunning() {
                stopCamillaOnly()
            }
        }
    }

    private func stopCamillaSync() {
        let uid = getuid()
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(uid)/com.aful.iem-eq"]
        try? bootout.run()
        bootout.waitUntilExit()

        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-x", "camilladsp"]
        try? pkill.run()
        pkill.waitUntilExit()
    }

    private func stopCamillaOnly() {
        DispatchQueue.global(qos: .userInitiated).async {
            self.stopCamillaSync()
            DispatchQueue.main.async {
                self.updateStatusIcon()
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let currentName = currentDefaultOutputDevice()?.name ?? ""
        let eqActive = (currentName == proxyDeviceName) && isCamillaRunning()

        let symbolName = eqActive ? "headphones.circle.fill" : "headphones"
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "IEM EQ") {
            img.isTemplate = true
            button.image = img
        } else {
            button.title = eqActive ? "EQ" : "eq"
        }
        button.appearsDisabled = !eqActive
        button.toolTip = eqActive
            ? "AFUL Performer 5+2 EQ Active (\(currentPresetKey()))"
            : "Output: \(currentName.isEmpty ? "Unknown" : currentName) (IEM EQ off)"
    }

    // MARK: - Menu

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()

        let devices = listOutputDevices()
        let current = currentDefaultOutputDevice()
        let ctx = resolveHeadphoneContext()
        let activePreset = currentPresetKey()
        let eqActive = (current?.name == proxyDeviceName) && isCamillaRunning()

        let statusText: String
        if eqActive {
            statusText = "IEM EQ: Active (\(activePreset.uppercased()))"
        } else if let cur = current {
            if cur.name == builtInOutputName {
                statusText = "Output: \(cur.name) (\(ctx.headphonesConnected ? "Headphones" : "Speakers"))"
            } else {
                statusText = "Output: \(cur.name)"
            }
        } else {
            statusText = "Output: None"
        }
        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let presetsHeader = NSMenuItem(title: "AFUL Performer 5+2 Presets", action: nil, keyEquivalent: "")
        presetsHeader.isEnabled = false
        menu.addItem(presetsHeader)

        for preset in presets {
            let item = NSMenuItem(
                title: preset.title,
                action: #selector(selectPreset(_:)),
                keyEquivalent: ""
            )
            item.representedObject = preset.key
            item.toolTip = preset.subtitle
            item.state = (eqActive && activePreset == preset.key) ? .on : .off
            item.isEnabled = ctx.headphonesConnected
            menu.addItem(item)
        }

        if !ctx.headphonesConnected {
            let note = NSMenuItem(title: "   (Plug in Headphones to enable EQ)", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }

        menu.addItem(.separator())

        let outHeader = NSMenuItem(title: "Output Device", action: nil, keyEquivalent: "")
        outHeader.isEnabled = false
        menu.addItem(outHeader)

        for dev in devices where dev.name != blackHoleName {
            if dev.name == proxyDeviceName && !ctx.headphonesConnected {
                continue
            }
            let title: String
            if dev.id == ctx.targetDevice?.id && ctx.headphonesConnected {
                title = "\(dev.name) (Raw / Bypass EQ)"
            } else if dev.name == builtInOutputName {
                title = "\(dev.name) (Speakers)"
            } else {
                title = dev.name
            }
            let item = NSMenuItem(
                title: title,
                action: #selector(selectOutputDevice(_:)),
                keyEquivalent: ""
            )
            item.representedObject = dev.id as NSNumber
            item.state = (current?.id == dev.id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let autoItem = NSMenuItem(
            title: "Auto-enable EQ when Headphones plugged in",
            action: #selector(toggleAutoEnable(_:)),
            keyEquivalent: ""
        )
        autoItem.state = UserDefaults.standard.bool(forKey: autoEnableKey) ? .on : .off
        menu.addItem(autoItem)

        let alertItem = NSMenuItem(
            title: "Lower Alert Volume while EQ active",
            action: #selector(toggleTameAlertVolume(_:)),
            keyEquivalent: ""
        )
        alertItem.state = UserDefaults.standard.bool(forKey: tameAlertVolumeKey) ? .on : .off
        menu.addItem(alertItem)

        let ceilingItem = NSMenuItem(
            title: "IEM Safe Gain Ceiling (-15 dB)",
            action: #selector(toggleSafeCeiling(_:)),
            keyEquivalent: ""
        )
        ceilingItem.toolTip = "Limits physical headphone amp gain to -15 dB for finer volume steps and less hiss"
        ceilingItem.state = UserDefaults.standard.bool(forKey: safeCeilingKey) ? .on : .off
        menu.addItem(ceilingItem)

        if ctx.isUnifiedBuiltIn {
            let jackItem = NSMenuItem(
                title: "Ignore Jack Detection (Built-in Output)",
                action: #selector(toggleIgnoreJackSense(_:)),
                keyEquivalent: ""
            )
            jackItem.state = UserDefaults.standard.bool(forKey: ignoreJackSenseKey) ? .on : .off
            menu.addItem(jackItem)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit IEM EQ", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        engageEQVolumeHandoff()
        isUpdatingInternally = true
        runIemEq(key) {
            self.isUpdatingInternally = false
            if let proxyDev = self.outputDevice(named: self.proxyDeviceName) {
                self.setDefaultDevice(proxyDev.id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
            }
        }
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let devID = AudioDeviceID(num.uint32Value)
        let targetName = listOutputDevices().first { $0.id == devID }?.name ?? ""
        if targetName == proxyDeviceName {
            engageEQVolumeHandoff()
        } else {
            restoreHeadphoneVolumeIfNeeded(unplugged: false)
        }
        setDefaultOutputAndSystemDevice(devID)
        syncDSPWithCurrentOutput(unplugged: false)
        updateStatusIcon()
    }

    @objc private func toggleAutoEnable(_ sender: NSMenuItem) {
        let next = !UserDefaults.standard.bool(forKey: autoEnableKey)
        UserDefaults.standard.set(next, forKey: autoEnableKey)
    }

    @objc private func toggleTameAlertVolume(_ sender: NSMenuItem) {
        let next = !UserDefaults.standard.bool(forKey: tameAlertVolumeKey)
        UserDefaults.standard.set(next, forKey: tameAlertVolumeKey)
        if eqActiveState {
            if next {
                tameAlertVolumeIfNeeded()
            } else {
                restoreAlertVolumeIfNeeded(sync: false)
            }
        }
    }

    @objc private func toggleSafeCeiling(_ sender: NSMenuItem) {
        let next = !UserDefaults.standard.bool(forKey: safeCeilingKey)
        UserDefaults.standard.set(next, forKey: safeCeilingKey)
        if eqActiveState, let hpDev = resolveHeadphoneContext().targetDevice {
            applyHardwareCeiling(hpDev)
        }
    }

    @objc private func toggleIgnoreJackSense(_ sender: NSMenuItem) {
        let next = !UserDefaults.standard.bool(forKey: ignoreJackSenseKey)
        UserDefaults.standard.set(next, forKey: ignoreJackSenseKey)
        let ctx = resolveHeadphoneContext()
        processHeadphoneTransition(from: headphonesWerePresent, to: ctx)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
