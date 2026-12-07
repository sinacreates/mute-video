import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

// Mute Video: drop a video to remove its sound, save its sound as an MP3, or crop the picture.
// The original file is never changed.

// MARK: - Saved data (one file: state.json). Backup = a zip holding that file.

struct HistoryEntry: Codable, Identifiable {
    var id = UUID()
    var source: String
    var output: String
    var date: Date
}

struct StoredState: Codable {
    var version: Int = 1
    var outputFolderPath: String? = nil
    var history: [HistoryEntry] = []
}

enum Store {
    // MUTE_DATA_DIR lets a test run use another folder instead of the real data.
    static var dir: URL {
        if let custom = ProcessInfo.processInfo.environment["MUTE_DATA_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("io.github.sinacreates.mutevideo", isDirectory: true)
    }

    static var file: URL { dir.appendingPathComponent("state.json") }

    static func decode(_ data: Data) throws -> StoredState {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(StoredState.self, from: data)
    }

    static func load() -> StoredState {
        guard let data = try? Data(contentsOf: file) else { return StoredState() }
        return (try? decode(data)) ?? StoredState()
    }

    static func save(_ state: StoredState) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(state).write(to: file, options: .atomic)
    }
}

// MARK: - The three jobs

struct JobError: LocalizedError {
    let why: String
    var errorDescription: String? { why }
}

func uniqueURL(folder: URL, base: String, ext: String) -> URL {
    var n = 0
    while true {
        let name = n == 0 ? "\(base).\(ext)" : "\(base) \(n + 1).\(ext)"
        let url = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) { return url }
        n += 1
    }
}

func finishExport(_ exporter: AVAssetExportSession) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        exporter.exportAsynchronously { cont.resume() }
    }
}

/// Copies only the video track (no re-encode, so it is fast and keeps the quality).
func muteVideo(source: URL, folder: URL, baseName: String) async throws -> URL {
    let asset = AVURLAsset(url: source)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw JobError(why: "No video picture found in this file")
    }
    let range = try await track.load(.timeRange)
    let transform = try await track.load(.preferredTransform)

    var lastError = "Export failed"
    for (fileType, ext) in [(AVFileType.mp4, "mp4"), (AVFileType.mov, "mov")] {
        let comp = AVMutableComposition()
        guard let out = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw JobError(why: "Could not create the video track")
        }
        try out.insertTimeRange(range, of: track, at: .zero)
        out.preferredTransform = transform

        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(fileType) else { continue }

        let dest = uniqueURL(folder: folder, base: baseName, ext: ext)
        exporter.outputURL = dest
        exporter.outputFileType = fileType
        await finishExport(exporter)
        if exporter.status == .completed { return dest }
        lastError = exporter.error?.localizedDescription ?? lastError
        try? FileManager.default.removeItem(at: dest)
    }
    throw JobError(why: lastError)
}

func findFFmpeg() -> String? {
    ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
}

func runTool(_ path: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let errPipe = Pipe()
    p.standardError = errPipe
    p.standardOutput = FileHandle.nullDevice
    try p.run()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        throw JobError(why: msg.isEmpty ? "\(path) failed" : msg)
    }
}

/// Saves the sound of a video as an MP3 (needs ffmpeg).
func extractMP3(source: URL, folder: URL, baseName: String) async throws -> URL {
    guard let ffmpeg = findFFmpeg() else {
        throw JobError(why: "MP3 needs ffmpeg. In Terminal, run: brew install ffmpeg")
    }
    let audio = try await AVURLAsset(url: source).loadTracks(withMediaType: .audio)
    if audio.isEmpty { throw JobError(why: "This file has no sound to save") }
    let dest = uniqueURL(folder: folder, base: baseName, ext: "mp3")
    do {
        try await Task.detached {
            try runTool(ffmpeg, ["-nostdin", "-loglevel", "error", "-i", source.path,
                                 "-vn", "-map", "0:a:0", "-c:a", "libmp3lame", "-q:a", "2", dest.path])
        }.value
    } catch {
        try? FileManager.default.removeItem(at: dest)
        throw error
    }
    return dest
}

/// The picture size as you see it (phone videos are often stored sideways).
func orientedRect(_ track: AVAssetTrack) async throws -> (CGRect, CGAffineTransform) {
    let size = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    return (CGRect(origin: .zero, size: size).applying(transform), transform)
}

/// Saves a copy showing only `crop` (fractions 0...1 of the picture, from the top left). Sound is kept.
func cropVideo(source: URL, folder: URL, baseName: String, crop: CGRect) async throws -> URL {
    let asset = AVURLAsset(url: source)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw JobError(why: "No video picture found in this file")
    }
    let (rect, transform) = try await orientedRect(track)
    let duration = try await asset.load(.duration)
    let fps = try await track.load(.nominalFrameRate)

    func even(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded(.down) * 2) }
    let size = CGSize(width: even(crop.width * rect.width), height: even(crop.height * rect.height))

    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    let move = CGAffineTransform(translationX: -rect.minX - (crop.minX * rect.width).rounded(),
                                 y: -rect.minY - (crop.minY * rect.height).rounded())
    layer.setTransform(transform.concatenating(move), at: .zero)

    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
    instruction.layerInstructions = [layer]

    let composition = AVMutableVideoComposition()
    composition.renderSize = size
    composition.frameDuration = CMTime(value: 1000, timescale: CMTimeScale((fps > 0 ? fps : 30) * 1000))
    composition.instructions = [instruction]

    guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
        throw JobError(why: "This video cannot be exported")
    }
    let dest = uniqueURL(folder: folder, base: baseName, ext: "mp4")
    exporter.outputURL = dest
    exporter.outputFileType = .mp4
    exporter.videoComposition = composition
    await finishExport(exporter)
    if exporter.status == .completed { return dest }
    try? FileManager.default.removeItem(at: dest)
    throw JobError(why: exporter.error?.localizedDescription ?? "Export failed")
}

/// One still frame, used as the picture you draw the crop box on.
func previewFrame(_ source: URL) async throws -> NSImage {
    let asset = AVURLAsset(url: source)
    let duration = try await asset.load(.duration)
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1600, height: 1600)
    let at = CMTime(seconds: min(1, duration.seconds / 2), preferredTimescale: 600)
    let image = try await gen.image(at: at).image
    return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
}

/// Collects files dragged from Finder.
func loadDroppedURLs(_ providers: [NSItemProvider], done: @escaping ([URL]) -> Void) {
    let group = DispatchGroup()
    let lock = NSLock()
    var urls: [URL] = []
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                lock.lock(); urls.append(url); lock.unlock()
            }
            group.leave()
        }
    }
    group.notify(queue: .main) { done(urls) }
}

// MARK: - App model

enum Mode: String, CaseIterable, Identifiable {
    case mute = "Mute"
    case mp3 = "MP3"
    case crop = "Crop"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .mute: return "speaker.slash"
        case .mp3: return "music.note"
        case .crop: return "crop"
        }
    }
    var title: String {
        switch self {
        case .mute: return "Drop here to mute"
        case .mp3: return "Drop here to get an MP3"
        case .crop: return "Crop a video"
        }
    }
    var hint: String {
        switch self {
        case .mute: return "Saves a silent copy. The original stays as it is."
        case .mp3: return "Saves an MP3. The original stays as it is."
        case .crop: return "Choose the area, then save a cropped copy."
        }
    }
}

struct Job: Identifiable {
    enum State { case waiting, working, done, failed }
    let id = UUID()
    let source: URL
    let mode: Mode
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var state: State = .waiting
    var note = "Waiting"
    var output: URL? = nil
}

struct CropDraft {
    let source: URL
    let image: NSImage
    var rect = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
    var shape: CropShape = .free
}

enum CropShape: String, CaseIterable, Identifiable {
    case free = "Free", tall = "9:16", portrait = "4:5", square = "1:1", wide = "16:9"
    var id: String { rawValue }
    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .tall: return 9.0 / 16.0
        case .portrait: return 4.0 / 5.0
        case .square: return 1
        case .wide: return 16.0 / 9.0
        }
    }
    /// The biggest centred box of this shape inside a picture of this size, as fractions.
    func box(in size: CGSize) -> CGRect {
        guard let r = ratio else { return CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8) }
        let pic = size.width / size.height
        let w = r < pic ? r / pic : 1
        let h = r < pic ? 1 : pic / r
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var jobs: [Job] = []
    @Published var draft: CropDraft?
    @Published var outputFolder: URL?
    @Published var history: [HistoryEntry] = []
    @Published var message: String?

    private var running = false
    private var cropQueue: [URL] = []

    init() {
        let s = Store.load()
        outputFolder = s.outputFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        history = s.history
    }

    private func persist() {
        do {
            try Store.save(StoredState(outputFolderPath: outputFolder?.path, history: history))
        } catch {
            message = "Could not save settings: \(error.localizedDescription)"
        }
    }

    func setOutputFolder(_ url: URL?) {
        outputFolder = url
        persist()
    }

    func add(_ urls: [URL], as mode: Mode = .mute) {
        message = nil
        let files = urls.filter { $0.isFileURL }
        if mode == .crop {
            cropQueue += files
            openNextCrop()
        } else {
            jobs += files.map { Job(source: $0, mode: mode) }
            runNext()
        }
    }

    func choose(_ mode: Mode) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        if p.runModal() == .OK { add(p.urls, as: mode) }
    }

    func openNextCrop() {
        guard draft == nil, !cropQueue.isEmpty else { return }
        let url = cropQueue.removeFirst()
        Task {
            do {
                draft = CropDraft(source: url, image: try await previewFrame(url))
            } catch {
                message = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
                openNextCrop()
            }
        }
    }

    func saveCrop() {
        guard let d = draft else { return }
        jobs.append(Job(source: d.source, mode: .crop, crop: d.rect))
        draft = nil
        runNext()
        openNextCrop()
    }

    func cancelCrop() {
        draft = nil
        openNextCrop()
    }

    private func runNext() {
        guard !running, let i = jobs.firstIndex(where: { $0.state == .waiting }) else { return }
        running = true
        jobs[i].state = .working
        jobs[i].note = jobs[i].mode == .mute ? "Removing sound…" : jobs[i].mode == .mp3 ? "Making MP3…" : "Cropping…"
        let job = jobs[i]
        Task {
            let folder = outputFolder ?? job.source.deletingLastPathComponent()
            let name = job.source.deletingPathExtension().lastPathComponent
            do {
                let out: URL
                switch job.mode {
                case .mute: out = try await muteVideo(source: job.source, folder: folder, baseName: name + " (no sound)")
                case .mp3: out = try await extractMP3(source: job.source, folder: folder, baseName: name)
                case .crop: out = try await cropVideo(source: job.source, folder: folder, baseName: name + " (cropped)", crop: job.crop)
                }
                finish(job.id, .done, out.lastPathComponent, out)
                history.insert(HistoryEntry(source: job.source.path, output: out.path, date: Date()), at: 0)
                persist()
            } catch {
                finish(job.id, .failed, error.localizedDescription, nil)
            }
            running = false
            runNext()
        }
    }

    private func finish(_ id: UUID, _ state: Job.State, _ note: String, _ output: URL?) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = state
        jobs[i].note = note
        jobs[i].output = output
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .done || $0.state == .failed }
    }

    func backup() {
        let panel = NSSavePanel()
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
        panel.nameFieldStringValue = "Mute Video backup \(stamp).zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            persist()
            try? FileManager.default.removeItem(at: dest)
            try runTool("/usr/bin/zip", ["-j", "-q", dest.path, Store.file.path])
            message = "Backup saved"
        } catch {
            message = "Backup failed: \(error.localizedDescription)"
        }
    }

    func restore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.message = "Choose a backup. It replaces your save folder and history."
        panel.prompt = "Restore"
        guard panel.runModal() == .OK, let src = panel.url else { return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mv-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            try runTool("/usr/bin/unzip", ["-q", "-o", src.path, "state.json", "-d", tmp.path])
            let restored = try Store.decode(Data(contentsOf: tmp.appendingPathComponent("state.json")))
            outputFolder = restored.outputFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            history = restored.history
            persist()
            message = "Backup restored"
        } catch {
            message = "That is not a Mute Video backup"
        }
    }
}

// MARK: - Views

struct DropArea: View {
    @ObservedObject var model: AppModel
    let mode: Mode
    let compact: Bool
    @State private var targeted = false

    var body: some View {
        // Crop is the occasional job, so it is always a slim row.
        let slim = compact || mode == .crop
        let layout = slim ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 6))
        layout {
            Image(systemName: mode.icon)
                .font(.system(size: slim ? 17 : 28))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                .frame(width: slim ? 24 : nil)
            VStack(alignment: slim ? .leading : .center, spacing: 2) {
                Text(mode.title).font(.system(size: slim ? 13 : 15, weight: .semibold))
                if mode != .crop {
                    Text(mode.hint).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            if slim { Spacer(minLength: 8) }
            Button("Choose…") { model.choose(mode) }
                .controlSize(slim ? .small : .regular)
                .padding(.top, slim ? 0 : 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, mode == .crop ? 9 : 12)
        .frame(maxWidth: .infinity, minHeight: mode == .crop ? nil : slim ? 62 : 118,
               maxHeight: slim ? nil : .infinity)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(targeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(targeted ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: 1))
        .contentShape(Rectangle())
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            loadDroppedURLs(providers) { model.add($0, as: mode) }
            return true
        }
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack(spacing: 10) {
            Group {
                switch job.state {
                case .working: ProgressView().controlSize(.small)
                case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                default: Image(systemName: job.mode.icon).foregroundStyle(.secondary)
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(job.source.lastPathComponent).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                Text(job.note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(job.state == .failed ? Color.red : Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if let out = job.output {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([out]) }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .help(job.output?.path ?? job.note)
    }
}

/// The video frame with a box you can move and resize.
struct CropCanvas: View {
    @Binding var draft: CropDraft
    @State private var start: CGRect?

    var body: some View {
        GeometryReader { geo in
            let img = draft.image.size
            let scale = min(geo.size.width / img.width, geo.size.height / img.height)
            let shown = CGSize(width: img.width * scale, height: img.height * scale)
            let box = CGRect(x: draft.rect.minX * shown.width, y: draft.rect.minY * shown.height,
                             width: draft.rect.width * shown.width, height: draft.rect.height * shown.height)
            ZStack(alignment: .topLeading) {
                Image(nsImage: draft.image).resizable().frame(width: shown.width, height: shown.height)
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: shown))
                    p.addRect(box)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .overlay(Rectangle().strokeBorder(Color.white, lineWidth: 1.5))
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
                    .gesture(drag(shown) { r, dx, dy in
                        r.offsetBy(dx: min(max(dx, -r.minX), 1 - r.maxX), dy: min(max(dy, -r.minY), 1 - r.maxY))
                    })
                ForEach(0..<4, id: \.self) { corner in
                    let left = corner % 2 == 0, top = corner < 2
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.blue, lineWidth: 2))
                        .frame(width: 13, height: 13)
                        .padding(6)
                        .contentShape(Rectangle())
                        .position(x: left ? box.minX : box.maxX, y: top ? box.minY : box.maxY)
                        .gesture(drag(shown) { r, dx, dy in resize(r, dx, dy, left: left, top: top) })
                }
            }
            .frame(width: shown.width, height: shown.height)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .padding(8)
    }

    private func drag(_ shown: CGSize, _ change: @escaping (CGRect, CGFloat, CGFloat) -> CGRect) -> some Gesture {
        DragGesture(coordinateSpace: .global)
            .onChanged { g in
                let r = start ?? draft.rect
                start = r
                draft.rect = change(r, g.translation.width / shown.width, g.translation.height / shown.height)
            }
            .onEnded { _ in start = nil }
    }

    /// Resizes from one corner while the opposite corner stays put.
    private func resize(_ r: CGRect, _ dx: CGFloat, _ dy: CGFloat, left: Bool, top: Bool) -> CGRect {
        let anchorX = left ? r.maxX : r.minX
        let anchorY = top ? r.maxY : r.minY
        let maxW = left ? anchorX : 1 - anchorX
        let maxH = top ? anchorY : 1 - anchorY
        var w = min(max(r.width + (left ? -dx : dx), 0.08), maxW)
        var h = min(max(r.height + (top ? -dy : dy), 0.08), maxH)
        if let ratio = draft.shape.ratio {
            // width / height in fractions that gives the wanted shape in pixels
            let k = ratio / (draft.image.size.width / draft.image.size.height)
            h = w / k
            if h > maxH { h = maxH; w = h * k }
        }
        return CGRect(x: left ? anchorX - w : anchorX, y: top ? anchorY - h : anchorY, width: w, height: h)
    }
}

struct CropEditor: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let draft = model.draft {
            VStack(spacing: 10) {
                CropCanvas(draft: Binding(get: { model.draft ?? draft }, set: { model.draft = $0 }))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.85)))
                Picker("Shape", selection: Binding(
                    get: { model.draft?.shape ?? .free },
                    set: { shape in
                        model.draft?.shape = shape
                        model.draft?.rect = shape.box(in: draft.image.size)
                    })) {
                    ForEach(CropShape.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                HStack {
                    Text("\(Int(draft.rect.width * draft.image.size.width)) × \(Int(draft.rect.height * draft.image.size.height))")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Approximate size of the cropped picture")
                    Spacer()
                    Button("Cancel") { model.cancelCrop() }.keyboardShortcut(.cancelAction)
                    Button("Save cropped copy") { model.saveCrop() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        VStack(spacing: 10) {
            if model.draft != nil {
                CropEditor(model: model)
            } else {
                DropArea(model: model, mode: .mute, compact: !model.jobs.isEmpty)
                DropArea(model: model, mode: .mp3, compact: !model.jobs.isEmpty)
                DropArea(model: model, mode: .crop, compact: true)
                if !model.jobs.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(model.jobs.reversed()) { job in
                                JobRow(job: job)
                                Divider()
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
                }
                footer
            }
        }
        .padding(12)
        .frame(minWidth: 420, minHeight: 400)
        .tint(.blue)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Next to the original video") { model.setOutputFolder(nil) }
                Button("Choose a folder…") {
                    let p = NSOpenPanel()
                    p.canChooseFiles = false
                    p.canChooseDirectories = true
                    p.canCreateDirectories = true
                    if p.runModal() == .OK { model.setOutputFolder(p.url) }
                }
            } label: {
                Label(model.outputFolder?.lastPathComponent ?? "Next to the original", systemImage: "folder")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Where new files are saved")

            if let m = model.message {
                Text(m).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2).help(m)
            }
            Spacer(minLength: 4)
            if model.jobs.contains(where: { $0.state == .done || $0.state == .failed }) {
                Button("Clear list") { model.clearFinished() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Menu {
                Button("Back up…") { model.backup() }
                Button("Restore…") { model.restore() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Backup and restore")
        }
        .font(.system(size: 12))
    }
}

// MARK: - App

// Receives files from "Open With" and from the Dock icon.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.shared.add(urls) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in await Checks.runIfAsked() }
    }
}

/// `--selftest <video> <folder>` runs all three jobs. `--snapshot <png> <drop|list|crop> <video>` saves a picture of the window.
@MainActor
enum Checks {
    static func runIfAsked() async {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--selftest" {
            let video = URL(fileURLWithPath: args[2]), folder = URL(fileURLWithPath: args[3], isDirectory: true)
            do {
                print("mute:", try await muteVideo(source: video, folder: folder, baseName: "muted").path)
                print("mp3:", try await extractMP3(source: video, folder: folder, baseName: "sound").path)
                let crop = CropShape.square.box(in: try await previewFrame(video).size)
                print("crop:", try await cropVideo(source: video, folder: folder, baseName: "cropped", crop: crop).path)
                exit(0)
            } catch {
                print("FAIL:", error.localizedDescription)
                exit(1)
            }
        }
        if args.count == 5, args[1] == "--snapshot" {
            let model = AppModel.shared
            let video = URL(fileURLWithPath: args[4])
            if args[3] == "list" {
                model.jobs = [
                    Job(source: URL(fileURLWithPath: "/tmp/Interview take 3.mov"), mode: .mp3, state: .done,
                        note: "Interview take 3.mp3", output: video),
                    Job(source: URL(fileURLWithPath: "/tmp/Beach walk.mp4"), mode: .mute, state: .done,
                        note: "Beach walk (no sound).mp4", output: video),
                ]
            }
            if args[3] == "crop" {
                if let image = try? await previewFrame(video) {
                    var d = CropDraft(source: video, image: image)
                    d.shape = .square
                    d.rect = d.shape.box(in: image.size)
                    model.draft = d
                }
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Mute Video"
            window.contentViewController = NSHostingController(rootView: ContentView())
            window.setContentSize(NSSize(width: 440, height: 520))
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let view = window.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[2]))
            }
            exit(0)
        }
    }
}

@main
struct MuteVideoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("Mute Video") {
            ContentView()
        }
        .defaultSize(width: 440, height: 520)
    }
}
