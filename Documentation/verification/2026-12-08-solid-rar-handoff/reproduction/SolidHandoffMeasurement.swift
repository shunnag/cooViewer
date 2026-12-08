import AppKit
import KaitoKit
import os
import XCTest
@testable import cooViewer

private final class HandoffBytes: ByteSource, @unchecked Sendable {
    let data: NSData
    let clock: NSLock
    let rate: Double
    let cache: Bool
    private struct State { var resident = Set<Int>(); var wire = 0; var prefix = 0; var reopens = 0; var firstReads = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var length: UInt64 { UInt64(data.length) }
    init(_ data: Data, rate: Double, clock: NSLock, cache: Bool) { self.data=data as NSData;self.rate=rate;self.clock=clock;self.cache=cache }
    func values() -> [String:Int] { state.withLock { ["wire":$0.wire,"prefix":$0.prefix,"reopens":$0.reopens,"firstReads":$0.firstReads] } }
    func recordDecode(_ id: Int32) { if id == 1 { state.withLock { $0.firstReads += 1 } } }
    func recordReopen() { state.withLock { $0.reopens += 1 } }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset < length, let dest=buffer.baseAddress, !buffer.isEmpty else { return 0 }
        let k=65536, start=Int(offset)
        let count=min(buffer.count,data.length-start,k-start%k), block=start/k
        clock.lock()
        defer { clock.unlock() }
        let incoming = state.withLock { value -> Int in
            let first=value.resident.insert(block).inserted
            return cache ? (first ? min(k,data.length-block*k) : 0) : count
        }
        if incoming >= 1024 { Thread.sleep(forTimeInterval: Double(incoming)/rate) }
        data.getBytes(dest,range:NSRange(location:start,length:count))
        state.withLock {
            $0.wire += incoming
            $0.prefix += max(0,min(start+count,42_991_616)-max(start,65536))
        }
        return count
    }
}
private final class J1Archive: ArchiveEngine {
    var reader: ArchiveReader
    let bytes: HandoffBytes
    init(_ bytes: HandoffBytes, role: ArchiveReaderRole) throws {
        self.bytes = bytes
        reader = try ArchiveReader.open(source: bytes, options: KaitoKitEngine.options(role: role))
    }
    init(_ reader: ArchiveReader, bytes: HandoffBytes) { self.reader=reader;self.bytes=bytes }
    required init?(file path: String, role: ArchiveReaderRole) { return nil }
    required init?(data: Data, role: ArchiveReaderRole) { return nil }
    func numberOfEntries() -> Int32 { Int32(reader.entries.count) }
    func name(ofEntry i: Int32) -> String? { reader.entries[Int(i)].name }
    func contents(ofEntry i: Int32) -> Data? { try? readContents(ofEntry: i) }
    func readContents(ofEntry i: Int32) throws -> Data { bytes.recordDecode(i); return try reader.read(reader.entries[Int(i)]) }
    func uncompressedSize(ofEntry i: Int32) -> Int64 { Int64(reader.entries[Int(i)].uncompressedSize!) }
    func entryHasSize(_ i: Int32) -> Bool { reader.entries[Int(i)].uncompressedSize != nil }
    func entryIsDirectory(_ i: Int32) -> Bool { reader.entries[Int(i)].kind == .directory }
    func entryIsEncrypted(_ i: Int32) -> Bool { reader.entries[Int(i)].isEncrypted }
    func isEncrypted() -> Bool { false }
    func setPassword(_ password: String) { reader.password = password }
    func solidGroup(ofEntry i: Int32) -> Int32 { Int32(reader.entries[Int(i)].solidGroup) }
    func reopened() -> sending (any ArchiveEngine)? { bytes.recordReopen(); return try? J1Archive(reader.reopen(), bytes: bytes) }
    func reopened(role: ArchiveReaderRole) throws -> sending (any ArchiveEngine)? {
        J1Archive(try reader.reopen(options: KaitoKitEngine.options(role: role)), bytes: bytes)
    }
    func discardDecodedState() { if let fresh = try? reader.reopen() { reader = fresh } }
    static var defaultZipLazyLocalHeaders: Bool { true }
    static func setDefaultZipLazyLocalHeaders(_ enabled: Bool) {}
}


extension CollectionSpoolWindowTests {
    func testMeasuredSolidNeighborHandoff() async throws {
        let d=URL(fileURLWithPath:"/private/tmp/cooviewer-solid-handoff-fixture")
        let books=d.appendingPathComponent("books")
        let config=try String(contentsOf:d.appendingPathComponent("scenarios.txt"),encoding:.utf8)
        for line in config.split(separator:"\n") {
            let pieces=line.split(separator:"-").map(String.init)
            let rate=try XCTUnwrap(Double(pieces[1]))*1e6, cache=pieces[2]=="cache"
            let clock=NSLock()
            let a=try HandoffBytes(Data(contentsOf:books.appendingPathComponent("A.cbr"),options:.mappedIfSafe),rate:rate,clock:clock,cache:cache)
            let b=try HandoffBytes(Data(contentsOf:books.appendingPathComponent("B.cbr"),options:.mappedIfSafe),rate:rate,clock:clock,cache:cache)
            let factory=ArchiveEngineFactory(openFile:{ _,path,role in try J1Archive(path.hasSuffix("/A.cbr") ? a : b,role:role) },openData:{ _,_,_ in nil })
            let source=try NestedFolderSource(folder:FolderSource(url:books,readSubFolders:true),engineFactory:factory)
            await source.applyMediaProfile(MediaProfile(mediaClass:.network,spoolOverride:true))
            let entries=try await source.entries()
            let p=try XCTUnwrap(entries.first { $0.pathInBook.hasPrefix("A.cbr/") })
            let q=try XCTUnwrap(entries.first { $0.pathInBook.hasPrefix("B.cbr/") })
            XCTAssertEqual(entries.count,33)
            await source.noteReadingPosition(current:p,next:q,previous:nil,forward:true,sequence:1)
            await source.beginBackgroundPreparation(spoolSizeLimit:64 << 20)
            let aImage=try await PageRequestIntent.$isDisplay.withValue(true) { try await source.image(for:p,maxPixelSize:nil) }
            XCTAssertEqual(aImage.width,128)
            let deadline=ContinuousClock.now.advanced(by:.seconds(15))
            while b.values()["prefix"]! < 16 << 20 && ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
            let atLanding=b.values()
            XCTAssertGreaterThanOrEqual(atLanding["prefix"]!,16 << 20)
            XCTAssertLessThan(atLanding["prefix"]!,23 << 20)
            let t=ProcessInfo.processInfo.systemUptime
            await source.noteReadingPosition(current:q,next:nil,previous:p,forward:true,sequence:2)
            let image=try await PageRequestIntent.$isDisplay.withValue(true) { try await source.image(for:q,maxPixelSize:nil) }
            let elapsed=ProcessInfo.processInfo.systemUptime-t
            XCTAssertEqual(image.width,128)
            var color=[UInt8](repeating:0,count:4)
            color.withUnsafeMutableBytes { storage in
                let ctx=CGContext(data:storage.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image,in:CGRect(x:0,y:0,width:1,height:1))
            }
            let expected=[(31+37*8)%240,(53+61*8)%240,(87+29*8)%240]
            XCTAssertTrue(zip(color.prefix(3),expected).allSatisfy { abs(Int($0)-$1)<=3 })
            let after=b.values()
            let count=await source.waitForSpoolCompletion()
            XCTAssertEqual(count,33)
            let result:[String:Any]=["scenario":String(line),"seconds":elapsed,"landing":atLanding,"image":after,"complete":b.values(),"a":a.values(),"rgb":color]
            let out=d.appendingPathComponent("result-"+String(line)+".json")
            try JSONSerialization.data(withJSONObject:result,options:.sortedKeys).write(to:out)
            print("handoff",line,elapsed,after)
        }
    }
}

extension CollectionSpoolWindowTests {
    @MainActor func testWindowLandingOnActiveSolidNeighbor() async throws {
        let d = URL(fileURLWithPath: "/private/tmp/cooviewer-solid-handoff-fixture")
        let books = d.appendingPathComponent("books")
        let lines = try String(contentsOf: d.appendingPathComponent("ui-scenarios.txt"), encoding: .utf8)
        for line in lines.split(separator: "\n") {
            let fields = line.split(separator: "-")
            let rate = try XCTUnwrap(Double(fields[1])) * 1e6
            let cache = fields[2] == "cache"
            let clock = NSLock()
            let a = try HandoffBytes(Data(contentsOf: books.appendingPathComponent("A.cbr"), options: .mappedIfSafe), rate: rate, clock: clock, cache: cache)
            let b = try HandoffBytes(Data(contentsOf: books.appendingPathComponent("B.cbr"), options: .mappedIfSafe), rate: rate, clock: clock, cache: cache)
            let factory = ArchiveEngineFactory(openFile: { _,path,role in try J1Archive(path.hasSuffix("/A.cbr") ? a : b, role:role) }, openData: { _,_,_ in nil })
            let suite = "test.solid-handoff."+UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
            let history = d.appendingPathComponent("ui-history-"+UUID().uuidString)
            defer { defaults.removePersistentDomain(forName:suite); try? FileManager.default.removeItem(at:history) }
            let settings = SettingsStore(defaults:defaults)
            settings.readMode = .leftToRightSingle
            settings.sortMode = .literalName
            settings.pageTurnAnimation = .none
            defaults.set(true,forKey:"AdvancedSettingsEnabled")
            defaults.set(1,forKey:"AdvancedSpoolPolicy")
            defaults.set(2,forKey:"AdvancedPrefetchAhead")
            let win=NSWindow(contentRect:NSRect(x:0,y:0,width:480,height:360),styleMask:[.titled],backing:.buffered,defer:false)
            let controller=ReaderWindowController(window:win,history:BookHistoryStore(defaults:defaults,directory:history),settings:settings)
            controller.setUpContentViews(in:win)
            win.orderBack(nil)
            defer { win.orderOut(nil);controller.windowWillClose(Notification(name:NSWindow.willCloseNotification)) }
            controller.mediaProbe = { _,_ in .init(profile:MediaProfile(mediaClass:.network)) }
            controller.openSourceFactory = { _ in try NestedFolderSource(folder:FolderSource(url:books,readSubFolders:true),engineFactory:factory) }
            let opened=ProcessInfo.processInfo.systemUptime
            let opening=controller.openBook(at:books,atPage:2)
            while controller.readerViewForInput.pageIDs.isEmpty, ProcessInfo.processInfo.systemUptime-opened<10 { try await Task.sleep(for:.milliseconds(5)) }
            win.displayIfNeeded()
            let first=ProcessInfo.processInfo.systemUptime-opened
            await opening.value
            let book=try XCTUnwrap(controller.book)
            XCTAssertEqual(book.entries.count,33)
            XCTAssertEqual(book.currentIndex,2)
            XCTAssertEqual(controller.readerViewForInput.pageIDs.first,book.entries[2].id)
            let until=ContinuousClock.now.advanced(by:.seconds(15))
            while b.values()["prefix"]! < 16 << 20 && ContinuousClock.now < until { try await Task.sleep(for:.milliseconds(8)) }
            let atLanding=b.values()
            XCTAssertGreaterThanOrEqual(atLanding["prefix"]!,16 << 20)
            XCTAssertLessThan(atLanding["prefix"]!,23 << 20)
            let start=ProcessInfo.processInfo.systemUptime
            controller.perform(.nextPage,value:nil,leftHalf:nil)
            XCTAssertEqual(book.currentIndex,3)
            let expectedID=book.entries[3].id
            while controller.readerViewForInput.pageIDs.first != expectedID, ProcessInfo.processInfo.systemUptime-start<30 {
                try await Task.sleep(for:.milliseconds(8))
            }
            win.displayIfNeeded()
            CATransaction.flush()
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            XCTAssertEqual(controller.readerViewForInput.pageIDs.first,expectedID)
            let image=try XCTUnwrap(controller.readerViewForInput.images.first)
            var color=[UInt8](repeating:0,count:4)
            color.withUnsafeMutableBytes {
                let ctx=CGContext(data:$0.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image,in:CGRect(x:0,y:0,width:1,height:1))
            }
            XCTAssertTrue(zip(color.prefix(3),[87,61,79]).allSatisfy {abs(Int($0)-$1)<=3})
            let result:[String:Any]=["first":first,"seconds":elapsed,"landing":atLanding,"image":b.values(),"rgb":color,"scenario":String(line)]
            try JSONSerialization.data(withJSONObject:result,options:.sortedKeys).write(to:d.appendingPathComponent("ui-"+String(line)+".json"))
            print("window handoff",line,first,elapsed,b.values())
        }
    }
}
