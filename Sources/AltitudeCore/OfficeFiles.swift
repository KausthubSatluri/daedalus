import AppKit
import Foundation

/// Spreadsheets and presentations made as files and opened, instead of filled in cell by cell (49 actions and five looks for a small table).
public enum OfficeFiles {
    public static func csv(_ rows: [[Any]]) -> String {
        rows.map { r in r.map { c in
            let s = (c as? String) ?? (c is NSNull ? "" : "\(c)")
            return s.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    static func folder() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Daedalus-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
    }
    static func fileName(_ s: String) -> String {
        let t = s.map { "/:\\\n".contains($0) ? " " : $0 }; return String(String(t).trimmingCharacters(in: .whitespaces).prefix(60)).isEmpty ? "Untitled" : String(String(t).trimmingCharacters(in: .whitespaces).prefix(60))
    }

    /// Opens a file in an app and waits until its window is there. Nil when it is.
    static func open(_ file: URL, in name: String) async -> String? {
        guard let url = QuickCommand.findApp(name.lowercased()) else { return "no app named \"\(name)\"" }
        func windows(_ pid: pid_t) -> [AXUIElement] {
            let ax = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(ax, 0.4)
            return (UIElements.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        }
        // An older window with the same title isn't this file.
        let before = NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }.map { windows($0.processIdentifier) } ?? []
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        guard let app = try? await NSWorkspace.shared.open([file], withApplicationAt: url, configuration: cfg) else { return "\(name) couldn't open the file" }
        let want = file.deletingPathExtension().lastPathComponent.lowercased(), start = Date()
        while Date().timeIntervalSince(start) < 12 {
            for w in windows(app.processIdentifier) where !before.contains(where: { CFEqual($0, w) }) && (UIElements.attr(w, kAXTitleAttribute) as? String)?.lowercased().contains(want) == true { return nil }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        return "\(name) was given the file, but its window hasn't appeared: look"
    }

    static func sheet(app: String, rows: [[Any]], title: String) async -> String? {
        let f = folder().appendingPathComponent(fileName(title) + ".csv")
        do { try Data(("\u{feff}" + csv(rows)).utf8).write(to: f) } catch { return "the table couldn't be written" }
        return await open(f, in: app)
    }

    static func deck(app: String, slides: [[String: Any]], title: String) async -> String? {
        let dir = folder(), tree = dir.appendingPathComponent("p"), f = dir.appendingPathComponent(fileName(title) + ".pptx")
        for (path, text) in pptx(slides) {
            let u = tree.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try Data(text.utf8).write(to: u) } catch { return "the slides couldn't be written" }
        }
        let z = Process(); z.executableURL = URL(fileURLWithPath: "/usr/bin/zip"); z.currentDirectoryURL = tree; z.arguments = ["-q", "-X", "-r", f.path, "[Content_Types].xml", "_rels", "ppt"]
        do { try z.run() } catch { return "the slides couldn't be packed" }
        z.waitUntilExit()
        return z.terminationStatus == 0 ? await open(f, in: app) : "the slides couldn't be packed"
    }

    static func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }

    /// A plain, readable deck: a dark title slide, then light slides with a heading, an accent line and points.
    public static func pptx(_ slides: [[String: Any]]) -> [String: String] {
        let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n", ns = "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\""
        let rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships", ct = "application/vnd.openxmlformats-officedocument.presentationml."
        func rels(_ r: [(String, String)]) -> String { head + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + r.enumerated().map { "<Relationship Id=\"rId\($0 + 1)\" Type=\"\(rel)/\($1.0)\" Target=\"\($1.1)\"/>" }.joined() + "</Relationships>" }
        let empty = "<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>"
        func box(_ id: Int, _ name: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ paras: [String], size: Int, color: String, bold: Bool, bullets: Bool, anchor: String) -> String {
            "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"\(name)\"/><p:cNvSpPr txBox=\"1\"/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"\(x)\" y=\"\(y)\"/><a:ext cx=\"\(w)\" cy=\"\(h)\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:noFill/></p:spPr><p:txBody><a:bodyPr wrap=\"square\" anchor=\"\(anchor)\"><a:normAutofit/></a:bodyPr><a:lstStyle/>"
            + paras.map { "<a:p><a:pPr\(bullets ? " marL=\"342900\" indent=\"-342900\"" : "")>\(bullets ? "<a:spcAft><a:spcPts val=\"1400\"/></a:spcAft><a:buFont typeface=\"Arial\"/><a:buChar char=\"•\"/>" : "<a:buNone/>")</a:pPr><a:r><a:rPr lang=\"en-US\" sz=\"\(size)\"\(bold ? " b=\"1\"" : "")><a:solidFill><a:srgbClr val=\"\(color)\"/></a:solidFill><a:latin typeface=\"Helvetica Neue\"/></a:rPr><a:t>\(esc($0))</a:t></a:r></a:p>" }.joined() + "</p:txBody></p:sp>"
        }
        var out: [String: String] = [:]
        for (i, s) in slides.enumerated() {
            let t = s["title"] as? String ?? "", lines = ((s["points"] ?? s["body"]) as? [String]) ?? ((s["points"] ?? s["body"]) as? String).map { $0.split(separator: "\n").map(String.init) } ?? []
            let first = i == 0 && lines.count <= 2
            let long = lines.joined().count > 420
            let body = first
                ? box(2, "Title", 900000, 2100000, 10392000, 1500000, [t], size: 5400, color: "FFFFFF", bold: true, bullets: false, anchor: "b") + (lines.isEmpty ? "" : box(3, "Subtitle", 900000, 3750000, 10392000, 1100000, lines, size: 2400, color: "F2B84B", bold: false, bullets: false, anchor: "t"))
                : box(2, "Title", 800000, 500000, 10592000, 1000000, [t], size: 3800, color: "16233B", bold: true, bullets: false, anchor: "b")
                  + "<p:sp><p:nvSpPr><p:cNvPr id=\"4\" name=\"Line\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"890000\" y=\"1580000\"/><a:ext cx=\"1300000\" cy=\"55000\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:solidFill><a:srgbClr val=\"F2B84B\"/></a:solidFill></p:spPr></p:sp>"
                  + box(3, "Points", 800000, 1900000, 10592000, 4300000, lines, size: long ? 2400 : 2800, color: "2B3950", bold: false, bullets: lines.count > 1, anchor: "t")
            out["ppt/slides/slide\(i + 1).xml"] = head + "<p:sld \(ns)><p:cSld><p:bg><p:bgPr><a:solidFill><a:srgbClr val=\"\(first ? "16233B" : "FAF8F3")\"/></a:solidFill><a:effectLst/></p:bgPr></p:bg><p:spTree>\(empty)\(body)</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>"
            out["ppt/slides/_rels/slide\(i + 1).xml.rels"] = rels([("slideLayout", "../slideLayouts/slideLayout1.xml")])
        }
        let n = slides.count
        out["[Content_Types].xml"] = head + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/ppt/presentation.xml\" ContentType=\"\(ct)presentation.main+xml\"/><Override PartName=\"/ppt/slideMasters/slideMaster1.xml\" ContentType=\"\(ct)slideMaster+xml\"/><Override PartName=\"/ppt/slideLayouts/slideLayout1.xml\" ContentType=\"\(ct)slideLayout+xml\"/><Override PartName=\"/ppt/theme/theme1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.theme+xml\"/>" + (1...max(1, n)).map { "<Override PartName=\"/ppt/slides/slide\($0).xml\" ContentType=\"\(ct)slide+xml\"/>" }.joined() + "</Types>"
        out["_rels/.rels"] = rels([("officeDocument", "ppt/presentation.xml")])
        out["ppt/_rels/presentation.xml.rels"] = rels([("slideMaster", "slideMasters/slideMaster1.xml")] + (1...max(1, n)).map { ("slide", "slides/slide\($0).xml") })
        out["ppt/presentation.xml"] = head + "<p:presentation \(ns)><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst><p:sldIdLst>" + (0..<n).map { "<p:sldId id=\"\(256 + $0)\" r:id=\"rId\($0 + 2)\"/>" }.joined() + "</p:sldIdLst><p:sldSz cx=\"12192000\" cy=\"6858000\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>"
        out["ppt/slideMasters/slideMaster1.xml"] = head + "<p:sldMaster \(ns)><p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>\(empty)</p:spTree></p:cSld><p:clrMap bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\"/><p:sldLayoutIdLst><p:sldLayoutId id=\"2147483649\" r:id=\"rId1\"/></p:sldLayoutIdLst></p:sldMaster>"
        out["ppt/slideMasters/_rels/slideMaster1.xml.rels"] = rels([("slideLayout", "../slideLayouts/slideLayout1.xml"), ("theme", "../theme/theme1.xml")])
        out["ppt/slideLayouts/slideLayout1.xml"] = head + "<p:sldLayout \(ns) type=\"blank\"><p:cSld name=\"Blank\"><p:spTree>\(empty)</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>"
        out["ppt/slideLayouts/_rels/slideLayout1.xml.rels"] = rels([("slideMaster", "../slideMasters/slideMaster1.xml")])
        let colors = [("dk1", "16233B"), ("lt1", "FFFFFF"), ("dk2", "2B3950"), ("lt2", "FAF8F3"), ("accent1", "F2B84B"), ("accent2", "2F6DB5"), ("accent3", "D9583B"), ("accent4", "4C9A78"), ("accent5", "8A6FB0"), ("accent6", "6B7A90"), ("hlink", "2F6DB5"), ("folHlink", "8A6FB0")]
        let fill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>", font = "<a:latin typeface=\"Helvetica Neue\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/>"
        out["ppt/theme/theme1.xml"] = head + "<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"Daedalus\"><a:themeElements><a:clrScheme name=\"D\">" + colors.map { "<a:\($0.0)><a:srgbClr val=\"\($0.1)\"/></a:\($0.0)>" }.joined() + "</a:clrScheme><a:fontScheme name=\"D\"><a:majorFont>\(font)</a:majorFont><a:minorFont>\(font)</a:minorFont></a:fontScheme><a:fmtScheme name=\"D\"><a:fillStyleLst>\(fill)\(fill)\(fill)</a:fillStyleLst><a:lnStyleLst>" + String(repeating: "<a:ln w=\"6350\">\(fill)</a:ln>", count: 3) + "</a:lnStyleLst><a:effectStyleLst>" + String(repeating: "<a:effectStyle><a:effectLst/></a:effectStyle>", count: 3) + "</a:effectStyleLst><a:bgFillStyleLst>\(fill)\(fill)\(fill)</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>"
        return out
    }
}
