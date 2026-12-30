import Foundation
import SailCore

/// Memory only. The name set is for local routing and is never sent to a model.
/// A nickname or substring is never enough to pick one of two installations.
struct InstalledApplications: Sendable {
    private var known = [String: URL]()
    private var collisions = Set<String>()

    static var locations: [URL] {
        let paths = ["/System/Applications","/System/Applications/Utilities",
                     "/Applications","/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        return paths.map { URL(fileURLWithPath:$0,isDirectory:true) }
    }

    mutating func add(_ name: String, url: URL, bundle: String, excluding own: String?) {
        var key = name.normalized
        if key.hasSuffix(".app") { key.removeLast(4) }
        guard !key.isEmpty, url.isFileURL, url.pathExtension == "app" else { return }
        guard !bundle.isEmpty, bundle != own, !Boundary.restricted(bundle),
              Boundary.permitsAppName(key), key.count >= 2,
              key.contains(where:\.isLetter), !collisions.contains(key),
              !key.hasAny(["这个","第一个","那个","当前","刚才","应用程序","按钮","窗口","链接","网页"])
        else {
            // An excluded duplicate must not silently resolve to the other app.
            collisions.insert(key)
            known.removeValue(forKey:key)
            return
        }
        if let old = known[key], old != url {
            collisions.insert(key)
            known.removeValue(forKey:key)
        } else {
            known[key] = url
        }
    }

    var names: Set<String> { Set(known.keys) }

    static func scan(excluding own: String?) -> Set<String> {
        let files = FileManager.default
        var entries = Self()
        for root in locations {
            let urls = (try? files.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isSymbolicLinkKey],
                                                       options:.skipsHiddenFiles)) ?? []
            for url in urls where url.pathExtension == "app" {
                if Task.isCancelled { return [] }
                let standard = url.deletingPathExtension().lastPathComponent
                let localized = files.displayName(atPath:url.path)
                let props = try? url.resourceValues(forKeys:[.isSymbolicLinkKey])
                var id = ""
                if props?.isSymbolicLink == false, let bundle = Bundle(url:url),
                   bundle.object(forInfoDictionaryKey:"CFBundlePackageType") as? String == "APPL",
                   bundle.object(forInfoDictionaryKey:"LSBackgroundOnly") as? Bool != true,
                   bundle.object(forInfoDictionaryKey:"LSUIElement") as? Bool != true {
                    id = bundle.bundleIdentifier ?? ""
                }
                for key in Set([standard,localized]) { entries.add(key,url:url,bundle:id,excluding:own) }
            }
        }
        return entries.names
    }
}
