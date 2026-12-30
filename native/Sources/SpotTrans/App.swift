import AppKit
import SwiftUI
import Carbon
import ApplicationServices
import SpotTransCore

@main struct SpotTransApp {
    static func main() {
        LegacyBrandMigration.migrateIfNeeded()
        let app=NSApplication.shared
        let delegate=AppDelegate(); app.delegate=delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
@MainActor final class AppDelegate:NSObject,NSApplicationDelegate,NSWindowDelegate {
    var item:NSStatusItem!, panel:PanelController!, window:NSWindow?
    var hotkey:EventHotKeyRef?, pointerHotkey:EventHotKeyRef?, regionHotkey:EventHotKeyRef?, eventHandler:EventHandlerRef?
    var captureTask:Task<Void,Never>?
    let regionSelector=RegionSelectionController(), regionOverlay=RegionOverlayWindowController()
    let selectionButton=SelectionButtonController()
    let state=ApplicationState()
    var languageObserver:NSObjectProtocol?
    private var shortcutObserver:NSObjectProtocol?
    private var shortcutRecordingObserver:NSObjectProtocol?
    private var externalAppObserver:NSObjectProtocol?
    private var lastExternalApp:NSRunningApplication?
    private var isRecordingShortcut = false
    private var lookupMenuItem:NSMenuItem?
    private var regionMenuItem:NSMenuItem?
    private var permissionTimer:Timer?
    private var settingsActivationObserver:NSObjectProtocol?
    private var prewarmTask:Task<Void,Never>?
    var terminateSignal:DispatchSourceSignal?
    func applicationDidFinishLaunching(_ notification:Notification) {
        panel=PanelController()
        panel.model.openFavorites = { [weak self] in
            self?.panel.hide()
            self?.favorites()
        }
        state.recover();state.onForce={[weak self] point in self?.performLookup(at:point)}
        if ServicePreferences.forceTouchEnabled { state.setForce(true) }
        selectionButton.onTranslate = { [weak self] in self?.lookup() }
        selectionButton.syncEnabled(ServicePreferences.selectionButtonEnabled)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.selectionButton.syncEnabled(ServicePreferences.selectionButtonEnabled)
            }
        }
        shortcutObserver = NotificationCenter.default.addObserver(forName: .shortcutsDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.reloadHotkeys()
                self?.refreshMenuShortcuts()
            }
        }
        shortcutRecordingObserver = NotificationCenter.default.addObserver(forName: .shortcutRecordingChanged, object: nil, queue: .main) { [weak self] note in
            let recording = (note.object as? Bool) ?? false
            Task { @MainActor in
                self?.isRecordingShortcut = recording
                self?.reloadHotkeys()
            }
        }
        state.onCaptureTest={[weak self] in
            guard let self else{return}
            self.hideSettings();self.captureTask?.cancel()
            self.captureTask=Task { [weak self] in
                try? await Task.sleep(nanoseconds:5_000_000_000)
                guard !Task.isCancelled else{return}
                self?.performLookup(at:NSEvent.mouseLocation)
            }
        }
        signal(SIGTERM,SIG_IGN)
        terminateSignal=DispatchSource.makeSignalSource(signal:SIGTERM,queue:.main)
        terminateSignal?.setEventHandler{NSApp.terminate(nil)};terminateSignal?.resume()
        let mainMenu=NSMenu(), appItem=NSMenuItem(), appMenu=NSMenu()
        mainMenu.addItem(appItem);appItem.submenu=appMenu
        let settingsItem=NSMenuItem(title:L("SpotTrans 设置…"),action:#selector(settings),keyEquivalent:",");settingsItem.target=self;appMenu.addItem(settingsItem)
        let closeItem=NSMenuItem(title:L("关闭窗口"),action:#selector(closeSettings),keyEquivalent:"w");closeItem.target=self;appMenu.addItem(closeItem)
        appMenu.addItem(.separator());appMenu.addItem(NSMenuItem(title:L("退出 SpotTrans"),action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"));NSApp.mainMenu=mainMenu
        item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        item.button?.image=SpotIcon.menuImage()
        item.button?.toolTip="SpotTrans"
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }
        externalAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let app, app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    self?.lastExternalApp = app
                }
            }
        }
        let menu=NSMenu()
        regionMenuItem = add(menu,L("框选区域翻译"),symbol:"viewfinder",#selector(startRegionSelection))
        lookupMenuItem = add(menu,L("翻译选中文字"),symbol:"text.magnifyingglass",#selector(lookup))
        menu.addItem(.separator())
        add(menu,L("收藏夹"),symbol:"bookmark",#selector(favorites))
        add(menu,L("设置…"),symbol:"gearshape",keyEquivalent:",",#selector(settings))
        menu.addItem(.separator())
        add(menu,L("退出 SpotTrans"),#selector(quit))
        item.menu=menu;item.isVisible=state.menuVisible
        refreshMenuShortcuts()
        var spec=EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(),{ _,event,userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let owner=Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            var key=EventHotKeyID()
            GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&key)
            Task { @MainActor in
                switch key.id {
                case 3: owner.startRegionSelection()
                case 2:
                    if ServicePreferences.pointerLookupEnabled {
                        owner.performLookup(at:NSEvent.mouseLocation)
                    }
                default: owner.lookup()
                }
            }; return noErr
        },1,&spec,Unmanaged.passUnretained(self).toOpaque(),&eventHandler)
        reloadHotkeys()
        languageObserver=NotificationCenter.default.addObserver(forName:.interfaceLanguageChanged,object:nil,queue:.main){[weak self] _ in
            Task { @MainActor in
                func refresh(_ menu:NSMenu?) {for item in menu?.items ?? [] {item.title=L(item.title);refresh(item.submenu)}}
                refresh(NSApp.mainMenu);refresh(self?.item.menu)
                self?.refreshMenuShortcuts()
                self?.panel.model.clear()
            }
        }
        if !ServicePreferences.hasCompletedOnboarding {
            settings()
        }
        startBackgroundOCRPrewarm()
    }
    private func startBackgroundOCRPrewarm() {
        guard ServicePreferences.ocrPrewarmEnabled else { return }
        prewarmTask?.cancel()
        state.prewarmState = .warming
        let appState = state
        prewarmTask = Task.detached(priority: .background) {
            guard let img = RegionCaptureService.makePrewarmImage(), !Task.isCancelled else {
                await MainActor.run { appState.prewarmState = .failed }
                return
            }
            let began = Date()
            do {
                _ = try await RegionTextRecognizer.recognize(image: img, canvasSize: CGSize(width: 400, height: 100))
                await StageDiagnostics.shared.record(StageLatencyEntry(
                    sessionID: UUID(),
                    kind: "prewarm",
                    stage: "ocr",
                    elapsedMs: Int(Date().timeIntervalSince(began) * 1000),
                    width: img.width,
                    height: img.height,
                    status: "ready"
                ))
                await MainActor.run { appState.prewarmState = .ready }
            } catch {
                await MainActor.run { appState.prewarmState = .failed }
            }
        }
    }
    @discardableResult
    func add(_ menu:NSMenu,_ title:String,symbol:String? = nil,keyEquivalent:String = "",_ action:Selector) -> NSMenuItem {
        let entry=NSMenuItem(title:title,action:action,keyEquivalent:keyEquivalent);entry.target=self
        if !keyEquivalent.isEmpty { entry.keyEquivalentModifierMask = [.command] }
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            img.isTemplate = true
            entry.image = img
        }
        menu.addItem(entry);return entry
    }

    @MainActor func reloadHotkeys() {
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        if let pointerHotkey { UnregisterEventHotKey(pointerHotkey); self.pointerHotkey = nil }
        if let regionHotkey { UnregisterEventHotKey(regionHotkey); self.regionHotkey = nil }

        let bindings: [ShortcutAction: KeyShortcut?] = [
            .selectionLookup: ShortcutPreferences.shortcut(for: .selectionLookup),
            .regionTranslate: ShortcutPreferences.shortcut(for: .regionTranslate),
            .pointerLookup: ShortcutPreferences.shortcut(for: .pointerLookup)
        ]
        var enabled: Set<ShortcutAction> = [.selectionLookup, .regionTranslate]
        if ServicePreferences.pointerLookupEnabled { enabled.insert(.pointerLookup) }

        let internalConflicts = ShortcutConflictChecker.conflictingActions(bindings: bindings, enabledActions: enabled)
        var conflicts: [ShortcutAction: String] = [:]
        for action in internalConflicts {
            conflicts[action] = L("与其他功能快捷键冲突，请修改其中一个")
        }

        if !isRecordingShortcut {
            for action in ShortcutAction.allCases {
                guard enabled.contains(action),
                      !internalConflicts.contains(action),
                      let shortcut = bindings[action] ?? nil else { continue }
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(
                    shortcut.keyCode,
                    shortcut.carbonModifiers,
                    EventHotKeyID(signature: 0x5054524e, id: action.hotKeyID),
                    GetApplicationEventTarget(),
                    0,
                    &ref
                )
                if status == noErr {
                    switch action {
                    case .selectionLookup: hotkey = ref
                    case .pointerLookup: pointerHotkey = ref
                    case .regionTranslate: regionHotkey = ref
                    }
                } else {
                    conflicts[action] = L("已被系统或其他应用占用，请更换快捷键")
                }
            }
        }
        state.hotkeyConflicts = conflicts
    }

    @MainActor func refreshMenuShortcuts() {
        func apply(_ menuItem: NSMenuItem?, baseTitle: String, action: ShortcutAction) {
            guard let menuItem else { return }
            if let sc = ShortcutPreferences.shortcut(for: action) {
                if let eq = sc.menuKeyEquivalent {
                    menuItem.title = L(baseTitle)
                    menuItem.keyEquivalent = eq
                    menuItem.keyEquivalentModifierMask = ShortcutPreferences.nsModifierFlags(from: sc.carbonModifiers)
                } else {
                    menuItem.title = "\(L(baseTitle))  \(sc.compactDisplayString)"
                    menuItem.keyEquivalent = ""
                    menuItem.keyEquivalentModifierMask = []
                }
            } else {
                menuItem.title = L(baseTitle)
                menuItem.keyEquivalent = ""
                menuItem.keyEquivalentModifierMask = []
            }
        }
        apply(lookupMenuItem, baseTitle: "翻译选中文字", action: .selectionLookup)
        apply(regionMenuItem, baseTitle: "框选区域翻译", action: .regionTranslate)
    }
    @objc func lookup() {performLookup(at:nil)}
    func performLookup(at point:CGPoint?) {
        selectionButton.hide()
        state.refreshPermission()
        state.captureStatus=L("正在获取查询目标…")
        captureTask?.cancel()
        let activeApp = NSWorkspace.shared.frontmostApplication
        let targetApp: NSRunningApplication? = (activeApp?.bundleIdentifier != Bundle.main.bundleIdentifier)
            ? activeApp
            : lastExternalApp
        guard let foreground = targetApp, foreground.bundleIdentifier != Bundle.main.bundleIdentifier else {
            panel.model.clear();panel.model.message=CaptureFailure.noSelection.localizedDescription;panel.show();return
        }
        let pid=foreground.processIdentifier, name=foreground.localizedName ?? L("当前应用")
        let began=Date()
        let axPoint=point.map{CGPoint(x:$0.x,y:(NSScreen.screens.first?.frame.maxY ?? 0)-$0.y)}
        let screen=point.flatMap{location in NSScreen.screens.first(where:{$0.frame.contains(location)})}.map{screen in
            CGRect(x:screen.frame.minX,y:(NSScreen.screens.first?.frame.maxY ?? 0)-screen.frame.maxY,width:screen.frame.width,height:screen.frame.height)
        }
        captureTask=Task {
            do {
                try Task.checkCancellation()
                let result:CaptureResult
                do {
                    let reader = Task.detached(priority: .userInitiated) {
                        try TextCapture.capture(processID: pid, appName: name, point: axPoint)
                    }
                    result = try await withTaskCancellationHandler {
                        try await reader.value
                    } onCancel: {
                        reader.cancel()
                    }
                }
                catch CaptureFailure.secure {throw CaptureFailure.secure}
                catch CaptureFailure.permission {throw CaptureFailure.permission}
                catch {
                    try Task.checkCancellation()
                    guard ScreenTextCapture.enabled,let axPoint,let screen,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{throw error}
                    result=try await ScreenTextCapture.shared.capture(processID:pid,appName:name,point:axPoint,screen:screen)
                }
                guard !Task.isCancelled,
                      let curFront = NSWorkspace.shared.frontmostApplication,
                      curFront.processIdentifier == result.processID || curFront.bundleIdentifier == Bundle.main.bundleIdentifier else{return}
                state.captureStatus="\(result.context.sourceApp) · \(result.context.limited ? "仅目标文字":"含上下文") · \(Int(Date().timeIntervalSince(began)*1000)) ms\n\(result.context.selection.prefix(80))"
                panel.model.show(result.context);panel.show(anchor:result.anchor,highlightRects:result.highlightRects)
            } catch {
                guard !Task.isCancelled,
                      let curFront = NSWorkspace.shared.frontmostApplication,
                      curFront.processIdentifier == pid || curFront.bundleIdentifier == Bundle.main.bundleIdentifier else{return}
                state.captureStatus="\(name)：\(error.localizedDescription)"
                panel.model.clear();panel.model.message=error.localizedDescription;panel.show()
            }
        }
    }
    @objc func preview() { captureTask?.cancel();panel.model.demo();panel.show() }
    @objc func startRegionSelection() {
        selectionButton.hide()
        captureTask?.cancel()
        panel.hide(); regionOverlay.hide()
        if window?.isVisible == true { hideSettings() }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.regionSelector.start(onComplete: { [weak self] rect in
                guard let self else { return }
                self.state.captureStatus = "框选 1:1 翻译 · \(Int(rect.width))×\(Int(rect.height))"
                self.regionOverlay.presentCapture(appKitRect: rect)
            }, onCancel: {})
        }
    }
    @objc func previewRegionOverlay() {
        captureTask?.cancel()
        panel.hide(); regionSelector.cancel()
        regionOverlay.presentMockDemo()
    }
    @objc func settings() { showWindow(manual:false) }
    @objc func manual() { showWindow(manual:true) }
    @objc func favorites() { showWindow(manual: false, openFavorites: true) }
    func showWindow(manual:Bool, openFavorites:Bool = false) {
        captureTask?.cancel()
        if window == nil {
            window=NSWindow(contentRect:NSRect(x:0,y:0,width:700,height:480),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
            window?.minSize=NSSize(width:660,height:450)
            window?.title="SpotTrans";window?.isReleasedWhenClosed=false;window?.delegate=self;window?.center()
        }
        window?.contentView=NSHostingView(rootView:SettingsView(appState:state,menuVisibility:{[weak self] visible in self?.setMenuVisible(visible)},manualMode:manual,changeMode:{[weak self] in self?.showWindow(manual:!manual)},preview:{[weak self] in self?.preview()},regionPreview:{[weak self] in self?.startRegionSelection()},translate:{[weak self] text in
            guard let self,let context=ContextBuilder.makeSnapshot(selection:text,surrounding:nil,sourceApp:L("手动输入"))?.asCapturedContext() else{return}
            self.hideSettings();self.panel.model.show(context);self.panel.show()
        }, openFavorites: openFavorites))
        NSApp.setActivationPolicy(.regular)
        state.refreshPermission()
        NSApp.activate(ignoringOtherApps:true);window?.makeKeyAndOrderFront(nil)
        observePermissionEditing()
    }
    private func observePermissionEditing() {
        if settingsActivationObserver == nil {
            settingsActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName:NSWorkspace.didActivateApplicationNotification, object:nil, queue:.main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.state.refreshPermission()
                    self?.updatePermissionMonitoring()
                }
            }
        }
        updatePermissionMonitoring()
    }
    private func updatePermissionMonitoring() {
        // Keep a side-by-side permission guide live during edits in System Settings.
        // The application activation and lookup paths refresh immediately on return or use.
        let editing = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
        guard settingsActivationObserver != nil, editing, let window, window.isVisible,
              window.occlusionState.contains(.visible), !window.isMiniaturized else {
            if let permissionTimer {
                permissionTimer.invalidate()
                self.permissionTimer = nil
            }
            return
        }
        guard permissionTimer == nil else { return }
        state.refreshPermission()
        let timer = Timer.scheduledTimer(withTimeInterval:1, repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.refreshPermission() }
        }
        timer.tolerance = 0.25
        permissionTimer = timer
    }
    private func stopPermissionMonitoring() {
        if let settingsActivationObserver { NSWorkspace.shared.notificationCenter.removeObserver(settingsActivationObserver) }
        settingsActivationObserver = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
    }
    func setMenuVisible(_ visible:Bool) {state.menuVisible=visible;item.isVisible=visible;ServicePreferences.menuBarVisible=visible}
    @objc func hideMenuBar() {setMenuVisible(false)}
    @objc func closeSettings() {window?.close()}
    func hideSettings() {ServicePreferences.hasCompletedOnboarding = true;stopPermissionMonitoring();window?.orderOut(nil);NSApp.setActivationPolicy(.accessory)}
    func windowWillClose(_ notification:Notification) {hideSettings()}
    func windowDidChangeOcclusionState(_ notification:Notification) {updatePermissionMonitoring()}
    func applicationDidBecomeActive(_ notification:Notification) {state.refreshPermission()}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {settings();return true}
    @objc func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification:Notification) { selectionButton.stop();captureTask?.cancel();regionSelector.cancel();regionOverlay.hide();panel.model.cancel();stopPermissionMonitoring();if let externalAppObserver{NSWorkspace.shared.notificationCenter.removeObserver(externalAppObserver)};state.setForce(false);if let hotkey{UnregisterEventHotKey(hotkey)};if let pointerHotkey{UnregisterEventHotKey(pointerHotkey)};if let regionHotkey{UnregisterEventHotKey(regionHotkey)};if let eventHandler{RemoveEventHandler(eventHandler)} }
}
