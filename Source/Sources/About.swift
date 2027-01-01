import AppKit
import SwiftUI

// A menu bar app has no standard File menu to handle Close Window.
private final class InfoWindow:NSWindow {
    override func performKeyEquivalent(with event:NSEvent)->Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {performClose(nil);return true}
        return super.performKeyEquivalent(with:event)
    }
}

@MainActor
final class SonataAbout {
    private var panel:NSWindow?
    private var reader:NSWindow?
    private var history:[URL]=[]
    private func navigate(_ target:URL?){
        if let next=target {history.append(next)}
        else if history.count>1 {history.removeLast()}
        guard let page=history.last else{return}
        reader?.title=NoticeReader.title(page)
        let view=NoticeReader(page:page,canGoBack:history.count>1){[weak self] url in self?.navigate(url)}
        reader?.contentView=NSHostingView(rootView:view)
    }
    func show(){
        if panel == nil {
            let view=AboutCard { [weak self] page in self?.open(page) }
            let window=InfoWindow(contentViewController:NSHostingController(rootView:view))
            window.title="About Sonata"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent=true
            window.styleMask=[.titled,.closable,.fullSizeContentView]
            window.isMovableByWindowBackground=true
            window.isReleasedWhenClosed=false
            window.center()
            panel=window
        }
        NSApp.activate(ignoringOtherApps:true)
        panel?.makeKeyAndOrderFront(nil)
    }
    private func open(_ page:String){
        if reader==nil {
            let window=InfoWindow(contentRect:NSRect(x:0,y:0,width:704,height:630),
                                styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            window.title="Sonata Documentation"
            window.contentMinSize=NSSize(width:470,height:320)
            window.isReleasedWhenClosed=false
            window.center()
            if let panel=panel,let screen=panel.screen {
                let bounds=screen.visibleFrame
                let width=panel.frame.width+window.frame.width+22
                if bounds.width>width+20 {
                    let x=bounds.midX-width/2
                    panel.setFrameOrigin(NSPoint(x:x,y:panel.frame.minY))
                    window.setFrameOrigin(NSPoint(x:x+panel.frame.width+22,y:window.frame.minY))
                }
            }
            reader=window
        }
        let url=NoticeReader.root.appendingPathComponent(page)
        history=[]
        navigate(url)
        reader?.makeKeyAndOrderFront(nil)
    }
}

struct AboutCard:View {
    let open:(String)->Void
    private let info=Bundle.main.infoDictionary ?? [:]
    @Environment(\.colorScheme) private var scheme
    private var color:Color {scheme == .dark ? Color(red:0.28,green:0.83,blue:0.80) : Color(red:0.00,green:0.40,blue:0.42)}
    private func link(_ label:String,_ file:String)->some View {
        Button {open(file)} label: {Text(label).foregroundStyle(color).fontWeight(.medium)}.buttonStyle(.plain)
    }
    var body:some View {
        VStack(spacing:0){
            Image(nsImage:NSApp.applicationIconImage).resizable().scaledToFit().frame(width:100,height:100)
            Text("Sonata").font(.system(size:31,weight:.semibold,design:.rounded))
            Text("Version \(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? ""))")
                .foregroundStyle(.secondary).padding(.top,3)
            VStack(spacing:10){
                link("Third-Party Licenses","Legal")
                link("Open Source Projects","THIRD_PARTY_NOTICES.md")
                link("Privacy & Permissions","PRIVACY.md")
                link("Sonata MIT License","LICENSE")
            }.padding(.vertical,20)
            HStack(spacing:12){
                Image(systemName:"hifispeaker.2").font(.system(size:24)).foregroundStyle(color)
                Text("Sonata is an independent project. Apple, Sonos and Dolby do not sponsor, endorse or certify it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.padding(14).frame(maxWidth:.infinity)
                .background(.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:13))
            Text(info["NSHumanReadableCopyright"] as? String ?? "")
                .foregroundStyle(.secondary).font(.callout).padding(.vertical,16)
            Divider()
            HStack(spacing:24){
                link("User Guide","README.md")
                link("Security","SECURITY.md")
                link("Release Notes","CHANGELOG.md")
            }.padding(.top,15)
        }.padding(.horizontal,32).padding(.top,28).padding(.bottom,23).frame(width:424).background(Color(nsColor:.windowBackgroundColor))
    }
}

struct NoticeReader:View {
    static let root=Bundle.main.resourceURL!.appendingPathComponent("Notices",isDirectory:true)
    let page:URL
    let canGoBack:Bool
    let navigate:(URL?)->Void
    static func title(_ url:URL)->String {
        if !url.isFileURL {return "Project Reference"}
        return ["Legal":"Third-Party Licenses","THIRD_PARTY_NOTICES.md":"Open Source Projects",
                "LICENSE":"License","PRIVACY.md":"Privacy & Permissions","SECURITY.md":"Security",
                "README.md":"User Guide","CHANGELOG.md":"Release Notes"][url.lastPathComponent] ?? url.lastPathComponent
    }
    static func allowed(_ url:URL)->Bool {
        url.isFileURL && url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path+"/")
    }
    private func follow(_ url:URL)->OpenURLAction.Result {
        if url.scheme=="https" || url.scheme=="http" {
            // Resolve package references against the bundled notices.
            let path=url.pathComponents
            if url.host=="pypi.org",path.count>=4,path[1]=="project" {
                let folder=Self.root.appendingPathComponent("Legal/Python/"+path[2]+"-"+path[3])
                if Self.allowed(folder),FileManager.default.fileExists(atPath:folder.path){
                    navigate(folder)
                    return .handled
                }
            }
            let references=["github.com/chyinan/JOCForge":"Legal/JOCForge",
                            "github.com/openssl/openssl":"Legal/OpenSSL.txt",
                            "www.python.org/downloads":"Legal/Python.txt"]
            if let match=references.first(where:{((url.host ?? "")+url.path).hasPrefix($0.key)}) {
                navigate(Self.root.appendingPathComponent(match.value))
            } else {navigate(url)}
            return .handled
        }
        guard Self.allowed(url) else{return .discarded}
        if url.pathExtension=="gz" {NSWorkspace.shared.activateFileViewerSelecting([url])}
        else if url != page {navigate(url)}
        return .handled
    }
    var body:some View {
        VStack(spacing:0){
            if canGoBack || page.lastPathComponent != "Legal" {
            HStack {
                Button {navigate(nil)} label:{Label("Back",systemImage:"chevron.left")}
                    .disabled(!canGoBack).keyboardShortcut("[",modifiers:.command)
                Text(Self.title(page)).font(.headline).lineLimit(1)
                Spacer()
                if page.isFileURL {Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([page])}}
            }.padding(12)
            Divider()
            }
            if page.path==Self.root.appendingPathComponent("Legal").path {
                LicenseBook().textSelection(.enabled)
            } else if page.isFileURL {
                ScrollView {
                    NoticeBody(url:page).padding(24).frame(maxWidth:.infinity,alignment:.topLeading)
                }.id(page).textSelection(.enabled)
            } else {
                VStack(alignment:.leading,spacing:16){
                    Text("External reference").font(.title.bold())
                    Text("This website is outside Sonata. You can copy its address without opening a browser.")
                    Text(verbatim:page.absoluteString).textSelection(.enabled)
                    Button("Copy Address"){
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(page.absoluteString,forType:.string)
                    }
                }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            }
        }.background(Color(nsColor:.windowBackgroundColor)).environment(\.openURL,OpenURLAction(handler:follow))
    }
}

struct NoticeBody:View {
    let url:URL
    static func markup(_ line:String,base:URL)->AttributedString {
        (try? AttributedString(markdown:line,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace),baseURL:base)) ?? AttributedString(line)
    }
    private func inline(_ line:String)->Text {
        Text(Self.markup(line,base:url.deletingLastPathComponent()))
    }
    @ViewBuilder private func row(_ line:String)->some View {
        if line.hasPrefix("# ") {inline(String(line.dropFirst(2))).font(.title.bold())}
        else if line.hasPrefix("## ") {inline(String(line.dropFirst(3))).font(.title2.bold()).padding(.top,10)}
        else if line.hasPrefix("### ") {inline(String(line.dropFirst(4))).font(.headline)}
        else if line.hasPrefix("|") {
            let cells=line.split(separator:"|").map{$0.trimmingCharacters(in:.whitespaces)}
            if !["---","Package","Symptom","Item","Source archive"].contains(cells.first ?? "") {
                VStack(alignment:.leading,spacing:4){
                    if let title=cells.first {inline(title).bold()}
                    inline(cells.dropFirst().joined(separator:"  ·  ")).foregroundStyle(.secondary)
                    Divider()
                }
            }
        } else if !line.isEmpty {
            inline(line.hasPrefix("- ") ? "• "+line.dropFirst(2) : line.hasPrefix("> ") ? String(line.dropFirst(2)) : line)
                .lineSpacing(3)
        }
    }
    var body:some View {
        if url.deletingLastPathComponent().lastPathComponent=="Python" {
            LicenseSection(item:LicenseEntry(folder:url))
        } else if let files=try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) {
            LazyVStack(alignment:.leading,spacing:12){
                ForEach(files.sorted{$0.path<$1.path},id:\.self){file in Link(file.lastPathComponent,destination:file)}
            }
        } else if let data=try? Data(contentsOf:url) {
            let text=String(decoding:data,as:UTF8.self)
            if url.pathExtension=="md" && url.deletingLastPathComponent().path==NoticeReader.root.path {
                let lines=text.components(separatedBy:"\n")
                LazyVStack(alignment:.leading,spacing:10){
                    ForEach(lines.indices,id:\.self){i in row(lines[i])}
                }
            } else {
                Text(verbatim:text).font(.system(.body,design:.monospaced)).lineSpacing(3)
            }
        } else {Text("This document is unavailable. Check the app bundle.")}
    }
}

struct LicenseEntry:Identifiable {
    let name:String
    let files:[URL]
    var id:String {name}
    init(_ label:String,_ paths:[String]){
        name=label
        files=paths.map {NoticeReader.root.appendingPathComponent("Legal/"+$0)}
    }
    init(folder:URL){
        let label=folder.lastPathComponent
        if let dash=label.lastIndex(of:"-"){
            name=String(label[..<dash])+" "+String(label[label.index(after:dash)...])
        }else{name=label}
        let all=FileManager.default.enumerator(at:folder,includingPropertiesForKeys:[.isRegularFileKey],
                                               options:.skipsHiddenFiles)?.allObjects as? [URL] ?? []
        files=all.filter {file in
            NoticeReader.allowed(file) && file.pathExtension != "json" &&
                (try? file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile)==true
        }.sorted{$0.path<$1.path}
    }
    static let entries:[LicenseEntry]={
        func folders(_ name:String)->[LicenseEntry] {
            let url=NoticeReader.root.appendingPathComponent("Legal/"+name)
            let folders=(try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
            return folders.sorted{$0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending}
                .map{LicenseEntry(folder:$0)}.filter{!$0.files.isEmpty}
        }
        var result=[LicenseEntry("JOCForge 1.3.0",["JOCForge/LICENSE","JOCForge/THIRD_PARTY_NOTICES.md"]),
                    LicenseEntry("CPython 3.13.17",["Python.txt","Python-license.rst"]),
                    LicenseEntry("OpenSSL 3.5.9",["OpenSSL.txt"])]
        result += folders("Python")
        result.append(LicenseEntry("Mozilla Public License 2.0",["MPL-2.0.txt"]))
        result += folders("Rust")
        return result
    }()
}

private let licenseAccent=Color(red:0.03,green:0.46,blue:0.38)
struct LicenseSection:View {
    let item:LicenseEntry
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:item.name).font(.system(size:20,weight:.bold)).foregroundStyle(licenseAccent)
            ForEach(item.files,id:\.self){ file in
                if item.files.count>1 {
                    Text(verbatim:file.pathComponents.suffix(2).joined(separator:" / "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim:(try? Data(contentsOf:file)).map{String(decoding:$0,as:UTF8.self)} ?? "License file unavailable.")
                    .font(.system(size:12,design:.monospaced)).lineSpacing(3)
                    .fixedSize(horizontal:false,vertical:true)
                    .padding(15).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color(white:0.98))
                    .overlay(RoundedRectangle(cornerRadius:5).stroke(Color(white:0.87)))
            }
        }.foregroundStyle(Color(white:0.15)).background(Color.white).environment(\.colorScheme,.light)
    }
}

struct LicenseBook:View {
    var body:some View {
        ScrollViewReader { scroll in
            VStack(spacing:0) {
                HStack{
                    Text("Third-party software").font(.headline)
                    Spacer()
                    Menu("Jump to a project"){
                        Button("Introduction"){scroll.scrollTo("intro",anchor:.top)}
                        Divider()
                        ForEach(LicenseEntry.entries){entry in
                            Button(entry.name){scroll.scrollTo(entry.id,anchor:.top)}
                        }
                    }.fixedSize()
                }.padding(.horizontal,22).padding(.vertical,10)
                Divider()
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:24){
                        Text("Open source software in Sonata")
                            .font(.system(size:27,weight:.bold)).foregroundStyle(licenseAccent).id("intro")
                        Text("Thank you to the developers and maintainers of the libraries and tools that make Sonata possible. Their licenses and notices appear below.")
                            .font(.system(size:15)).lineSpacing(4).foregroundStyle(Color(white:0.15))
                        ForEach(LicenseEntry.entries){ entry in
                            LicenseSection(item:entry).id(entry.id)
                        }
                    }.padding(24)
                }.background(Color.white).environment(\.colorScheme,.light)
            }
        }
    }
}
