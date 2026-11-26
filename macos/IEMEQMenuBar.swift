import AppKit
import AudioToolbox
import CoreAudio
import Foundation

struct AudioOutDevice {
    let id: AudioDeviceID
    let name: String
    let uid: String
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let iemEqPath = NSHomeDirectory() + "/.local/bin/iem-eq"
    private let stateFile = NSHomeDirectory() + "/.config/camilladsp/current_preset"
    private let proxyDeviceName = "AFUL Performer 5+2 EQ"
    private let blackHoleName = "BlackHole 2ch"
    private let headphonesName = "External Headphones"
    private let autoEnableKey = "autoEnableOnHeadphonesPlug"
    private let eqManagedVolumeKey = "eqManagedHeadphoneVolume"
    private let lastSafeVolumeKey = "lastSafeHeadphoneVolume"

    private let presets: [(key: String, title: String, subtitle: String)] = [
        ("harman", "Harman (Reference)", "Harman IE 2019 balanced target"),
        ("bass", "Bass Boost", "Harman + sub/mid-bass shelf"),
        ("warm", "Warm / Anti-Fatigue", "Tames 3–10 kHz brightness"),
        ("neutral", "Neutral (JM-1)", "Natural mids, gentler ear gain"),
        ("sub", "Stock + Sub-Bass", "Stock + 55 Hz shelf"),
        ("full", "Full / Instrumental", "Smooth vocals, richer body & instrumentals"),
        ("jpop", "J-Pop / Fast & Clear", "Clean mids & separation for dense tracks"),
    ]

    private var headphonesWerePresent = false
    private var isUpdatingInternally = false
    private var eqActiveState = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            autoEnableKey: true,
            eqManagedVolumeKey: false,
            lastSafeVolumeKey: Float(0.25),
        ])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        headphonesWerePresent = hasOutputDevice(named: headphonesName)
        eqActiveState = UserDefaults.standard.bool(forKey: eqManagedVolumeKey)
        installCoreAudioListeners()
        syncDSPWithCurrentOutput()
        updateStatusIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        restoreHeadphoneVolumeIfNeeded()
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

    private func currentDefaultOutputDevice() -> AudioOutDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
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

    private func setDefaultOutputDevice(_ devID: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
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

    private func ensureBlackHoleUnity() {
        guard let bhDev = outputDevice(named: blackHoleName) else { return }
        for scope in [kAudioDevicePropertyScopeOutput, kAudioDevicePropertyScopeInput] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(bhDev.id, &addr) {
                var one: Float32 = 1.0
                AudioObjectSetPropertyData(bhDev.id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &one)
            }
            setDeviceVolume(bhDev.id, 1.0, scope: scope)
        }
    }

    private func outputDevice(named name: String) -> AudioOutDevice? {
        listOutputDevices().first { $0.name == name }
    }

    private func hasOutputDevice(named name: String) -> Bool {
        outputDevice(named: name) != nil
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

    // MARK: - Volume Handoff

    private func engageEQVolumeHandoff() {
        ensureBlackHoleUnity()
        guard let hpDev = outputDevice(named: headphonesName),
              let proxyDev = outputDevice(named: proxyDeviceName),
              let hpVol = getDeviceVolume(hpDev.id)
        else { return }

        if !eqActiveState || hpVol < 0.98 {
            // Match External Headphones' current volume on the proxy slider,
            // then unlock External Headphones to 100% (unity) so the proxy has full 0-100% range.
            let targetProxyVol = max(Float32(0.05), min(Float32(1.0), hpVol))
            UserDefaults.standard.set(Float(targetProxyVol), forKey: lastSafeVolumeKey)
            setDeviceVolume(proxyDev.id, targetProxyVol)
            setDeviceVolume(hpDev.id, 1.0)
        }
        eqActiveState = true
        UserDefaults.standard.set(true, forKey: eqManagedVolumeKey)
    }

    private func restoreHeadphoneVolumeIfNeeded() {
        guard eqActiveState else { return }
        let proxyVol = outputDevice(named: proxyDeviceName).flatMap { getDeviceVolume($0.id) }
        let safeVol = proxyVol ?? Float32(UserDefaults.standard.float(forKey: lastSafeVolumeKey))
        if let hpDev = outputDevice(named: headphonesName) {
            setDeviceVolume(hpDev.id, safeVol)
        }
        UserDefaults.standard.set(Float(safeVol), forKey: lastSafeVolumeKey)
        eqActiveState = false
        UserDefaults.standard.set(false, forKey: eqManagedVolumeKey)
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

    private func handleDeviceListChanged() {
        let headphonesNow = hasOutputDevice(named: headphonesName)
        let pluggedIn = !headphonesWerePresent && headphonesNow
        let unplugged = headphonesWerePresent && !headphonesNow
        headphonesWerePresent = headphonesNow

        if pluggedIn {
            if UserDefaults.standard.bool(forKey: autoEnableKey) {
                engageEQVolumeHandoff()
                isUpdatingInternally = true
                runIemEq("on") {
                    self.isUpdatingInternally = false
                }
            } else {
                // If headphones were previously unplugged while EQ had set hardware vol to 100%,
                // restore safe volume before raw playback happens.
                restoreHeadphoneVolumeIfNeeded()
            }
        } else if unplugged {
            if let proxyDev = outputDevice(named: proxyDeviceName), let pv = getDeviceVolume(proxyDev.id) {
                UserDefaults.standard.set(Float(pv), forKey: lastSafeVolumeKey)
            }
            syncDSPWithCurrentOutput()
        }
    }

    private func handleDefaultOutputChanged() {
        if !isUpdatingInternally {
            syncDSPWithCurrentOutput()
        }
        updateStatusIcon()
    }

    private func syncDSPWithCurrentOutput() {
        let currentName = currentDefaultOutputDevice()?.name ?? ""
        let headphonesConnected = hasOutputDevice(named: headphonesName)

        if currentName == proxyDeviceName {
            if !headphonesConnected {
                if let fallback = outputDevice(named: "MacBook Pro Speakers") {
                    setDefaultOutputDevice(fallback.id)
                }
                if isCamillaRunning() {
                    stopCamillaOnly()
                }
            } else {
                engageEQVolumeHandoff()
                if !isCamillaRunning() {
                    isUpdatingInternally = true
                    runIemEq("on") {
                        self.isUpdatingInternally = false
                    }
                }
            }
        } else {
            restoreHeadphoneVolumeIfNeeded()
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
        let activePreset = currentPresetKey()
        let headphonesConnected = devices.contains { $0.name == headphonesName }
        let eqActive = (current?.name == proxyDeviceName) && isCamillaRunning()

        let header = NSMenuItem(
            title: eqActive
                ? "IEM EQ: Active (\(activePreset.uppercased()))"
                : "Output: \(current?.name ?? "None")",
            action: nil,
            keyEquivalent: ""
        )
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
            item.isEnabled = headphonesConnected
            menu.addItem(item)
        }

        if !headphonesConnected {
            let note = NSMenuItem(title: "   (Plug in External Headphones to enable EQ)", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }

        menu.addItem(.separator())

        let outHeader = NSMenuItem(title: "Output Device", action: nil, keyEquivalent: "")
        outHeader.isEnabled = false
        menu.addItem(outHeader)

        for dev in devices where dev.name != "BlackHole 2ch" {
            if dev.name == proxyDeviceName && !headphonesConnected {
                continue
            }
            let title = dev.name == headphonesName ? "\(dev.name) (Raw / Bypass EQ)" : dev.name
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

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit IEM EQ", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        engageEQVolumeHandoff()
        isUpdatingInternally = true
        runIemEq(key) {
            self.isUpdatingInternally = false
        }
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let devID = AudioDeviceID(num.uint32Value)
        let targetName = listOutputDevices().first { $0.id == devID }?.name ?? ""
        if targetName == proxyDeviceName {
            engageEQVolumeHandoff()
        } else {
            restoreHeadphoneVolumeIfNeeded()
        }
        setDefaultOutputDevice(devID)
        syncDSPWithCurrentOutput()
        updateStatusIcon()
    }

    @objc private func toggleAutoEnable(_ sender: NSMenuItem) {
        let next = !UserDefaults.standard.bool(forKey: autoEnableKey)
        UserDefaults.standard.set(next, forKey: autoEnableKey)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
