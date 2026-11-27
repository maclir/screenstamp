#!/usr/bin/env swift

import Cocoa
import ApplicationServices

// MARK: - Models

struct DisplayGeom: Codable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct WindowEntry: Codable {
    let type: String            // "app", "pwa", "chrome_profile"
    let bundle_id: String
    let app_name: String
    let app_path: String?
    let profile_dir: String?    // e.g. "Profile 1", "Default"
    let profile_name: String?   // e.g. "Work", "Alireza"
    let display_role: String    // e.g. "builtin-1", "external-1"
    let fullscreen: Bool
    let rel_space: Int?         // relative to desktop (0 = desktop)
    let rel_x: Double
    let rel_y: Double
    let rel_w: Double
    let rel_h: Double
}

typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
private let axGetWindowFunc: AXUIElementGetWindowFunc? = {
    guard let handle = dlopen(nil, RTLD_NOW),
          let sym = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
    return unsafeBitCast(sym, to: AXUIElementGetWindowFunc.self)
}()

func getCGWindowId(for element: AXUIElement) -> CGWindowID? {
    guard let fn = axGetWindowFunc else { return nil }
    var wid: CGWindowID = 0
    let err = fn(element, &wid)
    return err == .success ? wid : nil
}

typealias ChromeProfile = (dir: String, name: String, matches: [String])

// MARK: - Permissions Helper

func checkAccessibility(prompt: Bool = false) -> Bool {
    let trusted = AXIsProcessTrusted()
    if !trusted && prompt {
        printErr("screenstamp: Accessibility permission required.")
        printErr("screenstamp: Opening System Settings > Privacy & Security > Accessibility...")
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    return trusted
}

// MARK: - Helpers

func printErr(_ msg: String) {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
}

func parseDisplays(from path: String) -> [String: DisplayGeom] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let displays = try? JSONDecoder().decode([String: DisplayGeom].self, from: data) else {
        printErr("screenstamp: could not parse displays JSON from \(path)")
        exit(1)
    }
    return displays
}

func readChromeInfoCache(at path: String) -> [String: [String: Any]]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let profileObj = json["profile"] as? [String: Any] else { return nil }
    return profileObj["info_cache"] as? [String: [String: Any]]
}

/// Chrome's profile list, or nil when it cannot be read.
///
/// macOS denies the menu bar app, a background launchd session, access to other apps'
/// data without prompting. Each successful read is copied next to the saved profiles
/// so the menu bar app can use the copy a terminal run left behind.
func loadChromeProfiles(cacheDir: String) -> [ChromeProfile]? {
    let localStatePath = ("~/Library/Application Support/Google/Chrome/Local State" as NSString).expandingTildeInPath
    let cachePath = (cacheDir as NSString).appendingPathComponent(".chrome-profiles.json")
    let infoCache: [String: [String: Any]]
    if let live = readChromeInfoCache(at: localStatePath) {
        infoCache = live
        if readChromeInfoCache(at: cachePath).map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: live) }) ?? true,
           let data = try? JSONSerialization.data(withJSONObject: ["profile": ["info_cache": live]], options: [.sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: cachePath), options: .atomic)
        }
    } else if FileManager.default.fileExists(atPath: localStatePath) || FileManager.default.fileExists(atPath: cachePath) {
        guard let cached = readChromeInfoCache(at: cachePath) else { return nil }
        infoCache = cached
    } else {
        return []
    }
    var rawProfiles: [ChromeProfile] = []

    for (dirName, info) in infoCache {
        var names: [String] = []
        if let n = info["name"] as? String { names.append(n) }
        if let gn = info["gaia_given_name"] as? String { names.append(gn) }
        if let gnFull = info["gaia_name"] as? String { names.append(gnFull) }
        if let un = info["user_name"] as? String {
            names.append(un)
            if let atIdx = un.firstIndex(of: "@") {
                let domain = String(un[un.index(after: atIdx)...])
                names.append(domain)
                if let dotIdx = domain.firstIndex(of: ".") {
                    names.append(String(domain[..<dotIdx]))
                }
            }
        }
        if let hd = info["hosted_domain"] as? String, hd != "NO_HOSTED_DOMAIN" {
            names.append(hd)
            if let dotIdx = hd.firstIndex(of: ".") {
                names.append(String(hd[..<dotIdx]))
            }
        }
        let dispName = (info["name"] as? String) ?? (info["gaia_given_name"] as? String) ?? dirName
        rawProfiles.append((dir: dirName, name: dispName, matches: names))
    }

    // Discard any match terms shared across multiple profiles (e.g. user's first/last name)
    var termCounts: [String: Int] = [:]
    for p in rawProfiles {
        var seenInProf = Set<String>()
        for m in p.matches {
            let low = m.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low.count >= 3 && !seenInProf.contains(low) {
                seenInProf.insert(low)
                termCounts[low, default: 0] += 1
            }
        }
    }

    var filteredProfiles: [ChromeProfile] = []
    for p in rawProfiles {
        var uniqueMatches: [String] = []
        for m in p.matches {
            let low = m.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low.count >= 3 && termCounts[low] == 1 && !uniqueMatches.contains(low) {
                uniqueMatches.append(low)
            }
        }
        filteredProfiles.append((dir: p.dir, name: p.name, matches: uniqueMatches))
    }
    return filteredProfiles
}

func scoreChromeProfile(title: String, allText: String, profile: ChromeProfile) -> Int {
    let lowerTitle = title.lowercased()
    let lowerText = allText.lowercased()
    var score = 0

    if lowerTitle.contains("(\(profile.name.lowercased()))") ||
       lowerTitle.contains("- \(profile.name.lowercased())") {
        score += 100
    }

    for term in profile.matches {
        if lowerText.contains(term) {
            let weight = (term.contains("@") || term.contains(".")) ? 50 : 10
            score += weight
        }
    }
    return score
}

func resolveChromeProfile(title: String, text: String, profiles: [ChromeProfile]) -> (dir: String, name: String) {
    var bestMatch: (dir: String, name: String)? = nil
    var bestScore = 0

    for prof in profiles {
        let score = scoreChromeProfile(title: title, allText: text, profile: prof)
        if score > bestScore {
            bestScore = score
            bestMatch = (dir: prof.dir, name: prof.name)
        }
    }

    if let match = bestMatch, bestScore > 0 {
        return match
    }

    if let def = profiles.first(where: { $0.dir == "Default" }) {
        return (dir: def.dir, name: def.name)
    }
    return (dir: "Default", name: "Personal")
}

func findStandardWindow(in windows: [AXUIElement]) -> AXUIElement? {
    for win in windows {
        var subroleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef)
        let subrole = (subroleRef as? String) ?? ""
        if subrole == "AXStandardWindow" {
            var sizeRef: CFTypeRef?
            AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef)
            var sz = CGSize.zero
            if let s = sizeRef { AXValueGetValue(s as! AXValue, .cgSize, &sz) }
            if sz.width >= 200 && sz.height >= 150 {
                return win
            }
        }
    }
    for win in windows {
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXRoleAttribute as CFString, &roleRef)
        let role = (roleRef as? String) ?? ""
        if role == "AXScrollArea" { continue }

        var sizeRef: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef)
        var sz = CGSize.zero
        if let s = sizeRef { AXValueGetValue(s as! AXValue, .cgSize, &sz) }
        if sz.width >= 200 && sz.height >= 150 {
            return win
        }
    }
    return windows.first
}

func findDisplayRole(x: Double, y: Double, w: Double, h: Double, displays: [String: DisplayGeom]) -> String? {
    let midX = x + w / 2.0
    let midY = y + h / 2.0

    // Check if center point falls inside display
    for (role, geom) in displays {
        if midX >= geom.x && midX < (geom.x + geom.w) &&
           midY >= geom.y && midY < (geom.y + geom.h) {
            return role
        }
    }

    // Check if origin point falls inside display
    for (role, geom) in displays {
        if x >= geom.x && x < (geom.x + geom.w) &&
           y >= geom.y && y < (geom.y + geom.h) {
            return role
        }
    }

    // Fallback: maximum overlapping area
    var bestRole: String? = nil
    var maxOverlap = 0.0
    for (role, geom) in displays {
        let xOverlap = max(0.0, min(x + w, geom.x + geom.w) - max(x, geom.x))
        let yOverlap = max(0.0, min(y + h, geom.y + geom.h) - max(y, geom.y))
        let overlap = xOverlap * yOverlap
        if overlap > maxOverlap {
            maxOverlap = overlap
            bestRole = role
        }
    }

    return bestRole
}

// MARK: - Spaces Detection Helper

typealias CGSConnectionID = Int32
@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> CFArray?

@_silgen_name("CGSManagedDisplaySetCurrentSpace")
func CGSManagedDisplaySetCurrentSpace(_ cid: CGSConnectionID, _ displayID: CFString, _ spaceID: UInt64)

func findSpaceForWindowId(_ wid: Int) -> (dispId: String, spaceId: UInt64)? {
    let cid = CGSMainConnectionID()
    guard let spacesArr = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else { return nil }
    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String else { continue }
        for sp in (d["Spaces"] as? [[String: Any]] ?? []) {
            let spaceId = sp["id64"] as? UInt64 ?? 0
            if (sp["fs_wid"] as? Int) == wid {
                return (dispId, spaceId)
            }
            if let tlm = sp["TileLayoutManager"] as? [String: Any],
               let tSpaces = tlm["TileSpaces"] as? [[String: Any]] {
                for ts in tSpaces {
                    if (ts["TileWindowID"] as? Int) == wid || (ts["fs_wid"] as? Int) == wid {
                        return (dispId, spaceId)
                    }
                }
            }
        }
    }
    return nil
}

func findSpaceForPid(_ pid: pid_t) -> (dispId: String, spaceId: UInt64)? {
    let cid = CGSMainConnectionID()
    guard let spacesArr = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else { return nil }
    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String else { continue }
        for sp in (d["Spaces"] as? [[String: Any]] ?? []) {
            let spaceId = sp["id64"] as? UInt64 ?? 0
            if (sp["pid"] as? pid_t) == pid {
                return (dispId, spaceId)
            }
            if let tlm = sp["TileLayoutManager"] as? [String: Any],
               let tSpaces = tlm["TileSpaces"] as? [[String: Any]] {
                for ts in tSpaces {
                    if (ts["pid"] as? pid_t) == pid {
                        return (dispId, spaceId)
                    }
                }
            }
        }
    }
    return nil
}

func findSpaceForWindowOrCoords(wid: Int, x: Double, y: Double) -> (dispId: String, spaceId: UInt64)? {
    if let sp = findSpaceForWindowId(wid) {
        return sp
    }
    let cid = CGSMainConnectionID()
    guard let spacesArr = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else { return nil }

    var displayCount: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &displayCount)
    var dList = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetOnlineDisplayList(displayCount, &dList, &displayCount)

    var targetDispUuid: String? = nil
    let pt = CGPoint(x: x, y: y)
    for d in dList {
        let bounds = CGDisplayBounds(d)
        if bounds.contains(pt) {
            if let uuidRef = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() {
                targetDispUuid = CFUUIDCreateString(nil, uuidRef) as String
                break
            }
        }
    }

    guard let targetUuid = targetDispUuid else { return nil }

    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String, dispId == targetUuid else { continue }
        for sp in (d["Spaces"] as? [[String: Any]] ?? []) {
            if (sp["type"] as? Int) == 0, let spId = sp["id64"] as? UInt64 {
                return (dispId, spId)
            }
        }
    }
    return nil
}

struct SpacesInfo {
    var widToRelSpace: [Int: Int] = [:]
    var roleAndPidToRelSpace: [String: Int] = [:]
}

func querySpacesInfo(displays: [String: DisplayGeom]) -> SpacesInfo {
    var info = SpacesInfo()
    let cid = CGSMainConnectionID()
    guard let spacesArr = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else {
        return info
    }

    var displayCount: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &displayCount)
    var dList = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetOnlineDisplayList(displayCount, &dList, &displayCount)

    var uuidToRole: [String: String] = [:]
    for d in dList {
        guard let uuidRef = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() else { continue }
        let uuidStr = CFUUIDCreateString(nil, uuidRef) as String
        let bounds = CGDisplayBounds(d)
        if let role = findDisplayRole(x: bounds.origin.x, y: bounds.origin.y, w: bounds.width, h: bounds.height, displays: displays) {
            uuidToRole[uuidStr] = role
        }
    }

    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String,
              let sps = d["Spaces"] as? [[String: Any]] else { continue }
        let role = uuidToRole[dispId]
        let desktopIdx = sps.firstIndex(where: { ($0["type"] as? Int) == 0 }) ?? 0

        for (idx, sp) in sps.enumerated() {
            let rel = idx - desktopIdx
            if let fsWid = sp["fs_wid"] as? Int, fsWid > 0 {
                info.widToRelSpace[fsWid] = rel
            }
            if let pid = sp["pid"] as? Int, pid > 0, let r = role {
                info.roleAndPidToRelSpace["\(r):\(pid)"] = rel
            }
            if let tlm = sp["TileLayoutManager"] as? [String: Any],
               let tSpaces = tlm["TileSpaces"] as? [[String: Any]] {
                for ts in tSpaces {
                    if let twid = ts["TileWindowID"] as? Int, twid > 0 {
                        info.widToRelSpace[twid] = rel
                    }
                    if let fwid = ts["fs_wid"] as? Int, fwid > 0 {
                        info.widToRelSpace[fwid] = rel
                    }
                    if let tpid = ts["pid"] as? Int, tpid > 0, let r = role {
                        info.roleAndPidToRelSpace["\(r):\(tpid)"] = rel
                    }
                }
            }
        }
    }

    return info
}

func entryLabel(_ entry: WindowEntry) -> String {
    if entry.type == "chrome_profile" {
        return "Google Chrome (\(entry.profile_name ?? entry.profile_dir ?? ""))"
    } else if entry.type == "pwa" {
        return "\(entry.app_name) (PWA)"
    }
    return entry.app_name
}

func printAppSummary(entries: [WindowEntry], action: String, skipped: [Int: String] = [:]) {
    guard !entries.isEmpty else {
        print("\(action) 0 app placement(s).")
        return
    }
    if skipped.isEmpty {
        print("\(action) \(entries.count) app placement(s):")
    } else {
        print("\(action) \(entries.count - skipped.count) of \(entries.count) app placement(s):")
    }

    var labels: [(name: String, target: String)] = []
    var maxNameLen = 0

    for (i, entry) in entries.enumerated() {
        let nameStr = entryLabel(entry)

        let rolePadded = entry.display_role.padding(toLength: 10, withPad: " ", startingAt: 0)
        let targetStr: String
        let sp = entry.rel_space
        if entry.fullscreen {
            if let s = sp {
                targetStr = "\(rolePadded) (Space \(s), Fullscreen)"
            } else {
                targetStr = "\(rolePadded) (Fullscreen)"
            }
        } else {
            let xStr = String(format: "%.2f", entry.rel_x)
            let yStr = String(format: "%.2f", entry.rel_y)
            if let s = sp {
                targetStr = "\(rolePadded) (Space \(s), Desktop side: x=\(xStr), y=\(yStr))"
            } else {
                targetStr = "\(rolePadded) (Desktop side: x=\(xStr), y=\(yStr))"
            }
        }

        if nameStr.count > maxNameLen {
            maxNameLen = nameStr.count
        }
        labels.append((name: nameStr, target: skipped[i].map { "\(targetStr) [skipped: \($0)]" } ?? targetStr))
    }

    let colWidth = max(maxNameLen + 2, 24)
    for label in labels {
        let padded = label.name.padding(toLength: colWidth, withPad: " ", startingAt: 0)
        print("  • \(padded) -> \(label.target)")
    }
}

// MARK: - Save

func saveApps(displaysPath: String, outputPath: String) {
    if !checkAccessibility(prompt: true) {
        printErr("screenstamp: Accessibility permissions are not yet enabled. Enable them in System Settings, then retry.")
        exit(1)
    }

    let displays = parseDisplays(from: displaysPath)
    let spacesInfo = querySpacesInfo(displays: displays)
    // Saving without the browser windows would silently drop them from the profile.
    guard let allChromeWindows = queryChromeWindowsWithIds() else { exit(1) }
    let chromeWindows = allChromeWindows.filter { !$0.title.isEmpty }
    let profileDir = ((outputPath as NSString).deletingLastPathComponent as String)
    // Without the profile list every browser window is attributed to one guessed profile.
    guard let chromeProfiles = chromeWindows.isEmpty ? [] : loadChromeProfiles(cacheDir: profileDir) else {
        printErr("screenstamp: cannot read Google Chrome's profile list. Run 'screenstamp save <name>' once from Terminal, or give Screenstamp Full Disk Access in System Settings > Privacy & Security.")
        exit(1)
    }
    var entries: [WindowEntry] = []

    let ignoredOwners: Set<String> = [
        "Window Server", "Dock", "Spotlight", "ControlCenter", "NotificationCenter",
        "SystemUIServer", "CursorUIViewService", "AutoFill", "Wi-Fi", "loginwindow", "universalAccessAuthWarn",
        "WindowManager", "AirPlay", "AirPlay Screen Mirroring", "AirPlayUIAgent",
        "GlobalProtect", "screencapture", "TextInputMenuAgent"
    ]

    // Query all on-screen and space windows via CGWindowList
    guard let rawWins = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        printErr("screenstamp: could not query window list from WindowServer")
        exit(1)
    }

    // Filter and sort by area descending so primary windows take precedence over auxiliary popups
    let sortedWins = rawWins.filter {
        let layer = $0[kCGWindowLayer as String] as? Int ?? -1
        let alpha = $0[kCGWindowAlpha as String] as? Double ?? 1.0
        let wid = $0[kCGWindowNumber as String] as? Int ?? 0
        return layer == 0 && alpha > 0.5 && isWindowOrderedIn(wid)
    }.sorted {
        let b1 = $0[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let b2 = $1[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let a1 = (b1["Width"] as? Double ?? 0) * (b1["Height"] as? Double ?? 0)
        let a2 = (b2["Width"] as? Double ?? 0) * (b2["Height"] as? Double ?? 0)
        return a1 > a2
    }

    var seenChromeProfiles = Set<String>()
    var seenAppBundleIds = Set<String>()

    for w in sortedWins {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        guard !ignoredOwners.contains(owner) else { continue }

        let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let x = bounds["X"] as? Double ?? 0
        let y = bounds["Y"] as? Double ?? 0
        let width = bounds["Width"] as? Double ?? 0
        let height = bounds["Height"] as? Double ?? 0

        // Skip small auxiliary floating overlays and menus
        guard width >= 250 && height >= 150 else { continue }

        let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleId = app?.bundleIdentifier ?? ""
        let appName = app?.localizedName ?? owner

        guard let role = findDisplayRole(x: x, y: y, w: width, h: height, displays: displays),
              let geom = displays[role] else { continue }

        let isFs = (abs(width - geom.w) <= 25.0) && (height >= geom.h * 0.75)
        let wid = w[kCGWindowNumber as String] as? Int ?? 0
        let relSpace: Int = isFs ? (spacesInfo.widToRelSpace[wid] ?? spacesInfo.roleAndPidToRelSpace["\(role):\(pid)"] ?? 1) : 0
        let relX = max(0.0, min(1.0, (x - geom.x) / geom.w))
        let relY = max(0.0, min(1.0, (y - geom.y) / geom.h))
        let relW = max(0.05, min(1.0, width / geom.w))
        let relH = max(0.05, min(1.0, height / geom.h))

        let isPwa = bundleId.hasPrefix("com.google.Chrome.app.") ||
                    (app?.bundleURL?.path.contains("Chrome Apps") == true) ||
                    owner.contains("Google Calendar") ||
                    owner.contains("Google Meet")

        if isPwa {
            let key = bundleId.isEmpty ? owner : bundleId
            if seenAppBundleIds.contains(key) { continue }
            seenAppBundleIds.insert(key)

            entries.append(WindowEntry(
                type: "pwa",
                bundle_id: bundleId.isEmpty ? "com.google.Chrome.app" : bundleId,
                app_name: appName,
                app_path: app?.bundleURL?.path,
                profile_dir: nil,
                profile_name: nil,
                display_role: role,
                fullscreen: isFs,
                rel_space: relSpace,
                rel_x: relX,
                rel_y: relY,
                rel_w: relW,
                rel_h: relH
            ))
        } else if bundleId == "com.google.Chrome" || owner == "Google Chrome" {
            // Chrome browser profiles are processed directly from AppleScript windows below
            continue
        } else {
            guard let bId = app?.bundleIdentifier, !bId.isEmpty else { continue }
            if seenAppBundleIds.contains(bId) { continue }
            seenAppBundleIds.insert(bId)

            entries.append(WindowEntry(
                type: "app",
                bundle_id: bId,
                app_name: appName,
                app_path: app?.bundleURL?.path,
                profile_dir: nil,
                profile_name: nil,
                display_role: role,
                fullscreen: isFs,
                rel_space: relSpace,
                rel_x: relX,
                rel_y: relY,
                rel_w: relW,
                rel_h: relH
            ))
        }
    }

    // Detect which displays have native fullscreen Chrome windows
    var fsDisplaysForChrome = Set<String>()
    for w in sortedWins {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        guard owner == "Google Chrome" else { continue }
        let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = bounds["Width"] as? Double ?? 0
        let height = bounds["Height"] as? Double ?? 0
        let x = bounds["X"] as? Double ?? 0
        let y = bounds["Y"] as? Double ?? 0
        if let role = findDisplayRole(x: x, y: y, w: width, h: height, displays: displays),
           let geom = displays[role] {
            if abs(width - geom.w) <= 25.0 && height >= geom.h * 0.75 {
                fsDisplaysForChrome.insert(role)
            }
        }
    }

    let chromeApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first
    let chromePid = chromeApp?.processIdentifier ?? 0

    // Process Chrome windows from AppleScript
    for cw in chromeWindows {
        guard let role = findDisplayRole(x: cw.x, y: cw.y, w: cw.w, h: cw.h, displays: displays),
              let geom = displays[role] else { continue }

        let isFs = fsDisplaysForChrome.contains(role) && (abs(cw.w - geom.w) <= 25.0) && (cw.h >= geom.h * 0.75)
        let (matchedDir, matchedName) = resolveChromeProfile(title: cw.title, text: cw.allText, profiles: chromeProfiles)

        if seenChromeProfiles.contains(matchedDir) { continue }
        seenChromeProfiles.insert(matchedDir)

        let chromeWid = matchChromeCgWindow(x: cw.x, y: cw.y, w: cw.w, h: cw.h, among: sortedWins)
        let chromeRelSpace: Int = isFs ? (chromeWid.flatMap { spacesInfo.widToRelSpace[$0] } ?? spacesInfo.roleAndPidToRelSpace["\(role):\(chromePid)"] ?? 1) : 0

        let relX = max(0.0, min(1.0, (cw.x - geom.x) / geom.w))
        let relY = max(0.0, min(1.0, (cw.y - geom.y) / geom.h))
        let relW = isFs ? 1.0 : max(0.05, min(1.0, cw.w / geom.w))
        let relH = isFs ? 1.0 : max(0.05, min(1.0, cw.h / geom.h))

        entries.append(WindowEntry(
            type: "chrome_profile",
            bundle_id: "com.google.Chrome",
            app_name: "Google Chrome",
            app_path: "/Applications/Google Chrome.app",
            profile_dir: matchedDir,
            profile_name: matchedName,
            display_role: role,
            fullscreen: isFs,
            rel_space: chromeRelSpace,
            rel_x: isFs ? 0.0 : relX,
            rel_y: isFs ? 0.0 : relY,
            rel_w: relW,
            rel_h: relH
        ))
    }

    // Sort entries by display role and relative space for consistent, readable ordering
    entries.sort {
        if $0.display_role != $1.display_role {
            if $0.display_role.hasPrefix("external") && $1.display_role.hasPrefix("builtin") {
                return true
            }
            if $0.display_role.hasPrefix("builtin") && $1.display_role.hasPrefix("external") {
                return false
            }
            return $0.display_role < $1.display_role
        }
        let s0 = $0.rel_space ?? 0
        let s1 = $1.rel_space ?? 0
        if s0 != s1 {
            return s0 < s1
        }
        return $0.app_name < $1.app_name
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(entries) else {
        printErr("screenstamp: could not encode app entries to JSON")
        exit(1)
    }

    do {
        try data.write(to: URL(fileURLWithPath: outputPath))
        printAppSummary(entries: entries, action: "Saved")
    } catch {
        printErr("screenstamp: could not write apps file: \(error)")
        exit(1)
    }
}

// MARK: - Load

func launchMissingApps(entries: [WindowEntry]) {
    let running = NSWorkspace.shared.runningApplications
    let runningBundleIds = Set(running.compactMap { $0.bundleIdentifier })
    var launchedAny = false

    for entry in entries {
        if entry.type == "app" || entry.type == "pwa" {
            if !runningBundleIds.contains(entry.bundle_id) {
                print("Launching \(entry.app_name)...")
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                if let path = entry.app_path, FileManager.default.fileExists(atPath: path) {
                    task.arguments = ["-a", path]
                } else {
                    task.arguments = ["-b", entry.bundle_id]
                }
                try? task.run()
                launchedAny = true
            }
        } else if entry.type == "chrome_profile" {
            let chromeRunning = runningBundleIds.contains("com.google.Chrome")
            if !chromeRunning {
                print("Launching Google Chrome (\(entry.profile_name ?? entry.profile_dir ?? "")...)")
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                let profDir = entry.profile_dir ?? "Default"
                task.arguments = ["-na", "Google Chrome", "--args", "--profile-directory=\(profDir)"]
                try? task.run()
                launchedAny = true
            }
        }
    }

    if launchedAny {
        usleep(1_500_000)
    }
}

struct ChromeWindowRef {
    let asWinId: Int
    let title: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let cgWid: Int?
    /// Windows tied for the closest bounds when `cgWid` is nil, e.g. two fullscreen windows on one display.
    let cgCandidates: [Int]
}

// Chrome's toolbar overlays and PWA windows can sit within a few points of a browser
// window, so the closest match wins and ties are rejected.
let chromeCgBoundsTolerance = 20.0

typealias ChromeASWindow = (winId: Int, title: String, allText: String, x: Double, y: Double, w: Double, h: Double)

/// Returns nil when Chrome is running but refuses the Apple Event, so callers can tell
/// "no browser windows" apart from missing Automation permission.
func queryChromeWindowsWithIds() -> [ChromeASWindow]? {
    // Reading `URL of tabs` as one list is one Apple event per window instead of two per tab.
    let script = """
    tell application "Google Chrome"
        set AppleScript's text item delimiters to " "
        set out to ""
        repeat with w in windows
            set n to name of w
            set b to bounds of w
            set tabText to ""
            try
                set tabText to ((URL of tabs of w) as text) & " " & ((title of tabs of w) as text)
            end try
            set out to out & (id of w) & "<#COL#>" & n & "<#COL#>" & n & " " & tabText & "<#COL#>" & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b) & "<#ROW#>"
        end repeat
        return out
    end tell
    """

    var parsed: [ChromeASWindow] = []
    guard let asObj = NSAppleScript(source: script) else { return parsed }
    var err: NSDictionary?
    guard let outStr = asObj.executeAndReturnError(&err).stringValue else {
        let chromeRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty
        if let err, chromeRunning {
            let reason = err[NSAppleScript.errorMessage] as? String ?? "error \(err[NSAppleScript.errorNumber] ?? "unknown")"
            printErr("screenstamp: cannot read Google Chrome windows: \(reason). Allow control of Google Chrome in System Settings > Privacy & Security > Automation.")
            return nil
        }
        return parsed
    }
    for row in outStr.components(separatedBy: "<#ROW#>") {
        let cols = row.components(separatedBy: "<#COL#>")
        guard cols.count >= 4, let wid = Int(cols[0]) else { continue }
        let coords = cols[3].split(separator: ",").compactMap { Double($0) }
        guard coords.count == 4 else { continue }
        parsed.append((
            winId: wid,
            title: cols[1],
            allText: cols[2],
            x: coords[0],
            y: coords[1],
            w: coords[2] - coords[0],
            h: coords[3] - coords[1]
        ))
    }
    return parsed
}

/// Returns the CGWindowID closest to the given bounds, or nil when nothing is within tolerance
/// or the closest distance is shared by several windows.
func matchChromeCgWindow(x: Double, y: Double, w: Double, h: Double, among rawWins: [[String: Any]]) -> Int? {
    let closest = closestChromeCgWindows(x: x, y: y, w: w, h: h, among: rawWins)
    return closest.count == 1 ? closest[0] : nil
}

/// Returns every Chrome CGWindowID sharing the smallest bounds distance within tolerance.
func closestChromeCgWindows(x: Double, y: Double, w: Double, h: Double, among rawWins: [[String: Any]]) -> [Int] {
    var scored: [(wid: Int, diff: Double)] = []
    for rw in rawWins {
        guard (rw[kCGWindowOwnerName as String] as? String) == "Google Chrome",
              (rw[kCGWindowLayer as String] as? Int) == 0,
              let b = rw[kCGWindowBounds as String] as? [String: Any],
              let rx = b["X"] as? Double, let ry = b["Y"] as? Double,
              let rw2 = b["Width"] as? Double, let rh = b["Height"] as? Double,
              let wid = rw[kCGWindowNumber as String] as? Int else { continue }
        let diff = abs(rx - x) + abs(ry - y) + abs(rw2 - w) + abs(rh - h)
        if diff <= chromeCgBoundsTolerance {
            scored.append((wid, diff))
        }
    }
    guard let bestDiff = scored.map({ $0.diff }).min() else { return [] }
    return scored.filter { $0.diff == bestDiff }.map { $0.wid }
}

/// Attributes each titled Chrome window to the profile save would assign it, keeping the
/// best-scoring window per profile. PWA windows have no title and are excluded.
func buildChromeWindowRefs(profiles: [ChromeProfile]) -> [String: ChromeWindowRef] {
    var best: [String: (win: ChromeASWindow, score: Int)] = [:]
    for w in queryChromeWindowsWithIds() ?? [] where !w.title.isEmpty {
        let dir = resolveChromeProfile(title: w.title, text: w.allText, profiles: profiles).dir
        guard let profile = profiles.first(where: { $0.dir == dir }) else { continue }
        let score = scoreChromeProfile(title: w.title, allText: w.allText, profile: profile)
        if score > (best[dir]?.score ?? -1) {
            best[dir] = (w, score)
        }
    }

    let rawWins = (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    return best.mapValues { item in
        let win = item.win
        let closest = closestChromeCgWindows(x: win.x, y: win.y, w: win.w, h: win.h, among: rawWins)
        return ChromeWindowRef(
            asWinId: win.winId,
            title: win.title,
            x: win.x, y: win.y, w: win.w, h: win.h,
            cgWid: closest.count == 1 ? closest[0] : nil,
            cgCandidates: closest.count > 1 ? closest : []
        )
    }
}

// Window IDs, titles and profile attribution do not change while a restore runs, so one query serves the whole run.
var chromeWindowRefCache: [String: ChromeWindowRef]? = nil

func locateChromeWindow(profileDir: String, profiles: [ChromeProfile]) -> ChromeWindowRef? {
    if chromeWindowRefCache == nil {
        chromeWindowRefCache = buildChromeWindowRefs(profiles: profiles)
    }
    return chromeWindowRefCache?[profileDir]
}

/// Extracts the profile label Chrome appends to native window titles, e.g.
/// "Page - Google Chrome – Alireza (Spotify)" -> "spotify", "Page - Google Chrome – Alireza" -> "alireza".
func chromeProfileLabel(fromAXTitle title: String) -> String? {
    guard let range = title.range(of: "Google Chrome", options: .backwards) else { return nil }
    let suffix = title[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " -–—"))
    guard !suffix.isEmpty else { return nil }
    if suffix.hasSuffix(")"), let open = suffix.range(of: "(", options: .backwards) {
        let inner = suffix[open.upperBound..<suffix.index(before: suffix.endIndex)]
        return inner.trimmingCharacters(in: .whitespaces).lowercased()
    }
    return suffix.lowercased()
}

func collectAXWindows(pid: pid_t) -> [AXUIElement] {
    let axApp = AXUIElementCreateApplication(pid)
    var result: [AXUIElement] = []
    var seen = Set<CFHashCode>()
    func add(_ el: AXUIElement) {
        let h = CFHash(el)
        if seen.insert(h).inserted { result.append(el) }
    }
    var winsRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
       let wins = winsRef as? [AXUIElement] {
        wins.forEach { add($0) }
    }
    for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref) == .success, let r = ref {
            add(r as! AXUIElement)
        }
    }
    return result
}

/// Picks the AX element for `ref` only on positive evidence: the same CGWindowID, or a
/// unique window whose title starts with the active tab title and carries the target profile label.
func matchChromeAXWindow(ref: ChromeWindowRef, profileName: String, candidates: [AXUIElement]) -> AXUIElement? {
    if let cgWid = ref.cgWid {
        for w in candidates where getCGWindowId(for: w).map(Int.init) == cgWid {
            return w
        }
    }

    guard !ref.title.isEmpty else { return nil }
    let targetLabel = profileName.lowercased()
    let titleMatches = candidates.filter { w in
        var tVal: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tVal)
        let axTitle = (tVal as? String) ?? ""
        return axTitle.hasPrefix(ref.title) && chromeProfileLabel(fromAXTitle: axTitle) == targetLabel
    }
    return titleMatches.count == 1 ? titleMatches[0] : nil
}

// MARK: - Waiting and window state

/// Polls `condition` until it holds or `timeout` seconds pass.
@discardableResult
func waitUntil(timeout: Double, interval: Double = 0.05, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        usleep(useconds_t(interval * 1_000_000))
    }
}

// AX reports the new fullscreen state and the new space exists before the space
// transition animation finishes; starting the next window operation inside it is unreliable.
let fullscreenTransitionSettle = 0.2

func axFullScreen(_ w: AXUIElement) -> Bool? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, "AXFullScreen" as CFString, &ref) == .success else { return nil }
    return ref as? Bool
}

func axFrame(_ w: AXUIElement) -> CGRect? {
    var pRef: CFTypeRef?
    var sRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pRef) == .success,
          AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sRef) == .success,
          let p = pRef, let s = sRef else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

@discardableResult
func setAXFrame(_ w: AXUIElement, _ rect: CGRect) -> Bool {
    var pt = rect.origin
    var sz = rect.size
    guard let axPos = AXValueCreate(.cgPoint, &pt), let axSize = AXValueCreate(.cgSize, &sz) else { return false }
    // Resizing first can push the window off the target display, so position is applied on both sides of the resize.
    let e1 = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axPos)
    let e2 = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, axSize)
    let e3 = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axPos)
    return e1 == .success || e2 == .success || e3 == .success
}

func frameOrigin(_ w: AXUIElement, isNear target: CGPoint, tolerance: Double = 25.0) -> Bool {
    guard let f = axFrame(w) else { return false }
    return abs(f.origin.x - target.x) < tolerance && abs(f.origin.y - target.y) < tolerance
}

func waitForStableFrame(_ w: AXUIElement, timeout: Double) {
    var last = axFrame(w)
    var stableReads = 0
    waitUntil(timeout: timeout) {
        let cur = axFrame(w)
        if cur == last { stableReads += 1 } else { stableReads = 0 }
        last = cur
        return stableReads >= 2
    }
}

func displayRolesByUUID(displays: [String: DisplayGeom]) -> [String: String] {
    var displayCount: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &displayCount)
    var dList = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
    CGGetOnlineDisplayList(displayCount, &dList, &displayCount)

    var uuidToRole: [String: String] = [:]
    for d in dList {
        guard let uuidRef = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() else { continue }
        let uuidStr = CFUUIDCreateString(nil, uuidRef) as String
        let bounds = CGDisplayBounds(d)
        if let role = findDisplayRole(x: bounds.origin.x, y: bounds.origin.y, w: bounds.width, h: bounds.height, displays: displays) {
            uuidToRole[uuidStr] = role
        }
    }
    return uuidToRole
}

func currentSpaceId(display dispId: String) -> UInt64? {
    guard let spacesArr = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] else { return nil }
    for d in spacesArr where (d["Display Identifier"] as? String) == dispId {
        return (d["Current Space"] as? [String: Any])?["id64"] as? UInt64
    }
    return nil
}

func switchToSpace(_ space: (dispId: String, spaceId: UInt64)) {
    if currentSpaceId(display: space.dispId) == space.spaceId { return }
    CGSManagedDisplaySetCurrentSpace(CGSMainConnectionID(), space.dispId as CFString, space.spaceId)
    waitUntil(timeout: 1.0) { currentSpaceId(display: space.dispId) == space.spaceId }
}

// MARK: - Window acquisition

typealias WindowIsOrderedInFunc = @convention(c) (CGSConnectionID, UInt32, UnsafeMutablePointer<Bool>) -> Int32
private let windowIsOrderedInFunc: WindowIsOrderedInFunc? = {
    guard let handle = dlopen(nil, RTLD_NOW),
          let sym = dlsym(handle, "SLSWindowIsOrderedIn") ?? dlsym(handle, "CGSWindowIsOrderedIn") else { return nil }
    return unsafeBitCast(sym, to: WindowIsOrderedInFunc.self)
}()

/// Closed windows of apps that keep running stay in the window list; only ordered-in
/// windows are open, whichever space they are on.
func isWindowOrderedIn(_ wid: Int) -> Bool {
    guard let fn = windowIsOrderedInFunc else { return true }
    var orderedIn = false
    return fn(CGSMainConnectionID(), UInt32(wid), &orderedIn) == 0 ? orderedIn : true
}

func openWindowIds(pid: pid_t) -> [Int] {
    let rawWins = (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    return rawWins.compactMap { rw in
        guard (rw[kCGWindowOwnerPID as String] as? pid_t) == pid,
              (rw[kCGWindowLayer as String] as? Int) == 0,
              let wid = rw[kCGWindowNumber as String] as? Int,
              let b = rw[kCGWindowBounds as String] as? [String: Any],
              (b["Width"] as? Double ?? 0) >= 250, (b["Height"] as? Double ?? 0) >= 150,
              isWindowOrderedIn(wid) else { return nil }
        return wid
    }
}

@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(_ cid: CGSConnectionID, _ mask: Int32, _ wids: CFArray) -> Unmanaged<CFArray>?

/// Locates the space holding any window, including ordinary desktop windows.
func spaceLocation(ofWindow wid: Int) -> (dispId: String, spaceId: UInt64)? {
    let cid = CGSMainConnectionID()
    guard let ids = CGSCopySpacesForWindows(cid, 7, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber],
          let spaceId = ids.first?.uint64Value,
          let spacesArr = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else { return nil }
    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String else { continue }
        if (d["Spaces"] as? [[String: Any]] ?? []).contains(where: { ($0["id64"] as? UInt64) == spaceId }) {
            return (dispId, spaceId)
        }
    }
    return nil
}

func activateChromeWindow(profileDir: String, profiles: [ChromeProfile]) -> (win: AXUIElement?, winId: Int?) {
    guard let targetProfile = profiles.first(where: { $0.dir == profileDir }),
          let ref = locateChromeWindow(profileDir: profileDir, profiles: profiles) else {
        return (nil, nil)
    }

    guard let chrome = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }) else {
        return (nil, ref.asWinId)
    }
    let pid = chrome.processIdentifier

    func matchVisible() -> AXUIElement? {
        matchChromeAXWindow(ref: ref, profileName: targetProfile.name, candidates: collectAXWindows(pid: pid))
    }

    if let cgWid = ref.cgWid,
       let spaceInfo = findSpaceForWindowOrCoords(wid: cgWid, x: ref.x + ref.w / 2.0, y: ref.y + ref.h / 2.0) {
        switchToSpace(spaceInfo)
    }
    // A window on a visible space can be matched without raising it.
    if let win = matchVisible() {
        return (win, ref.asWinId)
    }

    // With tied bounds, show each tied window's space in turn and let the title decide.
    for candidate in ref.cgCandidates {
        guard let spaceInfo = findSpaceForWindowId(candidate) else { continue }
        switchToSpace(spaceInfo)
        var found: AXUIElement? = nil
        waitUntil(timeout: 0.5) {
            found = matchVisible()
            return found != nil
        }
        if let win = found {
            if let wid = getCGWindowId(for: win).map(Int.init) {
                chromeWindowRefCache?[profileDir] = ChromeWindowRef(
                    asWinId: ref.asWinId, title: ref.title,
                    x: ref.x, y: ref.y, w: ref.w, h: ref.h,
                    cgWid: wid, cgCandidates: []
                )
            }
            return (win, ref.asWinId)
        }
    }

    chrome.activate()
    let actScript = """
    tell application "Google Chrome"
        activate
        repeat with w in windows
            if (id of w) is \(ref.asWinId) then
                set index of w to 1
                exit repeat
            end if
        end repeat
    end tell
    """
    if let asObj = NSAppleScript(source: actScript) {
        var err: NSDictionary?
        _ = asObj.executeAndReturnError(&err)
    }

    // AX only lists windows on spaces that are currently shown, and raising a window
    // on another space switches to it asynchronously.
    var found: AXUIElement? = nil
    waitUntil(timeout: 2.0) {
        found = matchVisible()
        return found != nil
    }
    return (found, ref.asWinId)
}

func acquireAppWindow(_ app: NSRunningApplication, openWids: [Int]) -> AXUIElement? {
    if let spaceInfo = findSpaceForPid(app.processIdentifier) ?? openWids.lazy.compactMap(spaceLocation(ofWindow:)).first {
        switchToSpace(spaceInfo)
    }
    let appElement = AXUIElementCreateApplication(app.processIdentifier)

    func lookup() -> AXUIElement? {
        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let main = mainRef {
            return (main as! AXUIElement)
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &winRef) == .success,
           let wins = winRef as? [AXUIElement], !wins.isEmpty {
            return findStandardWindow(in: wins) ?? wins.first
        }
        return nil
    }

    if let w = lookup() { return w }
    app.activate()
    var found: AXUIElement? = nil
    waitUntil(timeout: 0.8) {
        found = lookup()
        return found != nil
    }
    return found
}

/// Finds the AX element for a window ID again; exiting fullscreen can invalidate the old element.
func refreshAXWindow(pid: pid_t, cgWid: Int?, fallback: AXUIElement) -> AXUIElement {
    guard let wid = cgWid else { return fallback }
    var found: AXUIElement? = nil
    waitUntil(timeout: 1.0) {
        found = collectAXWindows(pid: pid).first { getCGWindowId(for: $0).map(Int.init) == wid }
        return found != nil
    }
    return found ?? fallback
}

// MARK: - Fullscreen transitions

func exitFullScreen(_ win: AXUIElement, pid: pid_t, cgWid: Int?) -> AXUIElement {
    AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
    waitUntil(timeout: 3.0) {
        axFullScreen(win) != true && (cgWid.map { findSpaceForWindowId($0) == nil } ?? true)
    }
    let live = refreshAXWindow(pid: pid, cgWid: cgWid, fallback: win)
    waitForStableFrame(live, timeout: 1.5)
    usleep(useconds_t(fullscreenTransitionSettle * 1_000_000))
    return live
}

func enterFullScreen(_ win: AXUIElement, cgWid: Int?) {
    AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
    waitUntil(timeout: 3.0) {
        axFullScreen(win) == true && (cgWid.map { findSpaceForWindowId($0) != nil } ?? true)
    }
    waitForStableFrame(win, timeout: 1.5)
    usleep(useconds_t(fullscreenTransitionSettle * 1_000_000))
}

/// Moves a window with AX and falls back to AppleScript only when AX does not land it,
/// which happens for some Chrome and iTerm2 windows moved across displays.
func moveWindow(_ win: AXUIElement, to rect: CGRect, entry: WindowEntry, chromeASWinId: Int?) {
    setAXFrame(win, rect)
    if waitUntil(timeout: 0.5, { frameOrigin(win, isNear: rect.origin) }) {
        return
    }

    let bounds = "{\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.maxX)), \(Int(rect.maxY))}"
    let script: String
    if entry.type == "chrome_profile", let wid = chromeASWinId {
        script = """
        tell application "Google Chrome"
            repeat with w in windows
                if (id of w) is \(wid) then
                    set bounds of w to \(bounds)
                    exit repeat
                end if
            end repeat
        end tell
        """
    } else if entry.bundle_id == "com.googlecode.iterm2" {
        script = """
        tell application "iTerm2"
            try
                set bounds of current window to \(bounds)
            end try
        end tell
        """
    } else {
        return
    }
    if let asObj = NSAppleScript(source: script) {
        var err: NSDictionary?
        _ = asObj.executeAndReturnError(&err)
    }
    waitUntil(timeout: 0.5) { frameOrigin(win, isNear: rect.origin) }
}

// MARK: - Placement checks

func targetRect(for entry: WindowEntry, on geom: DisplayGeom) -> CGRect {
    if entry.fullscreen {
        // A windowed frame on the target display; fullscreen then claims that display.
        return CGRect(x: geom.x + 100.0, y: geom.y + 100.0, width: min(1400.0, geom.w * 0.8), height: min(900.0, geom.h * 0.8))
    }
    return CGRect(x: geom.x + entry.rel_x * geom.w, y: geom.y + entry.rel_y * geom.h, width: entry.rel_w * geom.w, height: entry.rel_h * geom.h)
}

/// Checks placement from WindowServer state alone, so placed windows are skipped without switching spaces or activating apps.
func isAlreadyPlaced(entry: WindowEntry, pid: pid_t, chromeCgWid: Int?, geom: DisplayGeom, uuidToRole: [String: String]) -> Bool {
    if entry.type == "chrome_profile" && chromeCgWid == nil { return false }
    guard let spacesArr = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] else { return false }

    var fullscreenWids = Set<Int>()
    var fullscreenOnTarget = false
    for d in spacesArr {
        let role = (d["Display Identifier"] as? String).flatMap { uuidToRole[$0] }
        for sp in (d["Spaces"] as? [[String: Any]] ?? []) where (sp["type"] as? Int) == 4 {
            let fsWid = sp["fs_wid"] as? Int ?? 0
            fullscreenWids.insert(fsWid)
            let isThisWindow = chromeCgWid.map { $0 == fsWid } ?? ((sp["pid"] as? pid_t) == pid)
            if isThisWindow && role == entry.display_role {
                fullscreenOnTarget = true
            }
        }
    }

    if entry.fullscreen {
        return fullscreenOnTarget
    }

    let target = targetRect(for: entry, on: geom)
    let rawWins = (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    for rw in rawWins {
        guard (rw[kCGWindowLayer as String] as? Int) == 0,
              let wid = rw[kCGWindowNumber as String] as? Int,
              let b = rw[kCGWindowBounds as String] as? [String: Any],
              let x = b["X"] as? Double, let y = b["Y"] as? Double,
              let w = b["Width"] as? Double, let h = b["Height"] as? Double,
              w >= 250, h >= 150 else { continue }
        if let cg = chromeCgWid {
            guard wid == cg else { continue }
        } else {
            guard (rw[kCGWindowOwnerPID as String] as? pid_t) == pid else { continue }
        }
        if !fullscreenWids.contains(wid) && isWindowOrderedIn(wid) && abs(x - target.minX) < 25 && abs(y - target.minY) < 25 {
            return true
        }
    }
    return false
}

/// Fullscreen spaces are appended after the last space of their display, so the saved order
/// holds for the longest correctly ordered prefix; every fullscreen window after the first
/// out-of-place one has to leave fullscreen and re-enter in order. Entries without a
/// fullscreen space are ignored here: an app with no open window would otherwise force
/// the windows after it to cycle on every run.
func fullscreenEntriesToCycle(displays: [String: DisplayGeom], sortedEntries: [WindowEntry], running: [NSRunningApplication], chromeProfiles: [ChromeProfile]) -> Set<Int> {
    var toCycle = Set<Int>()
    guard let spacesArr = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] else { return toCycle }
    let uuidToRole = displayRolesByUUID(displays: displays)

    var roleToSpaces: [String: [(wid: Int, pid: pid_t, spaceIdx: Int)]] = [:]
    for d in spacesArr {
        guard let dispId = d["Display Identifier"] as? String,
              let role = uuidToRole[dispId],
              let sps = d["Spaces"] as? [[String: Any]] else { continue }
        roleToSpaces[role] = sps.enumerated().compactMap { idx, sp in
            guard (sp["type"] as? Int) == 4 else { return nil }
            return (wid: sp["fs_wid"] as? Int ?? 0, pid: sp["pid"] as? pid_t ?? 0, spaceIdx: idx)
        }
    }

    let roles = Set(sortedEntries.filter { $0.fullscreen }.map { $0.display_role })
    for role in roles {
        let curSpaces = roleToSpaces[role] ?? []
        var lastIdx = -1
        var ordered = true
        for (i, entry) in sortedEntries.enumerated() where entry.display_role == role && entry.fullscreen {
            let spaceIdx: Int?
            if entry.type == "chrome_profile" {
                // Every Chrome profile window shares one pid, so only the window ID identifies its space.
                let cgWid = locateChromeWindow(profileDir: entry.profile_dir ?? "Default", profiles: chromeProfiles)?.cgWid
                spaceIdx = cgWid.flatMap { wid in curSpaces.first(where: { $0.wid == wid })?.spaceIdx }
            } else {
                let pid = runningApp(for: entry, in: running)?.processIdentifier ?? 0
                spaceIdx = curSpaces.first(where: { $0.pid == pid })?.spaceIdx
            }

            guard let s = spaceIdx else { continue }
            if ordered && s > lastIdx {
                lastIdx = s
                continue
            }
            ordered = false
            toCycle.insert(i)
        }
    }
    return toCycle
}

func runningApp(for entry: WindowEntry, in running: [NSRunningApplication]) -> NSRunningApplication? {
    switch entry.type {
    case "chrome_profile":
        return running.first { $0.bundleIdentifier == "com.google.Chrome" }
    case "pwa":
        return running.first { $0.bundleIdentifier == entry.bundle_id || $0.localizedName == entry.app_name }
    default:
        return running.first { $0.bundleIdentifier == entry.bundle_id }
    }
}

// MARK: - Restore

func restoreApps(displaysPath: String, inputPath: String) {
    if !checkAccessibility(prompt: true) {
        printErr("screenstamp: Accessibility permissions are not yet enabled. Enable them in System Settings, then retry.")
        exit(1)
    }

    let displays = parseDisplays(from: displaysPath)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: inputPath)),
          let entries = try? JSONDecoder().decode([WindowEntry].self, from: data) else {
        printErr("screenstamp: could not read apps file from \(inputPath)")
        exit(1)
    }

    launchMissingApps(entries: entries)

    let running = NSWorkspace.shared.runningApplications
    let chromeProfiles = loadChromeProfiles(cacheDir: (inputPath as NSString).deletingLastPathComponent) ?? []
    let uuidToRole = displayRolesByUUID(displays: displays)

    var sortedEntries = entries
    sortedEntries.sort {
        if $0.display_role != $1.display_role {
            if $0.display_role.hasPrefix("external") && $1.display_role.hasPrefix("builtin") {
                return true
            }
            if $0.display_role.hasPrefix("builtin") && $1.display_role.hasPrefix("external") {
                return false
            }
            return $0.display_role < $1.display_role
        }
        let s0 = $0.rel_space ?? 0
        let s1 = $1.rel_space ?? 0
        if s0 != s1 {
            return s0 < s1
        }
        return $0.app_name < $1.app_name
    }

    func acquireWindow(_ entry: WindowEntry, app: NSRunningApplication) -> (win: AXUIElement?, chromeASWinId: Int?) {
        if entry.type == "chrome_profile" {
            let res = activateChromeWindow(profileDir: entry.profile_dir ?? "Default", profiles: chromeProfiles)
            return (res.win, res.winId)
        }
        return (acquireAppWindow(app, openWids: openWindowIds(pid: app.processIdentifier)), nil)
    }

    func hasOpenWindow(_ entry: WindowEntry, app: NSRunningApplication) -> Bool {
        if entry.type == "chrome_profile" {
            return locateChromeWindow(profileDir: entry.profile_dir ?? "Default", profiles: chromeProfiles) != nil
        }
        return !openWindowIds(pid: app.processIdentifier).isEmpty
    }

    let toCycle = fullscreenEntriesToCycle(displays: displays, sortedEntries: sortedEntries, running: running, chromeProfiles: chromeProfiles)
    for i in toCycle.sorted() {
        let entry = sortedEntries[i]
        guard let app = runningApp(for: entry, in: running),
              let win = acquireWindow(entry, app: app).win,
              axFullScreen(win) == true else { continue }
        let cgWid = getCGWindowId(for: win).map(Int.init)
        _ = exitFullScreen(win, pid: app.processIdentifier, cgWid: cgWid)
    }

    var skipped: [Int: String] = [:]
    for (i, entry) in sortedEntries.enumerated() {
        guard displays[entry.display_role] != nil else {
            skipped[i] = "display not connected"
            continue
        }
        let geom = displays[entry.display_role]!
        guard let targetApp = runningApp(for: entry, in: running) else {
            skipped[i] = "not running"
            continue
        }

        guard hasOpenWindow(entry, app: targetApp) else {
            skipped[i] = "no open window"
            continue
        }

        let chromeCgWid = entry.type == "chrome_profile"
            ? locateChromeWindow(profileDir: entry.profile_dir ?? "Default", profiles: chromeProfiles)?.cgWid
            : nil
        if !toCycle.contains(i) && isAlreadyPlaced(entry: entry, pid: targetApp.processIdentifier, chromeCgWid: chromeCgWid, geom: geom, uuidToRole: uuidToRole) {
            continue
        }

        let acquired = acquireWindow(entry, app: targetApp)
        guard let win = acquired.win else {
            skipped[i] = "window not identified"
            continue
        }

        let cgWid = chromeCgWid ?? getCGWindowId(for: win).map(Int.init)
        let isFs = axFullScreen(win) ?? false
        let curPos = axFrame(win)?.origin ?? .zero
        let onDisplay = curPos.x >= (geom.x - 50.0) && curPos.x < (geom.x + geom.w) &&
                        curPos.y >= (geom.y - 50.0) && curPos.y < (geom.y + geom.h)
        let rect = targetRect(for: entry, on: geom)

        if entry.fullscreen {
            if isFs && onDisplay && !toCycle.contains(i) {
                continue
            }
        } else if !isFs && onDisplay && abs(curPos.x - rect.minX) < 25 && abs(curPos.y - rect.minY) < 25 {
            continue
        }

        targetApp.activate()
        var liveWin = win
        if isFs {
            liveWin = exitFullScreen(win, pid: targetApp.processIdentifier, cgWid: cgWid)
        }
        moveWindow(liveWin, to: rect, entry: entry, chromeASWinId: acquired.chromeASWinId)
        if entry.fullscreen {
            enterFullScreen(liveWin, cgWid: cgWid)
        }
    }

    printAppSummary(entries: sortedEntries, action: "Restored", skipped: skipped)
}

// MARK: - Main

let args = CommandLine.arguments

guard args.count >= 2 else {
    printErr("Usage:")
    printErr("  screenstamp-app-helper permissions")
    printErr("  screenstamp-app-helper save <displays.json> <output.apps>")
    printErr("  screenstamp-app-helper load <displays.json> <input.apps>")
    exit(2)
}

let mode = args[1]

switch mode {
case "permissions":
    if checkAccessibility(prompt: true) {
        print("Accessibility permissions: OK")
        exit(0)
    } else {
        exit(1)
    }
case "save":
    guard args.count >= 4 else {
        printErr("Usage: screenstamp-app-helper save <displays.json> <output.apps>")
        exit(2)
    }
    saveApps(displaysPath: args[2], outputPath: args[3])
case "load":
    guard args.count >= 4 else {
        printErr("Usage: screenstamp-app-helper load <displays.json> <input.apps>")
        exit(2)
    }
    restoreApps(displaysPath: args[2], inputPath: args[3])
default:
    printErr("unknown mode: \(mode)")
    exit(2)
}
