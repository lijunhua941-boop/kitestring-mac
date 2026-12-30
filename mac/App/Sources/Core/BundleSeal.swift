import Darwin
import Foundation

/// Build 109 (M1): before 0.22.0 the bundled Python of 本机听写 wrote `__pycache__/*.pyc` into
/// Contents/Resources/Dictation, which broke the App's signature ("a sealed resource is missing or
/// invalid": no Sparkle update, and the system may drop the Screen Recording / Accessibility
/// grants). The launcher no longer lets it (kite-dictation.c); this removes what an earlier run
/// left. Only bytecode under `__pycache__` folders inside this App's own Dictation runtime, and
/// only what the App's seal (Contents/_CodeSignature/CodeResources) does not list; a `__pycache__`
/// folder only when that leaves it empty and the seal names nothing inside it. An App without a
/// seal (a development build) is left alone.
enum DictationBytecodeCleanup {
    struct Result: Equatable {
        var removed: [String] = []
        var failed: [String] = []
    }

    /// Paths in the result are relative to Contents/. Cheap: one walk of the runtime (about 2,000
    /// entries); run off the main thread.
    static func run(bundlePath: String) -> Result {
        var result = Result()
        // Astra r1: never through a symlink. The bundle's real path, and every folder from the bundle
        // down to what is removed must be a real directory (lstat, no link) that resolves inside it.
        guard let real = realPath(bundlePath), isDirectory(real) else { return result }
        let contents = real + "/Contents"
        let runtimeRel = "Resources/Dictation"
        let runtime = contents + "/" + runtimeRel
        guard safe(contents, root: real, rel: runtimeRel), isDirectory(runtime), let sealed = sealedPaths(contents) else { return result }
        guard let walker = FileManager.default.enumerator(atPath: runtime) else { return result }
        var cacheDirs: [String] = []
        while let item = walker.nextObject() as? String {
            let rel = runtimeRel + "/" + item
            let components = item.split(separator: "/")
            if components.last == "__pycache__" {
                if isDirectory(contents + "/" + rel) { cacheDirs.append(rel) }
                continue
            }
            guard components.dropLast().contains("__pycache__"), item.hasSuffix(".pyc") else { continue }
            guard !sealed.contains(rel), isRegularFile(contents + "/" + rel) else { continue }
            guard safe(contents, root: real, rel: (rel as NSString).deletingLastPathComponent) else { result.failed.append(rel); continue }
            if unlink(contents + "/" + rel) == 0 { result.removed.append(rel) } else { result.failed.append(rel) }
        }
        // Deepest first, so a nested cache folder goes before its parent is looked at.
        for rel in cacheDirs.sorted(by: { $0.count > $1.count }) {
            let prefix = rel + "/"
            guard !sealed.contains(where: { $0.hasPrefix(prefix) }), safe(contents, root: real, rel: rel) else { continue }
            if rmdir(contents + "/" + rel) == 0 { result.removed.append(rel + "/") }
        }
        return result
    }

    /// Every file the seal lists (`files2`, and the older `files`), relative to Contents/; nil when
    /// the App carries no readable seal.
    static func sealedPaths(_ contents: String) -> Set<String>? {
        guard let data = FileManager.default.contents(atPath: contents + "/_CodeSignature/CodeResources"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        var paths = Set<String>()
        for key in ["files2", "files"] {
            if let files = plist[key] as? [String: Any] { paths.formUnion(files.keys) }
        }
        return paths.isEmpty ? nil : paths
    }

    static func realPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// `contents` itself and every folder of `rel` below it is a real directory (not a link) whose
    /// real path stays inside `root`.
    static func safe(_ contents: String, root: String, rel: String) -> Bool {
        var path = contents
        let parts = [""] + rel.split(separator: "/").map(String.init)
        for part in parts {
            if !part.isEmpty {
                guard part != "..", part != "." else { return false }
                path += "/" + part
            }
            guard isDirectory(path), let r = realPath(path), r == path, r.hasPrefix(root + "/") else { return false }
        }
        return true
    }

    private static func isDirectory(_ path: String) -> Bool {
        var st = stat(); return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }
    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat(); return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }
}
