import Foundation
import AVFoundation
import UIKit

@MainActor
final class Library: ObservableObject {
    static let defaultPlaylistID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    nonisolated static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "alac", "flac", "wav", "aif", "aiff", "aifc", "caf", "m4b", "ogg", "opus", "ape"
    ]

    @Published private(set) var playlists: [Playlist] = []
    @Published private(set) var defaultTracks: [Track] = []
    @Published private(set) var customTracks: [UUID: [Track]] = [:]

    private let documents: URL
    private let defaultMusicDir: URL
    private let playlistsDir: URL
    private let indexURL: URL
    private let saveQueue = DispatchQueue(label: "com.aimpish.library.save", qos: .utility)
    private static let bookmarkKey = "obelisk.musicFolderBookmark"
    private static let folderPathKey = "obelisk.musicFolderPath"

    /// Folder the Default playlist lives in. It is either the app's own
    /// `Documents/Music` (visible in Files) or a folder the user picked in the
    /// Files app, so the app edits those original files directly.
    private(set) var customMusicDir: URL?
    private var customMusicAccess = false
    /// Bookmark data for the picked folder. Kept separately from
    /// `customMusicDir` so a temporarily unreachable folder still counts as
    /// configured and can be retried instead of silently falling back to the
    /// app's own folder.
    private var folderBookmark: Data?
    private(set) var savedMusicFolderPath: String?
    /// True when the saved folder bookmark cannot be resolved/read right now
    /// (for example a File Provider folder before it is materialised). The
    /// library must then keep its saved entries instead of dropping them as
    /// "missing files" until the folder is available again.
    private var folderUnavailable = false
    var musicDir: URL { customMusicDir ?? defaultMusicDir }
    /// True when an external folder was chosen, even if it is unreachable at
    /// the moment, so the UI never claims the app's own folder is in use.
    var usesCustomMusicFolder: Bool { customMusicDir != nil || folderBookmark != nil }
    /// The saved external folder is known but cannot be read right now (for
    /// example its security scope was lost): keep saved tracks and ask the
    /// user to pick the folder again instead of showing an empty library.
    var isMusicFolderUnavailable: Bool { folderBookmark != nil && folderUnavailable }
    var musicFolderPath: String {
        if let customMusicDir { return customMusicDir.path }
        if let savedMusicFolderPath { return savedMusicFolderPath }
        return defaultMusicDir.path
    }

    /// Paths explicitly removed from a playlist. Files are never deleted when
    /// tracks are removed, so these keep a later rescan from adding the same
    /// files back into that playlist.
    private var excludedPaths: [UUID: Set<String>] = [:]

    private struct Index: Codable {
        var defaultTracks: [Track]
        var customTracks: [String: [Track]]
        var playlists: [Playlist]
        var excludedPaths: [String: [String]]?
    }

    init() {
        documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        defaultMusicDir = documents.appendingPathComponent("Music", isDirectory: true)
        playlistsDir = documents.appendingPathComponent("Playlists", isDirectory: true)
        indexURL = documents.appendingPathComponent("library.json")

        try? FileManager.default.createDirectory(at: defaultMusicDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: playlistsDir, withIntermediateDirectories: true)
        Self.removeLegacyTrash(in: defaultMusicDir)
        restoreMusicFolderBookmark()

        load()
        if playlists.isEmpty {
            playlists = [Playlist(id: Self.defaultPlaylistID, name: "Default", isDefault: true)]
        }
        // Persist the slim (no artwork) index right away so a legacy bloated
        // library.json is replaced on first launch after the update.
        save()
        if !folderUnavailable { rescan() }
    }

    // MARK: - Access

    func tracks(for playlistID: UUID) -> [Track] {
        playlistID == Self.defaultPlaylistID ? defaultTracks : (customTracks[playlistID] ?? [])
    }

    var allLocalTracks: [Track] {
        var result = defaultTracks
        for playlist in playlists where !playlist.isDefault {
            result.append(contentsOf: customTracks[playlist.id] ?? [])
        }
        return result
    }

    func playlist(_ id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    func folder(for playlistID: UUID) -> URL {
        playlistID == Self.defaultPlaylistID
            ? musicDir
            : playlistsDir.appendingPathComponent(playlistID.uuidString, isDirectory: true)
    }

    // MARK: - Import

    func importFiles(_ urls: [URL], into playlistID: UUID, completion: ((String?) -> Void)? = nil) {
        let isDefault = playlistID == Self.defaultPlaylistID
        if isDefault, folderBookmark != nil, folderUnavailable || customMusicDir == nil {
            if !revalidateMusicFolderIfNeeded() {
                completion?("Сохранённая папка с музыкой сейчас недоступна. Откройте настройки и выберите папку заново — файлы не скопированы в папку приложения.")
                return
            }
        }
        let folder = folder(for: playlistID)
        let folderKey = Self.fileKey(folder)
        let musicKey = Self.fileKey(musicDir)
        let target = playlistID

        var picked: [URL] = []
        var seen = Set<String>()
        for url in urls where Self.audioExtensions.contains(url.pathExtension.lowercased()) {
            let key = Self.fileKey(url)
            guard seen.insert(key).inserted else { continue }
            picked.append(url)
        }
        guard !picked.isEmpty else { return }

        let existingKeys = Set(tracks(for: target).compactMap { $0.url.map(Self.fileKey) })
        var originalByKey: [String: URL] = [:]
        for track in defaultTracks {
            guard let url = track.url, track.fileSize > 0 else { continue }
            originalByKey[Self.duplicateKey(name: url.lastPathComponent, size: track.fileSize)] = url
        }
        var toReference: [URL] = []
        var toCopy: [URL] = []
        var needsRescan = false

        for url in picked {
            let key = Self.fileKey(url)
            let insideFolder = Self.isInside(folderKey: folderKey, pathKey: key)
            let insideMusic = Self.isInside(folderKey: musicKey, pathKey: key)
            // Files already in the playlist folder, or in the Default music
            // folder (for example the picked Yandex downloads folder), are
            // referenced in place. Copying them next to themselves is what
            // used to create duplicates.
            if insideFolder || (isDefault && insideMusic) {
                if excludedPaths[target]?.remove(key) != nil || !existingKeys.contains(key) {
                    needsRescan = true
                }
            } else if !isDefault, insideMusic {
                if excludedPaths[target]?.remove(key) != nil || !existingKeys.contains(key) {
                    toReference.append(url)
                }
            } else {
                // The picker can spell the same File Provider file with a
                // different path than the folder scan. Match by name + byte
                // size against the scanned originals before copying anything.
                let size = Self.fileSize(of: url)
                let matchKey = size > 0 ? Self.duplicateKey(name: url.lastPathComponent, size: size) : ""
                if let original = originalByKey[matchKey] {
                    let originalKey = Self.fileKey(original)
                    if isDefault {
                        needsRescan = true
                    } else if excludedPaths[target]?.remove(originalKey) != nil || !existingKeys.contains(originalKey) {
                        toReference.append(original)
                    }
                } else if !existingKeys.contains(key) {
                    toCopy.append(url)
                }
            }
        }

        if needsRescan { rescan() }
        guard !toReference.isEmpty || !toCopy.isEmpty else { return }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scopedRef = toReference.map { ($0, $0.startAccessingSecurityScopedResource()) }
        let scopedCopy = toCopy.map { ($0, $0.startAccessingSecurityScopedResource()) }

        Task.detached(priority: .userInitiated) {
            var made: [Track] = []
            for (url, _) in scopedRef {
                made.append(Self.makeTrack(for: url))
            }
            var failures = 0
            for (url, _) in scopedCopy {
                // Re-importing a file with the same name replaces it in place
                // instead of creating "song 1.mp3" duplicates in the library.
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                do {
                    let temp = folder.appendingPathComponent(".import-\(UUID().uuidString).tmp")
                    try FileManager.default.copyItem(at: url, to: temp)
                    if FileManager.default.fileExists(atPath: destination.path) {
                        _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
                    } else {
                        try FileManager.default.moveItem(at: temp, to: destination)
                    }
                    made.append(Self.makeTrack(for: destination))
                } catch {
                    failures += 1
                    print("import failed for \(url.lastPathComponent): \(error)")
                }
            }
            await MainActor.run {
                for (url, flag) in scopedRef where flag {
                    url.stopAccessingSecurityScopedResource()
                }
                for (url, flag) in scopedCopy where flag {
                    url.stopAccessingSecurityScopedResource()
                }
                for fresh in made {
                    guard let key = fresh.url.map(Self.fileKey) else { continue }
                    self.excludedPaths[target]?.remove(key)
                    if let existing = self.tracks(for: target).first(where: { $0.url.map(Self.fileKey) == key }) {
                        // Same file as before: keep its stable id and replace
                        // metadata, so no duplicate row appears.
                        var merged = fresh
                        merged.id = existing.id
                        Self.storeCover(fresh.artworkData, for: existing.id)
                        self.replaceTrack(merged, in: target)
                    } else {
                        self.append(fresh, to: target)
                    }
                }
                if !made.isEmpty { self.save() }
                if failures > 0 {
                    completion?(failures == 1 ? "Не удалось добавить один файл." : "Не удалось добавить файлов: \(failures).")
                }
            }
        }
    }

    private func append(_ track: Track, to playlistID: UUID) {
        if playlistID == Self.defaultPlaylistID {
            defaultTracks.append(track)
        } else {
            customTracks[playlistID, default: []].append(track)
        }
    }

    private func replaceTrack(_ track: Track, in playlistID: UUID) {
        if playlistID == Self.defaultPlaylistID {
            if let index = defaultTracks.firstIndex(where: { $0.id == track.id }) {
                defaultTracks[index] = track
            } else {
                defaultTracks.append(track)
            }
        } else {
            var list = customTracks[playlistID] ?? []
            if let index = list.firstIndex(where: { $0.id == track.id }) {
                list[index] = track
            } else {
                list.append(track)
            }
            customTracks[playlistID] = list
        }
    }

    // MARK: - Mutations

    func clear(_ playlistID: UUID) {
        let ids = Set(tracks(for: playlistID).map { $0.id })
        _ = remove(ids: ids, from: playlistID)
    }

    /// Removes local track entries from one playlist only. Audio files are
    /// never deleted, moved or modified: originals stay where they are on the
    /// device. Their paths are remembered for this playlist so a later rescan
    /// does not add the same files back. Returns the removed entries.
    @discardableResult
    func remove(ids: Set<UUID>, from playlistID: UUID) -> [Track] {
        guard !ids.isEmpty else { return [] }
        var removed: [Track] = []
        if playlistID == Self.defaultPlaylistID {
            removed = defaultTracks.filter { ids.contains($0.id) }
            guard !removed.isEmpty else { return [] }
            defaultTracks.removeAll { ids.contains($0.id) }
        } else {
            guard var list = customTracks[playlistID] else { return [] }
            removed = list.filter { ids.contains($0.id) }
            guard !removed.isEmpty else { return [] }
            list.removeAll { ids.contains($0.id) }
            customTracks[playlistID] = list
        }
        var hidden = excludedPaths[playlistID] ?? []
        for track in removed {
            if let url = track.url { hidden.insert(Self.fileKey(url)) }
        }
        excludedPaths[playlistID] = hidden
        save()
        return removed
    }

    // MARK: - Tag saving (verified rewrite of the original file)

    /// Rewrites the tags inside the original file, then reads the file back
    /// through AVFoundation to verify it is still valid and to refresh size,
    /// duration, bitrate and artwork. The library entry is only changed when
    /// the whole round trip succeeded, so the app never shows tags that are
    /// not really in the file.
    func saveTags(_ draft: Track) async -> Result<Track, TagWriteError> {
        guard draft.source == .local, let url = draft.url else {
            return .failure(.fileUnavailable)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure(.fileUnavailable)
        }
        do {
            // Large files are rewritten off the main thread so the editor
            // stays responsive while the original is replaced.
            try await Task.detached(priority: .userInitiated) {
                () async throws -> Void in
                try await TagWriter.write(draft, to: url)
            }.value
        } catch let error as TagWriteError {
            return .failure(error)
        } catch {
            return .failure(.writeFailed(error.localizedDescription))
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure(.verificationFailed)
        }
        let fresh = await Task.detached(priority: .userInitiated) {
            Self.makeTrack(for: url)
        }.value
        // A file whose audio can no longer be read after the rewrite is
        // treated as a failed save and nothing is committed.
        guard fresh.fileSize > 0, fresh.duration > 0 else {
            return .failure(.verificationFailed)
        }
        var saved = draft
        saved.url = url
        saved.duration = fresh.duration
        saved.format = fresh.format.isEmpty ? draft.format : fresh.format
        saved.sampleRate = fresh.sampleRate
        saved.bitrate = fresh.bitrate
        saved.channels = fresh.channels
        saved.fileSize = fresh.fileSize
        if let art = fresh.artworkData, !art.isEmpty {
            saved.artworkData = art
        }
        commit(saved)
        return .success(saved)
    }

    /// Updates the stored entry without touching the audio file.
    func updateTrack(_ updated: Track) {
        commit(updated)
    }

    private func commit(_ updated: Track) {
        Self.storeCover(updated.artworkData, for: updated.id)
        for index in defaultTracks.indices where defaultTracks[index].id == updated.id {
            defaultTracks[index] = updated
        }
        for key in Array(customTracks.keys) {
            guard var list = customTracks[key] else { continue }
            for index in list.indices where list[index].id == updated.id {
                list[index] = updated
            }
            customTracks[key] = list
        }
        deduplicateTracks()
        save()
    }

    // MARK: - Music folder (Files app)

    /// Restores the user-picked music folder bookmark (if any) before the
    /// library index is loaded, so external files resolve on launch.
    private func restoreMusicFolderBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            savedMusicFolderPath = nil
            return
        }
        folderBookmark = data
        savedMusicFolderPath = UserDefaults.standard.string(forKey: Self.folderPathKey)
        _ = applyMusicFolderBookmark(data, refreshStale: false)
    }

    /// Resolves a saved bookmark and activates its security scope. Never
    /// standardizes the URL before calling startAccessing: the scope granted by
    /// the Files picker is attached to the URL object returned by the system.
    @discardableResult
    private func applyMusicFolderBookmark(_ data: Data, refreshStale: Bool) -> Bool {
        var stale = false
        var resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        if resolved == nil {
            stale = false
            resolved = try? URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        guard let target = resolved else {
            // Keep the bookmark: the folder may become reachable later. Until
            // then entries are preserved instead of being dropped as missing.
            if customMusicAccess { customMusicDir?.stopAccessingSecurityScopedResource() }
            customMusicAccess = false
            customMusicDir = nil
            folderUnavailable = true
            objectWillChange.send()
            return false
        }
        let previous = customMusicDir
        let previousAccess = customMusicAccess
        let accessible = target.startAccessingSecurityScopedResource()
        let sameFolder = previous.map { Self.fileKey($0) == Self.fileKey(target) } ?? false
        if sameFolder, previousAccess {
            // Already scoped; drop the extra reference from this resolution.
            if accessible { target.stopAccessingSecurityScopedResource() }
            customMusicAccess = true
        } else {
            if let previous, previousAccess { previous.stopAccessingSecurityScopedResource() }
            customMusicAccess = accessible
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) && isDir.boolValue
        let readable = exists && (try? FileManager.default.contentsOfDirectory(atPath: target.path)) != nil
        customMusicDir = target
        folderUnavailable = !readable
        if exists {
            savedMusicFolderPath = target.path
            UserDefaults.standard.set(target.path, forKey: Self.folderPathKey)
        }
        if readable, refreshStale || stale,
           let fresh = try? target.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            folderBookmark = fresh
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
        objectWillChange.send()
        return readable
    }

    /// Retries the saved external folder when it was unreachable earlier (for
    /// example a File Provider folder that was not ready at launch or whose
    /// scope was temporarily unavailable). Returns true when it is readable.
    @discardableResult
    func revalidateMusicFolderIfNeeded() -> Bool {
        if folderBookmark == nil, let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) {
            folderBookmark = data
        }
        guard let data = folderBookmark else { return false }
        if customMusicDir != nil, !folderUnavailable,
           let dir = customMusicDir,
           (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) != nil {
            return true
        }
        let nowReadable = applyMusicFolderBookmark(data, refreshStale: true)
        if nowReadable { rescan() }
        return nowReadable
    }

    /// Switches the Default playlist to a folder picked in the Files app
    /// (for example Yandex Browser's downloads folder). The folder is scanned
    /// recursively off the main thread; its original files become the library
    /// as-is. Nothing is copied or moved into it, and private copies from the
    /// player's own `Documents/Music` folder are removed so no duplicates stay
    /// inside the app container.
    func chooseMusicFolder(_ url: URL) async -> String? {
        let fm = FileManager.default
        // Keep the exact URL returned by the picker: its security scope is tied
        // to that URL object, so standardizing it before `startAccessing`
        // makes the folder unreadable.
        let picked = url
        let scoped = picked.startAccessingSecurityScopedResource()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: picked.path, isDirectory: &isDir), isDir.boolValue else {
            if scoped { picked.stopAccessingSecurityScopedResource() }
            return "Папка недоступна. Выберите папку в приложении «Файлы» ещё раз."
        }
        let bookmark: Data
        do {
            bookmark = try picked.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            if scoped { picked.stopAccessingSecurityScopedResource() }
            return "Не удалось сохранить доступ к папке: \(error.localizedDescription)"
        }

        let scannedResult = await Task.detached(priority: .userInitiated) {
            Self.scanTracks(in: picked)
        }.value
        guard let scanned = scannedResult else {
            if scoped { picked.stopAccessingSecurityScopedResource() }
            return "Не удалось прочитать выбранную папку. Проверьте, что она открывается в приложении «Файлы»."
        }
        // Don't replace a working library with an empty folder by accident and
        // don't silently show "folder in use" while the list is empty.
        guard !scanned.isEmpty else {
            if scoped { picked.stopAccessingSecurityScopedResource() }
            return "В выбранной папке не найдено аудиофайлов (mp3, m4a, flac, wav и т. п.). Если музыка лежит во вложенной папке, выберите её или убедитесь, что файлы видны в «Файлах»."
        }

        if customMusicAccess { customMusicDir?.stopAccessingSecurityScopedResource() }
        customMusicDir = picked
        customMusicAccess = scoped
        folderUnavailable = false
        folderBookmark = bookmark
        savedMusicFolderPath = picked.path
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        UserDefaults.standard.set(picked.path, forKey: Self.folderPathKey)
        defaultTracks = scanned
        // A freshly picked folder is shown in full: earlier playlist-only
        // removals belonged to the previous folder selection.
        excludedPaths[Self.defaultPlaylistID] = nil
        // Point custom playlists at the originals we just scanned instead of
        // keeping private copies of the same files inside the app container.
        pruneDuplicatePlaylistCopies(against: scanned)
        deduplicateTracks()

        // Remove only private copies in the app's own Music folder that
        // duplicate an original from the picked folder. Unmatched files stay
        // untouched because they may be the user's only copy. Never clean when
        // the picked folder is a parent or child of `Documents/Music`.
        let defaultKey = Self.fileKey(defaultMusicDir)
        let pickedKey = Self.fileKey(picked)
        let pickedInsideDefault = Self.isInside(folderKey: defaultKey, pathKey: pickedKey)
        let defaultInsidePicked = Self.isInside(folderKey: pickedKey, pathKey: defaultKey)
        if !pickedInsideDefault, !defaultInsidePicked {
            let appFolder = defaultMusicDir
            await Task.detached(priority: .utility) {
                Self.removeLegacyTrash(in: appFolder)
                Self.removeMatchedCopies(in: appFolder, originals: scanned)
            }.value
        }
        save()
        return nil
    }

    /// Stops using the external folder and points Default back at the app's
    /// own `Documents/Music` folder. Files in the external folder (the user's
    /// downloads) are left untouched in place; nothing is copied back.
    func resetMusicFolder() async {
        guard usesCustomMusicFolder else { return }
        if customMusicAccess { customMusicDir?.stopAccessingSecurityScopedResource() }
        customMusicDir = nil
        customMusicAccess = false
        folderBookmark = nil
        savedMusicFolderPath = nil
        folderUnavailable = false
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.folderPathKey)
        excludedPaths[Self.defaultPlaylistID] = nil
        Self.removeLegacyTrash(in: defaultMusicDir)
        let target = defaultMusicDir
        let scanned = await Task.detached(priority: .userInitiated) {
            Self.scanTracks(in: target)
        }.value
        defaultTracks = scanned ?? []
        deduplicateTracks()
        save()
    }

    /// Stable identity for a file URL used only for comparisons. Resolves
    /// symlinks and the `/private` prefix difference between picker URLs and
    /// FileManager URLs (`/private/var/...` vs `/var/...`), so the same file
    /// never looks like two different files.
    nonisolated static func fileKey(_ url: URL) -> String {
        fileKey(path: url.path)
    }

    nonisolated static func fileKey(path: String) -> String {
        var key = URL(fileURLWithPath: path).standardizedFileURL.path
        if key.hasPrefix("/private/") {
            key.removeFirst("/private".count)
        }
        return key
    }

    nonisolated private static func isInside(folderKey: String, pathKey: String) -> Bool {
        if pathKey == folderKey { return true }
        if folderKey == "/" { return pathKey.hasPrefix("/") }
        return pathKey.hasPrefix(folderKey + "/")
    }

    nonisolated private static func fileSize(of url: URL) -> Int64 {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    nonisolated private static func duplicateKey(name: String, size: Int64) -> String {
        "\(name.lowercased())|\(size)"
    }

    /// Repoints custom playlist entries that reference private copies inside
    /// `Documents/Playlists/...` to the matching original from the picked
    /// folder, then removes only those now-unreferenced copies.
    private func pruneDuplicatePlaylistCopies(against originals: [Track]) {
        var byKey: [String: (url: URL, title: String)] = [:]
        for track in originals {
            guard let url = track.url, track.fileSize > 0 else { continue }
            byKey[Self.duplicateKey(name: url.lastPathComponent, size: track.fileSize)] = (url, track.title)
        }
        guard !byKey.isEmpty else { return }
        let playlistsKey = Self.fileKey(playlistsDir)
        var candidateDeletes: [(key: String, url: URL)] = []
        for id in Array(customTracks.keys) {
            guard var list = customTracks[id] else { continue }
            var changed = false
            for index in list.indices {
                guard let url = list[index].url, list[index].fileSize > 0 else { continue }
                let key = Self.fileKey(url)
                guard Self.isInside(folderKey: playlistsKey, pathKey: key) else { continue }
                let match = Self.duplicateKey(name: url.lastPathComponent, size: list[index].fileSize)
                guard let original = byKey[match], original.title == list[index].title else { continue }
                candidateDeletes.append((key, url))
                list[index].url = original.url
                changed = true
            }
            if changed { customTracks[id] = list }
        }
        guard !candidateDeletes.isEmpty else { return }
        let referenced = Set(allLocalTracks.compactMap { $0.url.map(Self.fileKey) })
        for item in candidateDeletes where !referenced.contains(item.key) {
            if FileManager.default.fileExists(atPath: item.url.path) {
                try? FileManager.default.removeItem(at: item.url)
            }
        }
    }

    /// Deletes audio files inside the app's own Music folder only when an
    /// identical file (same name and byte size) exists in the active external
    /// folder. Everything else is preserved.
    nonisolated static func removeMatchedCopies(in folder: URL, originals: [Track]) {
        let fm = FileManager.default
        var originalKeys = Set<String>()
        for track in originals {
            guard let url = track.url, track.fileSize > 0 else { continue }
            originalKeys.insert(duplicateKey(name: url.lastPathComponent, size: track.fileSize))
        }
        guard !originalKeys.isEmpty else { return }
        for url in audioURLs(in: folder) ?? [] {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            guard size > 0 else { continue }
            if originalKeys.contains(duplicateKey(name: url.lastPathComponent, size: size)) {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Drops duplicate entries that point at the same file inside one list.
    private func deduplicateTracks() {
        func clean(_ list: [Track]) -> [Track] {
            var seen = Set<String>()
            var result: [Track] = []
            result.reserveCapacity(list.count)
            for track in list {
                let key = track.url.map(Self.fileKey) ?? track.id.uuidString
                if seen.insert(key).inserted { result.append(track) }
            }
            return result
        }
        defaultTracks = clean(defaultTracks)
        for key in Array(customTracks.keys) {
            customTracks[key] = clean(customTracks[key] ?? [])
        }
    }

    @discardableResult
    func createPlaylist() -> Playlist {
        let number = playlists.filter { !$0.isDefault }.count + 1
        var name = "Плейлист \(number)"
        while playlists.contains(where: { $0.name == name }) {
            name += " "
        }
        let playlist = Playlist(id: UUID(), name: name, isDefault: false)
        playlists.append(playlist)
        customTracks[playlist.id] = []
        try? FileManager.default.createDirectory(
            at: folder(for: playlist.id),
            withIntermediateDirectories: true
        )
        save()
        return playlist
    }

    /// Renames a local playlist (Default included); the Apple Music library is
    /// not part of `playlists` and cannot be renamed.
    func renamePlaylist(_ id: UUID, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = name
        save()
    }

    /// Deleting a playlist removes only the playlist itself. Its songs (and
    /// files) are kept: each file is moved into Default and the track entries
    /// are re-used, so nothing is deleted from the device.
    func deletePlaylist(_ playlist: Playlist) {
        guard !playlist.isDefault else { return }
        let defaultFolder = folder(for: Self.defaultPlaylistID)
        try? FileManager.default.createDirectory(at: defaultFolder, withIntermediateDirectories: true)
        let ownFolderKey = Self.fileKey(folder(for: playlist.id))

        for var track in customTracks[playlist.id] ?? [] {
            if let source = track.url, FileManager.default.fileExists(atPath: source.path) {
                // Only private copies inside the deleted playlist's own folder
                // are moved into Default. A track that references an original
                // elsewhere (for example in the picked downloads folder) keeps
                // pointing at that same file, so nothing is duplicated.
                let sourceKey = Self.fileKey(source)
                if Self.isInside(folderKey: ownFolderKey, pathKey: sourceKey) {
                    let destination = Self.uniqueDestination(for: source.lastPathComponent, in: defaultFolder)
                    do {
                        try FileManager.default.moveItem(at: source, to: destination)
                        track.url = destination
                    } catch {
                        // Keep the file where it is; never delete anything.
                    }
                }
            }
            if let url = track.url {
                let key = Self.fileKey(url)
                if defaultTracks.contains(where: { $0.url.map(Self.fileKey) == key }) {
                    // Already present in Default: keep the existing entry.
                } else {
                    excludedPaths[Self.defaultPlaylistID]?.remove(key)
                    defaultTracks.append(track)
                }
            }
        }

        // Remove the playlist's folder only if every file was moved out; if a
        // move ever failed, leave the files untouched rather than deleting them.
        let folderURL = folder(for: playlist.id)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? []
        if leftovers.isEmpty {
            try? FileManager.default.removeItem(at: folderURL)
        }
        customTracks[playlist.id] = nil
        excludedPaths[playlist.id] = nil
        playlists.removeAll { $0.id == playlist.id }
        deduplicateTracks()
        save()
    }

    // MARK: - Scan

    func rescan() {
        if let data = folderBookmark, folderUnavailable || customMusicDir == nil {
            _ = applyMusicFolderBookmark(data, refreshStale: true)
        }
        guard !folderUnavailable else { return }
        Self.removeLegacyTrash(in: defaultMusicDir)
        var jobs: [(url: URL, playlist: UUID)] = []

        for playlist in playlists {
            let folderURL = folder(for: playlist.id)
            // If the folder currently cannot be listed (for example an external
            // folder lost its security scope), keep the saved entries instead
            // of treating every track as missing and wiping the playlist.
            guard let found = Self.audioURLs(in: folderURL) else { continue }
            let hidden = excludedPaths[playlist.id] ?? []
            // Files removed from this playlist stay on the device but are not
            // part of the playlist any more, so a rescan must skip them.
            let audio = found.filter { !hidden.contains(Self.fileKey($0)) }
            let existing = Set(audio.map { Self.fileKey($0) })

            if playlist.id == Self.defaultPlaylistID {
                // Default only ever lists files from its own folder.
                defaultTracks.removeAll { track in
                    guard let url = track.url else { return true }
                    let key = Self.fileKey(url)
                    if hidden.contains(key) { return true }
                    return !existing.contains(key)
                }
            } else if var list = customTracks[playlist.id] {
                // Custom playlists also keep entries whose originals live
                // outside the playlist folder (for example in the active
                // Default folder) while those files still exist.
                list.removeAll { track in
                    guard let url = track.url else { return true }
                    let key = Self.fileKey(url)
                    if hidden.contains(key) { return true }
                    if existing.contains(key) { return false }
                    return !FileManager.default.fileExists(atPath: url.path)
                }
                customTracks[playlist.id] = list
            }

            let known = Set(tracks(for: playlist.id).compactMap { $0.url.map(Self.fileKey) })
            for file in audio where !known.contains(Self.fileKey(file)) {
                jobs.append((file, playlist.id))
            }
        }

        guard !jobs.isEmpty else {
            deduplicateTracks()
            save()
            return
        }

        let pending = jobs
        Task.detached(priority: .utility) {
            var made: [(track: Track, playlist: UUID)] = []
            made.reserveCapacity(pending.count)
            for job in pending {
                made.append((Self.makeTrack(for: job.url), job.playlist))
            }
            await MainActor.run {
                for entry in made {
                    guard let key = entry.track.url.map(Self.fileKey) else { continue }
                    if self.excludedPaths[entry.playlist]?.contains(key) == true { continue }
                    if self.tracks(for: entry.playlist).contains(where: { $0.url.map(Self.fileKey) == key }) {
                        continue
                    }
                    self.append(entry.track, to: entry.playlist)
                }
                self.deduplicateTracks()
                self.save()
            }
        }
    }

    // MARK: - Restore broken songs

    /// Re-encodes a broken local file into a clean, seekable M4A and replaces
    /// the library entry (keeping its id, position and metadata). The damaged
    /// original is removed only after the new file has been verified.
    func restore(_ track: Track) async -> Track? {
        guard track.source == .local, let url = track.url else { return nil }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let destination = Self.uniqueDestination(for: "\(base) (восстановлено).m4a", in: folder)

        let ok = await MediaRecovery.recover(from: url, to: destination)
        guard ok else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }

        let fresh = await Task.detached(priority: .userInitiated) {
            Self.makeTrack(for: destination)
        }.value
        guard fresh.duration > 0 else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }

        var updated = track
        updated.url = destination
        updated.format = fresh.format
        updated.sampleRate = fresh.sampleRate
        updated.bitrate = fresh.bitrate
        updated.channels = fresh.channels
        updated.fileSize = fresh.fileSize
        updated.duration = fresh.duration
        updateTrack(updated)

        if url.path != destination.path {
            try? FileManager.default.removeItem(at: url)
        }
        rescan()
        return updated
    }

    // MARK: - Files

    /// Recursively lists audio files in a folder (including subfolders such as
    /// `Downloads`), sorted for stable playlist order. Hidden items, packages
    /// and the legacy "Корзина"/"Covers" folders are skipped. Returns `nil` when
    /// the folder itself cannot be listed, so callers can distinguish "no
    /// permission / unavailable" from a genuinely empty folder.
    nonisolated static func audioURLs(in folder: URL) -> [URL]? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        // Probe the root first: a permission failure must not look like an
        // empty folder.
        guard (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) != nil else {
            return nil
        }
        var result: [URL] = []
        var visited = Set<String>()

        func walk(_ dir: URL, depth: Int) {
            guard depth <= 16 else { return }
            let key = dir.standardizedFileURL.path
            guard visited.insert(key).inserted else { return }
            let items = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for item in items {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                let isDirectory = values?.isDirectory ?? item.hasDirectoryPath
                if isDirectory {
                    let name = item.lastPathComponent
                    if name == "Корзина" || name == "Covers" || values?.isPackage == true {
                        continue
                    }
                    walk(item, depth: depth + 1)
                } else if Self.audioExtensions.contains(item.pathExtension.lowercased()) {
                    result.append(item)
                }
            }
        }

        walk(folder, depth: 0)
        result.sort {
            $0.standardizedFileURL.path.localizedStandardCompare($1.standardizedFileURL.path) == .orderedAscending
        }
        return result
    }

    /// Reads metadata for every audio file in a folder (off the main thread
    /// when called from choose/reset). `nil` means the folder was unreadable.
    nonisolated static func scanTracks(in folder: URL) -> [Track]? {
        guard let urls = audioURLs(in: folder) else { return nil }
        return urls.map { Self.makeTrack(for: $0) }
    }

    /// The previous build moved removed tracks into `Music/Корзина`. Removing
    /// tracks is now playlist-only and never deletes files, so any old trash
    /// folder inside the app's own Music folder is cleared out once.
    nonisolated static func removeLegacyTrash(in folder: URL) {
        let fm = FileManager.default
        let trash = folder.appendingPathComponent("Корзина", isDirectory: true)
        if fm.fileExists(atPath: trash.path) {
            try? fm.removeItem(at: trash)
        }
    }

    // MARK: - Cover files (kept out of library.json)

    nonisolated static func coverURL(for id: UUID) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Covers", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).jpg")
    }

    nonisolated static func storeCover(_ data: Data?, for id: UUID) {
        let url = coverURL(for: id)
        if let data {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Loads covers from disk (or from the audio file once, for libraries
    /// saved before covers were split out) off the main thread.
    private func rehydrateCovers() {
        let pending: [(id: UUID, url: URL?)] = allLocalTracks.compactMap { track in
            track.artworkData == nil ? (track.id, track.url) : nil
        }
        guard !pending.isEmpty else { return }
        Task.detached(priority: .utility) {
            var map: [UUID: Data] = [:]
            for entry in pending {
                if let data = try? Data(contentsOf: Self.coverURL(for: entry.id)) {
                    map[entry.id] = data
                    continue
                }
                guard let url = entry.url else { continue }
                let asset = AVURLAsset(url: url)
                if let art = asset.commonMetadata.first(where: { $0.commonKey == .commonKeyArtwork })?.dataValue {
                    map[entry.id] = art
                    Self.storeCover(art, for: entry.id)
                }
            }
            guard !map.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                var defaults = self.defaultTracks
                var defaultsChanged = false
                for index in defaults.indices where defaults[index].artworkData == nil {
                    if let art = map[defaults[index].id] {
                        defaults[index].artworkData = art
                        defaultsChanged = true
                    }
                }
                if defaultsChanged { self.defaultTracks = defaults }

                var custom = self.customTracks
                var customChanged = false
                for key in Array(custom.keys) {
                    guard var list = custom[key] else { continue }
                    for index in list.indices where list[index].artworkData == nil {
                        if let art = map[list[index].id] {
                            list[index].artworkData = art
                            customChanged = true
                        }
                    }
                    custom[key] = list
                }
                if customChanged { self.customTracks = custom }
            }
        }
    }

    nonisolated static func uniqueDestination(for name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let newName = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = folder.appendingPathComponent(newName)
            counter += 1
        }
        return candidate
    }

    // MARK: - Metadata (runs off the main thread)

    nonisolated static func makeTrack(for url: URL) -> Track {
        let asset = AVURLAsset(url: url)
        let metadata = asset.commonMetadata
        let allMetadata = asset.metadata

        var title = metadata.first { $0.commonKey == .commonKeyTitle }?.stringValue ?? ""
        var artist = metadata.first { $0.commonKey == .commonKeyArtist }?.stringValue ?? ""
        var album = metadata.first { $0.commonKey == .commonKeyAlbumName }?.stringValue ?? ""
        if title.isEmpty { title = url.deletingPathExtension().lastPathComponent }
        if artist.isEmpty { artist = guessArtist(from: title) }
        if artist.isEmpty { artist = guessArtist(from: url.lastPathComponent) }

        let format = url.pathExtension.uppercased()
        let artwork = metadata.first { $0.commonKey == .commonKeyArtwork }?.dataValue

        var sampleRate = 0
        var channels = 2
        var duration = 0.0
        var bitrate = 0

        if let file = try? AVAudioFile(forReading: url) {
            sampleRate = Int(file.processingFormat.sampleRate)
            channels = Int(file.processingFormat.channelCount)
            duration = Double(file.length) / max(file.processingFormat.sampleRate, 1)
        } else {
            let seconds = CMTimeGetSeconds(asset.duration)
            if seconds.isFinite { duration = seconds }
        }

        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        if duration > 0, size > 0 {
            bitrate = Int((Double(size) * 8 / duration / 1000).rounded())
        }

        let id = UUID()
        if let artwork { Self.storeCover(artwork, for: id) }

        return Track(
            id: id,
            source: .local,
            url: url,
            title: title,
            artist: artist,
            album: album,
            albumArtist: text(in: allMetadata, ids: ["TPE2", "aART"]) ?? artist,
            genre: text(in: allMetadata, ids: ["TCON", "©gen"]) ?? "",
            composer: text(in: allMetadata, ids: ["TCOM", "©wrt"]) ?? "",
            comment: text(in: allMetadata, ids: ["COMM", "©cmt"]) ?? "",
            year: year(in: allMetadata),
            trackNumber: number(in: allMetadata, ids: ["TRCK", "trkn"]),
            discNumber: number(in: allMetadata, ids: ["TPOS", "disk"]),
            duration: duration,
            format: format,
            sampleRate: sampleRate,
            bitrate: bitrate,
            channels: channels,
            fileSize: size,
            isDRM: false,
            artworkData: artwork
        )
    }

    nonisolated private static func text(in items: [AVMetadataItem], ids: [String]) -> String? {
        for item in items {
            guard let identifier = item.identifier?.rawValue else { continue }
            guard ids.contains(where: { identifier.hasSuffix($0) }) else { continue }
            if let value = item.stringValue, !value.isEmpty { return value }
            if let value = item.numberValue { return value.stringValue }
        }
        return nil
    }

    nonisolated private static func number(in items: [AVMetadataItem], ids: [String]) -> Int? {
        if let raw = text(in: items, ids: ids) {
            let head = raw.split(separator: "/").first.map(String.init) ?? raw
            return Int(head.trimmingCharacters(in: .whitespaces))
        }
        for item in items {
            guard let identifier = item.identifier?.rawValue,
                  ids.contains(where: { identifier.hasSuffix($0) }) else { continue }
            if let value = item.numberValue { return value.intValue }
        }
        return nil
    }

    nonisolated private static func year(in items: [AVMetadataItem]) -> Int? {
        guard let raw = text(in: items, ids: ["TDRC", "TYER", "©day"]) else { return nil }
        let digits = raw.prefix(4)
        return Int(digits)
    }

    nonisolated private static func guessArtist(from value: String) -> String {
        let cleaned = value
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".mp3", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".flac", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".m4a", with: "", options: .caseInsensitive)
        let separators = [" - ", " – ", " — "]
        for separator in separators {
            if let range = cleaned.range(of: separator) {
                let candidate = cleaned[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty { return String(candidate) }
            }
        }
        return ""
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode(Index.self, from: data) else {
            return
        }
        let keepMissing = folderUnavailable
        playlists = index.playlists
        var excluded: [UUID: Set<String>] = [:]
        for (key, paths) in index.excludedPaths ?? [:] {
            guard let id = UUID(uuidString: key),
                  playlists.contains(where: { $0.id == id }) else { continue }
            excluded[id] = Set(paths)
        }
        excludedPaths = excluded
        let defaultHidden = excluded[Self.defaultPlaylistID] ?? []
        defaultTracks = index.defaultTracks.filter { track in
            guard let url = track.url else { return false }
            if defaultHidden.contains(Self.fileKey(url)) { return false }
            return keepMissing || FileManager.default.fileExists(atPath: url.path)
        }
        customTracks = Dictionary(
            uniqueKeysWithValues: index.customTracks.compactMap { key, list in
                guard let id = UUID(uuidString: key) else { return nil }
                let hidden = excluded[id] ?? []
                let alive = list.filter { track in
                    guard let url = track.url else { return false }
                    if hidden.contains(Self.fileKey(url)) { return false }
                    return keepMissing || FileManager.default.fileExists(atPath: url.path)
                }
                return (id, alive)
            }
        )
        rehydrateCovers()
    }

    private func save() {
        var excluded: [String: [String]] = [:]
        for (id, paths) in excludedPaths where !paths.isEmpty {
            excluded[id.uuidString] = Array(paths)
        }
        let index = Index(
            defaultTracks: defaultTracks,
            customTracks: Dictionary(uniqueKeysWithValues: customTracks.map { ($0.key.uuidString, $0.value) }),
            playlists: playlists,
            excludedPaths: excluded
        )
        let url = indexURL
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(index) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}
