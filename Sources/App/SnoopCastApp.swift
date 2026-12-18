import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct SnoopCastApp: App {
    @StateObject private var cast = CastManager.shared
    @StateObject private var library = Library()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(cast)
                .environmentObject(library)
                .onOpenURL { library.open(fileURL: $0) }   // shared or "Open in SnoopCast"
        }
    }
}

/// Picks what to cast and probes it.
@MainActor
final class Library: ObservableObject {
    @Published var pending: CastMedia?       // shown in the cast setup sheet
    @Published var probing = false
    @Published var error: String?
    @Published var recentLinks: [String] = UserDefaults.standard.stringArray(forKey: "recentLinks") ?? []

    func open(fileURL url: URL) {
        let title = url.deletingPathExtension().lastPathComponent
        Task { await load(CastMedia(title: title, source: .file(url))) }
    }

    func open(link text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        guard let url = URL(string: s), url.scheme?.hasPrefix("http") == true else { error = "That isn't a web address."; return }
        recentLinks.removeAll { $0 == url.absoluteString }
        recentLinks.insert(url.absoluteString, at: 0)
        recentLinks = Array(recentLinks.prefix(10))
        UserDefaults.standard.set(recentLinks, forKey: "recentLinks")
        let title = url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? url.host ?? "Video"
        Task { await load(CastMedia(title: title, source: .web(url, headers: [:]))) }
    }

    private func load(_ media: CastMedia) async {
        probing = true
        defer { probing = false }
        var m = media
        var scoped = false
        if case .file(let url) = media.source { scoped = url.startAccessingSecurityScopedResource() }
        m.probe = await Probe.run(m.input, headers: m.headerString)
        if scoped, case .file(let url) = media.source { url.stopAccessingSecurityScopedResource() }
        guard m.probe != nil else {
            error = "SnoopCast couldn't read \(media.title). Is it a video or audio file?"
            return
        }
        pending = m
    }
}

/// A video picked from Photos, copied to a temporary file.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Photos", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent(received.file.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

struct HomeView: View {
    @EnvironmentObject var cast: CastManager
    @EnvironmentObject var library: Library
    @State private var importing = false
    @State private var photo: PhotosPickerItem?
    @State private var choosingTV = false
    @State private var showingRemote = false
    @State private var linkText = ""
    @State private var askingLink = false

    var body: some View {
        NavigationStack {
            List {
                Section { tvCard }

                Section("Cast to your TV") {
                    Button { importing = true } label: {
                        Label("Video or Music from Files", systemImage: "folder")
                    }
                    PhotosPicker(selection: $photo, matching: .videos) {
                        Label("Video from Photos", systemImage: "photo.on.rectangle")
                    }
                    Button { linkText = UIPasteboard.general.url?.absoluteString ?? ""; askingLink = true } label: {
                        Label("Web Video Link", systemImage: "link")
                    }
                    if library.probing {
                        HStack(spacing: 10) { ProgressView(); Text("Reading the file…").foregroundStyle(.secondary) }
                    }
                }

                MirrorSection()

                if !library.recentLinks.isEmpty {
                    Section("Recent links") {
                        ForEach(library.recentLinks, id: \.self) { link in
                            Button { library.open(link: link) } label: {
                                Text(link).lineLimit(1).truncationMode(.middle).font(.subheadline)
                            }
                        }
                    }
                }

                Section {
                    Text("You can also share a video to SnoopCast from Files, SnoopBrowser, SnoopInfo or Photos. SnoopCast sends it to TVs that use DLNA (like Bush, Samsung, LG, Sony, Panasonic and Hisense smart TVs) on the same Wi-Fi.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("SnoopCast")
            .safeAreaInset(edge: .bottom) {
                if cast.isCasting { MiniPlayer { showingRemote = true }.padding(.horizontal).padding(.bottom, 6) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .audio, .audiovisualContent, .item]) { result in
                if case .success(let url) = result { library.open(fileURL: url) }
            }
            .onChange(of: photo) { item in
                guard let item else { return }
                Task {
                    library.probing = true
                    if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                        library.open(fileURL: movie.url)
                    } else {
                        library.probing = false
                        library.error = "Couldn't get that video from Photos."
                    }
                    photo = nil
                }
            }
            .alert("Web video link", isPresented: $askingLink) {
                TextField("https://…", text: $linkText)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("Cast") { library.open(link: linkText) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A direct video address (.mp4, .mkv, .m3u8…). Tip: in SnoopBrowser, tap Video › Copy Address.")
            }
            .alert("SnoopCast", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(library.error ?? "") }
            .sheet(item: $library.pending) { media in
                CastSetupView(media: media) { showingRemote = true }
                    .environmentObject(cast)
            }
            .sheet(isPresented: $choosingTV) { TVPickerView().environmentObject(cast) }
            .sheet(isPresented: $showingRemote) { RemoteView().environmentObject(cast) }
            .onAppear { if cast.renderers.count <= 1 { cast.scan() } }
        }
    }

    private var tvCard: some View {
        Button { choosingTV = true } label: {
            HStack(spacing: 14) {
                Image(systemName: "tv")
                    .font(.title)
                    .foregroundStyle(.tint)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cast.selected?.name ?? "Choose your TV").font(.headline)
                    Text(cast.selected.map { [$0.manufacturer, $0.host].filter { !$0.isEmpty }.joined(separator: " · ") }
                         ?? (cast.scanning ? "Looking on your Wi-Fi…" : "Tap to find TVs"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if cast.scanning { ProgressView() } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
            }
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }
}
