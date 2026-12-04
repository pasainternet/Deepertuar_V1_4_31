import UIKit
import WebKit
import CoreMIDI
import CoreAudioKit
import SafariServices
import Speech
import AVFoundation
import UniformTypeIdentifiers
import LocalAuthentication
import Security

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds); w.rootViewController = AtlasController(); w.makeKeyAndVisible(); window = w; return true
    }
}
final class AtlasController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, UIDocumentPickerDelegate {
    private var web: WKWebView!
    private var youtubePanel: UIView?
    private var previousBrightness: CGFloat?
    private var client = MIDIClientRef(0), output = MIDIPortRef(0), input = MIDIPortRef(0)
    private var subscribed = Set<MIDIEndpointRef>()
    private var scanID: Int?
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = UIColor(red: 25/255, green: 31/255, blue: 43/255, alpha: 1)
        let config = WKWebViewConfiguration(); config.userContentController.add(self, name: "atlasMidi"); config.userContentController.add(self, name: "atlasYoutube"); config.userContentController.add(self, name: "atlasFiles"); config.userContentController.add(self, name: "atlasSpeech"); config.userContentController.add(self, name: "atlasAuth"); config.userContentController.add(self, name: "atlasTuner"); config.userContentController.add(self, name: "atlasScreen"); config.userContentController.add(self, name: "atlasWebRead")
        NotificationCenter.default.addObserver(self, selector: #selector(resetScreen), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screenActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        web = WKWebView(frame: .zero, configuration: config); web.allowsBackForwardNavigationGestures = true; web.navigationDelegate = self; web.uiDelegate = self; web.translatesAutoresizingMaskIntoConstraints = false; web.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(web); let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([web.topAnchor.constraint(equalTo:g.topAnchor),web.bottomAnchor.constraint(equalTo:g.bottomAnchor),web.leadingAnchor.constraint(equalTo:g.leadingAnchor),web.trailingAnchor.constraint(equalTo:g.trailingAnchor)])
        MIDIClientCreateWithBlock("Atlas" as CFString, &client) { [weak self] _ in DispatchQueue.main.async { self?.updateMIDITopology() } }
        if client != 0 {
            MIDIOutputPortCreate(client, "Atlas Out" as CFString, &output)
            MIDIInputPortCreateWithBlock(client, "Atlas In" as CFString, &input) { [weak self] packets, sourceRefCon in
                let sourceID = sourceRefCon.map { MIDIEndpointRef(truncatingIfNeeded: UInt(bitPattern: $0)) } ?? 0
                let sourceName = self?.endpointName(sourceID) ?? "MIDI giriş"
                var ptr = UnsafeRawPointer(packets).advanced(by: MemoryLayout<MIDIPacketList>.offset(of: \.packet)!).assumingMemoryBound(to: MIDIPacket.self)
                for _ in 0..<packets.pointee.numPackets {
                    let length = Int(ptr.pointee.length)
                    let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \.data)!
                    let dataPointer = UnsafeRawPointer(ptr).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
                    let bytes = Array(UnsafeBufferPointer(start: dataPointer, count: length))
                    DispatchQueue.main.async {
                        self?.emit("atlas-midi-input", ["bytes":bytes.map(Int.init), "sourceID":Int(sourceID), "sourceName":sourceName])
                    }
                    ptr = UnsafePointer(MIDIPacketNext(ptr))
                }
            }
            updateMIDITopology()
        }
        if let url = Bundle.main.url(forResource:"index",withExtension:"html",subdirectory:"Web") { web.loadFileURL(url, allowingReadAccessTo:url.deletingLastPathComponent()) }
    }
    private var exportURL: URL?
    private var engine = AVAudioEngine()
    private var speechTask: SFSpeechRecognitionTask?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var tapInstalled = false
    private var speechGeneration = 0
    func stopSpeech() {
        speechGeneration += 1
        engine.stop(); if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        speechRequest?.endAudio(); speechTask?.cancel(); speechTask = nil; speechRequest = nil; recognizer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    private func startTuner(_ token: Int) {
        stopSpeech(); let generation = speechGeneration
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self, generation == self.speechGeneration else { return }
                guard granted else { self.emit("atlas-tuner", ["token":token,"message":"Mikrofon izni kapalı."]); return }
                do {
                    let session = AVAudioSession.sharedInstance(); try session.setCategory(.record, mode: .measurement); try session.setActive(true)
                    let node = self.engine.inputNode; let format = node.outputFormat(forBus: 0)
                    guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain:"Tuner",code:1) }
                    node.installTap(onBus:0,bufferSize:4096,format:format) { [weak self] buffer,_ in
                        guard let samples = buffer.floatChannelData?[0] else { return }
                        let count = Int(buffer.frameLength), rate = format.sampleRate
                        let hi = min(Int(rate / 65), count / 2), lo = max(2,Int(rate / 450)), n = count - hi
                        guard hi > lo, n > 0 else { return }
                        var energy = 0.0; for i in 0..<n { let x = Double(samples[i]); energy += x*x }
                        var frequency = 0.0
                        if energy / Double(n) > 0.000025 {
                            var prev = 0.0, prev2 = 0.0
                            for lag in lo...hi {
                                var a = 0.0, b = 0.0, c = 0.0
                                for i in stride(from:0,to:n,by:2) { let x = Double(samples[i]), y = Double(samples[i+lag]); a += x*y; b += x*x; c += y*y }
                                let v = a / max(1e-12,sqrt(b*c))
                                if prev > 0.82 && prev > prev2 && prev > v { frequency = rate / Double(lag-1); break }
                                prev2 = prev; prev = v
                            }
                        }
                        DispatchQueue.main.async { guard let self = self, generation == self.speechGeneration else { return }; self.emit("atlas-tuner",["token":token,"frequency":frequency]) }
                    }; self.tapInstalled = true; self.engine.prepare(); try self.engine.start(); self.emit("atlas-tuner",["token":token,"message":"Bir gitar teline vurun."])
                } catch { self.stopSpeech(); self.emit("atlas-tuner",["token":token,"message":error.localizedDescription]) }
            }
        }
    }
    func startSpeech() {
        stopSpeech(); let generation = speechGeneration
        SFSpeechRecognizer.requestAuthorization { [weak self] authorization in
            DispatchQueue.main.async {
                guard let self = self, generation == self.speechGeneration else { return }
                guard authorization == .authorized else { self.emit("atlas-speech", ["message":"Konuşma tanıma izni gerekli. iPad Ayarlar → Deepertuar bölümünü kontrol edin."]); return }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard generation == self.speechGeneration else { return }
                        guard granted else { self.emit("atlas-speech", ["message":"Mikrofon izni kapalı. iPad Ayarlar → Deepertuar bölümünden açın."]); return }
                        self.recordSpeech(generation)
                    }
                }
            }
        }
    }
    func recordSpeech(_ generation: Int) {
        do {
            let session = AVAudioSession.sharedInstance(); try session.setCategory(.record, mode: .measurement, options: []); try session.setActive(true)
            guard let r = SFSpeechRecognizer(locale: Locale(identifier: "tr-TR")), r.isAvailable else { throw NSError(domain:"Speech",code:1,userInfo:[NSLocalizedDescriptionKey:"Türkçe konuşma tanıma şu an kullanılamıyor."]) }
            recognizer = r; let request = SFSpeechAudioBufferRecognitionRequest(); request.shouldReportPartialResults = true; speechRequest = request
            let node = engine.inputNode; let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain:"Speech",code:2,userInfo:[NSLocalizedDescriptionKey:"Mikrofon ses biçimi kullanılamıyor."]) }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }; tapInstalled = true
            engine.prepare(); try engine.start(); emit("atlas-speech",["message":"Dinleniyor…"])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self, generation == self.speechGeneration else { return }
                self.stopSpeech(); self.emit("atlas-speech", ["message":"Dinleme tamamlandı. Yeniden Dene"])
            }
            speechTask = r.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self = self, generation == self.speechGeneration else { return }
                    if let result = result { self.emit("atlas-speech",["text":result.bestTranscription.formattedString,"final":result.isFinal]); if result.isFinal { self.stopSpeech(); return } }
                    if let error = error { self.emit("atlas-speech",["message":error.localizedDescription]); self.stopSpeech() }
                }
            }
        } catch { emit("atlas-speech",["message":error.localizedDescription]); stopSpeech() }
    }
    private var passwordQuery: [String: Any] { [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"com.gitaratlasi.app.local", kSecAttrAccount as String:"sanchez"] }
    private func localPassword() throws -> String {
        var q = passwordQuery; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?; let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { try storePassword("1234"); return "1234" }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data:data,encoding:.utf8) else { throw NSError(domain:"Keychain",code:Int(status),userInfo:[NSLocalizedDescriptionKey:"Güvenli şifre okunamadı."]) }; return value
    }
    private func storePassword(_ value: String) throws {
        let data = Data(value.utf8); let q = passwordQuery
        var status = SecItemUpdate(q as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status == errSecItemNotFound { var item = q; item[kSecValueData as String] = data; item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly; status = SecItemAdd(item as CFDictionary,nil) }
        guard status == errSecSuccess else { throw NSError(domain:"Keychain",code:Int(status),userInfo:[NSLocalizedDescriptionKey:"Şifre güvenli alana kaydedilemedi."]) }
    }
    func auth(_ b:[String:Any]) {
        let action = b["action"] as? String ?? ""
        func reply(_ ok:Bool,_ message:String,_ password:String? = nil) { var d:[String:Any] = ["action":action,"ok":ok,"message":message]; if let password = password { d["password"] = password }; emit("atlas-auth",d) }
        do {
            if action == "login" { let password = try localPassword(); let ok = b["user"] as? String == "sanchez" && b["password"] as? String == password; reply(ok,ok ? "Giriş başarılı." : "Kullanıcı adı veya şifre hatalı."); return }
            guard action == "reveal" || action == "change" else { return }
            if action == "change" { let password = try localPassword(); guard b["old"] as? String == password, let new = b["password"] as? String, !new.isEmpty else { reply(false,"Eski şifre yanlış veya yeni şifre boş."); return } }
            let context = LAContext(); var error: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication,error:&error) else { reply(false,error?.localizedDescription ?? "Cihaz parolası gerekli."); return }
            context.evaluatePolicy(.deviceOwnerAuthentication,localizedReason:"Deepertuar hesap bilgilerini doğrulayın.") { [weak self] ok,error in
                DispatchQueue.main.async { guard let self = self else { return }; guard ok else { reply(false,error?.localizedDescription ?? "Doğrulama başarısız."); return }; do { if action == "reveal" { reply(true,"Kimlik doğrulandı.",try self.localPassword()) } else { let current = try self.localPassword(); guard b["old"] as? String == current, let new = b["password"] as? String, !new.isEmpty else { reply(false,"Şifre değiştirilemedi."); return }; try self.storePassword(new); reply(true,"Şifre değiştirildi.") } } catch { reply(false,error.localizedDescription) } }
            }
        } catch { reply(false,error.localizedDescription) }
    }
    func files(_ body: [String:Any]) {
        guard presentedViewController == nil else { emit("atlas-files-status",["message":"Başka bir pencere açık."]); return }
        if body["action"] as? String == "export", let text = body["text"] as? String {
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                let name = URL(fileURLWithPath:body["name"] as? String ?? "Deepertuar.json").lastPathComponent
                let url = dir.appendingPathComponent(name); try text.write(to:url,atomically:true,encoding:.utf8); exportURL = url
                let picker = UIDocumentPickerViewController(forExporting:[url],asCopy:true); picker.delegate = self; present(picker,animated:true)
            } catch { emit("atlas-files-status",["message":error.localizedDescription]) }
        } else if body["action"] as? String == "import" {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes:[.item],asCopy:true); picker.delegate = self; present(picker,animated:true)
        }
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let source = exportURL { exportURL = nil; let name = urls.first?.lastPathComponent ?? source.lastPathComponent; emit("atlas-files-status",["message":"Dosya seçici kaydı tamamladı: \(name)"]); DispatchQueue.main.asyncAfter(deadline:.now()+60) { try? FileManager.default.removeItem(at:source.deletingLastPathComponent()) }; return }
        guard let url = urls.first else { return }; let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        do { let text = try String(contentsOf:url,encoding:.utf8); DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { [weak self] in self?.emit("atlas-files-import",["text":text]) } } catch { emit("atlas-files-status",["message":error.localizedDescription]) }
    }
    func cleanupExport() { if let url = exportURL { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }; exportURL = nil }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { cleanupExport(); emit("atlas-files-status",["message":"Dosya seçimi iptal edildi."]) }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title:"Deepertuar",message:message,preferredStyle:.alert); alert.addAction(UIAlertAction(title:"Vazgeç",style:.cancel){_ in completionHandler(false)}); alert.addAction(UIAlertAction(title:"Onayla",style:.default){_ in completionHandler(true)}); if presentedViewController == nil { present(alert,animated:true) } else { completionHandler(false) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title:"Deepertuar",message:message,preferredStyle:.alert); alert.addAction(UIAlertAction(title:"Tamam",style:.default){_ in completionHandler()}); if presentedViewController == nil { present(alert,animated:true) } else { completionHandler() }
    }
    private func endpointName(_ endpoint: MIDIEndpointRef) -> String {
        guard endpoint != 0 else { return "MIDI giriş" }
        var value: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &value)
        return value?.takeRetainedValue() as String? ?? "MIDI \(endpoint)"
    }
    func syncInputs() {
        guard input != 0 else { return }
        let current = Set((0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.filter { $0 != 0 })
        for e in subscribed.subtracting(current) { MIDIPortDisconnectSource(input,e); subscribed.remove(e) }
        for e in current.subtracting(subscribed) {
            let ref = UnsafeMutableRawPointer(bitPattern: UInt(e))
            if MIDIPortConnectSource(input,e,ref) == noErr { subscribed.insert(e) }
        }
    }
    private var lastMIDITopology: [String] = []
    private func updateMIDITopology() {
        syncInputs()
        let snapshot = endpoints().map { "out:\($0["id"] ?? ""):\($0["name"] ?? "")" }
            + sourceEndpoints().map { "in:\($0["id"] ?? ""):\($0["name"] ?? ""):\($0["subscribed"] ?? false)" }
        let sorted = snapshot.sorted()
        guard sorted != lastMIDITopology else { return }
        lastMIDITopology = sorted
        emit("atlas-midi-change", [:])
    }
    func endpoints() -> [[String:Any]] {
        (0..<MIDIGetNumberOfDestinations()).compactMap { i in
            let e = MIDIGetDestination(i); guard e != 0 else { return nil }
            return ["id":String(e),"name":endpointName(e)]
        }
    }
    func sourceEndpoints() -> [[String:Any]] {
        (0..<MIDIGetNumberOfSources()).compactMap { i in
            let e = MIDIGetSource(i); guard e != 0 else { return nil }
            return ["id":String(e),"name":endpointName(e),"subscribed":subscribed.contains(e)]
        }
    }
    private func transmit(_ bytes: [UInt8], to endpoint: MIDIEndpointRef) -> OSStatus {
        var list = MIDIPacketList()
        return withUnsafeMutablePointer(to: &list) { pointer -> OSStatus in
            let packet = MIDIPacketListInit(pointer)
            return bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress,
                      MIDIPacketListAdd(pointer, MemoryLayout<MIDIPacketList>.size, packet, 0, buffer.count, base) != nil else { return -1 }
                return MIDISend(output, endpoint, pointer)
            }
        }
    }
    func emit(_ name:String,_ detail:[String:Any]) { guard let data = try? JSONSerialization.data(withJSONObject:detail), let json = String(data:data,encoding:.utf8) else{return}; web?.evaluateJavaScript("window.dispatchEvent(new CustomEvent('\(name)',{detail:\(json)}))") }
    func reply(_ id:Int,_ value:[String:Any] = [:],error:String? = nil) { var d = value; d["id"] = id; if let error = error { d["error"] = error }; emit("atlas-midi-reply",d) }
    @objc func finishScan() { dismiss(animated:true) { [weak self] in guard let self = self, let id = self.scanID else{return}; self.scanID=nil; self.updateMIDITopology(); self.reply(id) } }
    @objc private func resetScreen() { UIApplication.shared.isIdleTimerDisabled = false; if let b = previousBrightness { UIScreen.main.brightness = b; previousBrightness = nil } }
    @objc private func screenActive() { updateMIDITopology(); web?.evaluateJavaScript("window.dispatchEvent(new Event('dee-screen-active'))", completionHandler: nil) }
    @objc private func closeYoutube() { youtubePanel?.removeFromSuperview(); youtubePanel = nil }
    private func webRead(_ body: [String:Any]) {
        guard let id = body["id"] as? String, let raw = body["url"] as? String, let url = URL(string:raw), url.scheme == "https", url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false; config.urlCache = nil
        let session = URLSession(configuration:config)
        session.dataTask(with:url) { [weak self] data,response,error in
            defer { session.finishTasksAndInvalidate() }
            var result: [String:Any] = ["id":id,"error":"Sayfa okunamadı veya erişim kısıtlı."]
            if let r = response as? HTTPURLResponse, (200...299).contains(r.statusCode), let final = r.url, final.scheme == "https", final.host?.replacingOccurrences(of:"www.",with:"") == host.replacingOccurrences(of:"www.",with:""), let data = data, data.count <= 3000000, let html = String(data:data,encoding:.utf8) {
                result = ["id":id,"html":html,"url":final.absoluteString]
            }
            DispatchQueue.main.async { self?.emit("atlas-web-read",result) }
        }.resume()
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "atlasWebRead" { if message.frameInfo.isMainFrame, let body = message.body as? [String:Any] { webRead(body) }; return }
        if message.name == "atlasScreen" { if message.frameInfo.isMainFrame, let b = message.body as? [String:Any], let value = b["brightness"] as? Double, UIApplication.shared.applicationState == .active { if previousBrightness == nil { previousBrightness = UIScreen.main.brightness }; UIScreen.main.brightness = CGFloat(max(0.05,min(1,value))) }; if message.frameInfo.isMainFrame, let b = message.body as? [String:Any], let enabled = b["enabled"] as? Bool { UIApplication.shared.isIdleTimerDisabled = enabled && UIApplication.shared.applicationState == .active }; return }
        if message.name == "atlasTuner" { guard message.frameInfo.isMainFrame, let body = message.body as? [String:Any] else { return }; if body["action"] as? String == "start", let token = body["token"] as? Int { startTuner(token) } else { stopSpeech() }; return }
        if message.name == "atlasAuth" { guard message.frameInfo.isMainFrame, let body = message.body as? [String:Any] else { return }; auth(body); return }
        if message.name == "atlasFiles" || message.name == "atlasSpeech" {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String:Any] else { return }
            if message.name == "atlasFiles" { files(body) } else if body["action"] as? String == "start" { startSpeech() } else { stopSpeech() }; return
        }
        if message.name == "atlasYoutube" {
            guard message.frameInfo.isMainFrame, presentedViewController == nil,
                  let body = message.body as? [String:Any], body["action"] as? String == "open",
                  let url = URL(string: "https://m.youtube.com/") else { return }
            closeYoutube()
            let panel = UIView(); panel.backgroundColor = .systemBackground; panel.translatesAutoresizingMaskIntoConstraints = false
            let back = UIButton(type: .system); back.setTitle("‹ Geri", for: .normal); back.addTarget(self, action: #selector(closeYoutube), for: .touchUpInside); back.translatesAutoresizingMaskIntoConstraints = false
            let browser = WKWebView(frame: .zero); browser.translatesAutoresizingMaskIntoConstraints = false; browser.allowsBackForwardNavigationGestures = true
            view.addSubview(panel); panel.addSubview(back); panel.addSubview(browser); youtubePanel = panel
            let g = view.safeAreaLayoutGuide
            NSLayoutConstraint.activate([panel.topAnchor.constraint(equalTo:g.topAnchor,constant:48),panel.bottomAnchor.constraint(equalTo:g.bottomAnchor),panel.leadingAnchor.constraint(equalTo:g.leadingAnchor),panel.trailingAnchor.constraint(equalTo:g.trailingAnchor),back.topAnchor.constraint(equalTo:panel.topAnchor),back.leadingAnchor.constraint(equalTo:panel.leadingAnchor,constant:12),back.heightAnchor.constraint(equalToConstant:44),browser.topAnchor.constraint(equalTo:back.bottomAnchor),browser.bottomAnchor.constraint(equalTo:panel.bottomAnchor),browser.leadingAnchor.constraint(equalTo:panel.leadingAnchor),browser.trailingAnchor.constraint(equalTo:panel.trailingAnchor)])
            browser.load(URLRequest(url:url))
            return
        }
        guard message.frameInfo.isMainFrame, let b = message.body as? [String:Any], let id = b["id"] as? Int, let action = b["action"] as? String else{return}
        switch action {
        case "scan":
            guard presentedViewController == nil else { reply(id,error:"Tarama zaten açık."); return }
            scanID=id; let picker=CABTMIDICentralViewController(); let container=UIViewController(); container.view.backgroundColor = .systemBackground
            container.addChild(picker); picker.view.translatesAutoresizingMaskIntoConstraints=false; container.view.addSubview(picker.view); picker.didMove(toParent:container)
            let done=UIButton(type:.system); done.setTitle("Bitti",for:.normal); done.addTarget(self,action:#selector(finishScan),for:.touchUpInside); done.translatesAutoresizingMaskIntoConstraints=false; container.view.addSubview(done)
            let g=container.view.safeAreaLayoutGuide; NSLayoutConstraint.activate([done.topAnchor.constraint(equalTo:g.topAnchor),done.trailingAnchor.constraint(equalTo:g.trailingAnchor,constant:-16),done.heightAnchor.constraint(equalToConstant:48),picker.view.topAnchor.constraint(equalTo:done.bottomAnchor),picker.view.bottomAnchor.constraint(equalTo:g.bottomAnchor),picker.view.leadingAnchor.constraint(equalTo:g.leadingAnchor),picker.view.trailingAnchor.constraint(equalTo:g.trailingAnchor)])
            container.modalPresentationStyle = .fullScreen; present(container,animated:true)
        case "list": syncInputs(); reply(id,["ports":endpoints(),"sources":sourceEndpoints()])
        case "send":
            guard output != 0, let ep=b["port"] as? String, let e=UInt32(ep), endpoints().contains(where:{($0["id"] as? String)==ep}), let raw=b["bytes"] as? [Int], (2...3).contains(raw.count), raw.allSatisfy({(0...255).contains($0)}), (0xB0...0xCF).contains(raw[0]), raw.dropFirst().allSatisfy({$0<128}) else { reply(id,error:"Geçerli MIDI çıkışı veya komutu yok."); return }
            let result = transmit(raw.map(UInt8.init), to: e)
            if result == noErr { reply(id) } else { reply(id,error:"CoreMIDI hatası: \(result)") }
        case "sendSysEx":
            syncInputs()
            guard output != 0, let ep=b["port"] as? String, let e=UInt32(ep), endpoints().contains(where:{($0["id"] as? String)==ep}), let raw=b["bytes"] as? [Int], (8...256).contains(raw.count), raw.first == 0xF0, raw.last == 0xF7, raw.dropFirst().dropLast().allSatisfy({(0...127).contains($0)}) else { reply(id,error:"Geçerli SysEx çıkışı veya mesajı yok."); return }
            let result = transmit(raw.map(UInt8.init), to: e)
            if result == noErr { reply(id) } else { reply(id,error:"SysEx CoreMIDI hatası: \(result)") }
        default: reply(id,error:"Bilinmeyen işlem")
        }
    }
    func webView(_ webView:WKWebView, decidePolicyFor navigationAction:WKNavigationAction, decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
        if let u=navigationAction.request.url, ["http","https"].contains(u.scheme ?? "") { UIApplication.shared.open(u); decisionHandler(.cancel) } else { decisionHandler(.allow) }
    }
}
