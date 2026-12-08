# 低帯域で solid RAR に入るときの表示とキーリピート（2026-12-08）

cooViewer の専用 Debug ホストで、8枚の導入画像から30枚入りの solid RAR5 に入り、150 ms 間隔で28回のページ送りを行った。8 MB/s、開始前に2.3秒待つ条件では、RAR の最初のページを要求してから次の画が現れるまで約3.8秒かかった。通常の新規押下を繰り返すと画面はページ7から28に進む。OS の自動リピート分だけを前ページの表示完了まで抑える候補では、同じ約3.7秒後にページ8が表示された。ページは0始まり。

## 実際のウインドウ経路

| 帯域上限 | 初画の後、キーを送り始めるまで | 入力 | 本を開く操作から初画 | 最初のRARページの要求から、最初に表示されたRAR画像まで | 最初のRAR表示 | 採用した送り／入力 |
|---|---:|---|---:|---:|---:|---:|
| 8 MB/s | 2.3 s | 毎回新しい押下 | 46 ms | 3.835 s | 28 | 28/28 |
| 8 MB/s | 2.3 s | 最初だけ押下、以後は長押し | 29 ms | 3.735 s | 8 | 8/28 |
| 5 MB/s | 10.5 s | 最初だけ押下、以後は長押し | 44 ms | 0.008 s | 8 | 28/28 |

実際に AppKit ウインドウを作り、キーバインドを通じて `NSEvent.keyDown` の `isARepeat` を配送した。初画は `ReaderView` が最初のページ画像とIDを採用してウインドウに表示を要求した時点とした。送りでは表示IDの変化を8 ms間隔で観測し、各画像の固有RGBも照合した。ウインドウの表示と Core Animation のトランザクション送出を実行した。物理モニターの走査や画面への光出力の時刻は計測していない。各セルは1走行の観測値である。

短い先行時間の新規押下では8〜27の20枚が飛んだ。長押しでは手前の7を保持し、最初のRAR画像8が要求通り表示された。待機中の20回は無視され、あとでまとめて送られることもない。10.5秒の先行時間を取れた5 MB/s条件では入力28回がすべて採用され、0〜28の29枚の画像色が順番に一致した。

## 入力と遅延の条件

- 8枚は合成フォルダ直下のPNG、30枚はRAR内の色違いPNG。RAR 6.24 の `-ma5 -m3 -md4m -s -ds -mt1 -qo-` で前置ファイルを先頭に固定した。48,000,000 B の非画像ファイルの圧縮後サイズは43,096,394 B。7zz の一覧で最初の画像を含む後続メンバーの Solid = + を確認した。ページ8を得るには独立して再開できない前置を復号する。
- KaitoKitの公開 `ByteSource` に64 KiB単位の試験内キャッシュを設け、初回のブロック取得だけを5,000,000 または8,000,000 B/sで直列化した。各試行で新しいキャッシュを使用。同じキャッシュを主書庫と展開係が共有し、再訪した範囲に転送時間を二重計上しない。アプリの `NestedFolderSource`、`ArchiveSource`、スプール、`Book`、デコード、ReaderWindowController を通し、テストのエンジンアダプターが通常の KaitoKit RAR reader に渡す。設定は単ページ・ネットワークプロファイル・スプール有効・先読み2ページ。LAN、OS、NASの帯域設定は変更していない。
- 同じ構成で同画像のJPEGを使った先行対照では、5 MB/s・待機なしの送りは10.322秒、長押しを模した抑制は10.045秒。8 MB/s は5.810秒と5.811秒。5 MB/sで4秒待ってから送り始めたときは6.095秒だった。ここではコントローラーのアクションを呼んでいる。上表は別の色付きPNGで実際のキーディスパッチを通した。キャッシュが空の43.1 MBの転送下限は5 MB/sで約8.62秒、8 MB/sで約5.39秒。Debugでの復号、ストレージ模擬、準備が既に進んだ量で実時間は変わる。
- 10月のN2/N4の元書庫、計測スクリプト、元の試行列は復元できなかった。旧記録の3.6〜4.5秒と同じ桁の遅延を合成入力で再現した。これにより12月のUI動作を独立に検証できる。旧Shareの順序・件数・ABAB、元ネットワークの実効速度、元書庫の初画は未検証。

## 先読み開始と読書意図

- `Book.noteReadingPositionIfNeeded()` は、ソート後の現在巻の終端から表示方向の先読みページ数を調べ、次の書庫ページを通知する。現在巻を読み始めた時点で候補が入ればすでに開始できる。本試験では最初の画像表示直後から該当RARを準備できた。10.5秒は実際の読者が先行ページに滞在する時間を変えた実験であり、単独の先読み距離変更の効果量ではない。
- `NestedFolderSource.scheduleWindow` は対象巻を順に準備し、先の巻のスプールが完了するまで次の巻を待つ。途中に別巻や長いPDFがある場合は、次の書庫をいつ発見したかと、その巻が実際に入力を読み始めた時刻を別々に記録すると、距離の不足と実行枠の待ちを分けられる。今回の1書庫試験から適切な全体先読み幅は決まらない。
- `refreshDisplay` は読み込み中も前の画像を保持するが、新しいページ要求が来ると古い結果を捨てる。候補はネットワーク上の画像本で、通常の次／前ページに割り当てたキーボード自動リピートだけを対象に、目的のIDがReaderViewへ届くまで次のリピートを消費する。新規押下、明示ジャンプ、スクロール操作、EPUB表示は既存経路を使う。現在位置を変えない繰り返しなので、追加のスプールやデコード済みページの蓄積も不要。
- 長押しの飛ばしを防ぐ効果と、次の画像を早く表示する効果は別々に測る。前者は上表で確認できた。後者はその前から通信・復号できた量に依存し、既に待ち始めた43 MBの前置に対して入力制御だけで3〜4秒を取り戻すことはできない。

## 再現

公開の作業コピーと、通常使っているものと異なるバンドルIDのテストホストを使う。下の生成器を空の試験ディレクトリで実行する。必要なのは Python 3 と RAR5 を作成できる rar 6.24（環境変数 RAR6）だけ。次の3行を同じディレクトリの `cases.txt` に保存する。

```text
8 fresh 2.3
8 repeat 2.3
5 repeat 10.5
```

本変更を含む検証用コピーを使用する。下のSwiftを `CooViewerTests/OpenFlowConcurrencyTests.swift` の末尾に追加し、`FIXTURE_ABSOLUTE_PATH` を生成した書庫と cases.txt のあるディレクトリの絶対パスへ置き換える。対応したソース形態は2026-12-08の cooViewer 2.0b59、KaitoKitのRAR readerを使用。各試行のJSONには、全キーの要求時刻・指示位置、ReaderViewの全採用時刻・ID・RGBが入る。

```sh
xcodebuild -project CooViewer.xcodeproj -scheme cooViewer -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO test \
  -only-testing:CooViewerTests/OpenFlowConcurrencyTests/testJ1FixtureBandwidthAndVisibleFrames
```

3条件をまとめた色付きページ操作テストと、入力ディスパッチの8テストが成功した。新規押下、待機中のリピート、再表示後の再開、ローカル媒体での挙動を個別に確認した。

<details><summary>合成書庫の生成</summary>

```python
from pathlib import Path
import struct,zlib,random,subprocess,os
d=Path.cwd()
a=d/'color-parts';a.mkdir()
b=d/'test-book-color';b.mkdir()
def chunk(k,b): return struct.pack('>I',len(b))+k+b+struct.pack('>I',zlib.crc32(k+b)&0xffffffff)
for i in range(38):
 c=bytes([(31+37*i)%240,(53+61*i)%240,(87+29*i)%240])
 pixels=(b'\0'+c*128)*168
 data=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',128,168,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(pixels))+chunk(b'IEND',b'')
 p=(b/f'00-{i:03}.png') if i<8 else (a/f'page-{i-8:03}.png')
 p.write_bytes(data)
r=random.Random(442211);prefix=a/'000-prefix.bin'
with prefix.open('wb') as f:
 for i in range(1000):
  x=r.randbytes(43000);f.write(x);f.write(x[:5000])
rar=os.environ['RAR6']
subprocess.run([rar,'a','-ma5','-m3','-md4m','-s','-ds','-mt1','-qo-','-cfg-','-idq',b/'10-volume.cbr',prefix.name,*sorted(p.name for p in a.glob('*.png'))],cwd=a,check=True)
prefix.unlink()
```

</details>

<details><summary>キー入力・フレーム計測テスト</summary>

```swift
import KaitoKit
import QuartzCore

private final class J1ThrottledBytes: ByteSource, @unchecked Sendable {
    let data: NSData
    let rate: Double
    var length: UInt64 { UInt64(data.length) }
    private let lock = NSLock()
    private var resident = Set<Int>()
    private var charged = 0
    init(_ data: Data, rate: Double) { self.data = data as NSData; self.rate = rate }
    func consumed() -> Int { lock.withLock { charged } }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset < length, let destination = buffer.baseAddress, !buffer.isEmpty else { return 0 }
        let start = Int(offset), block = 65_536
        let count = min(buffer.count, data.length - start, block - start % block)
        lock.lock()
        let blockNo = start / block
        if resident.insert(blockNo).inserted {
            let incoming = min(block, data.length - blockNo * block)
            Thread.sleep(forTimeInterval: Double(incoming) / rate)
            charged += incoming
        }
        data.getBytes(destination, range: NSRange(location: start, length: count))
        lock.unlock()
        return count
    }
}

private final class J1Archive: ArchiveEngine {
    var reader: ArchiveReader
    let bytes: J1ThrottledBytes
    init(_ bytes: J1ThrottledBytes, role: ArchiveReaderRole) throws {
        self.bytes = bytes
        reader = try ArchiveReader.open(source: bytes, options: KaitoKitEngine.options(role: role))
    }
    init(_ reader: ArchiveReader, bytes: J1ThrottledBytes) { self.reader=reader;self.bytes=bytes }
    required init?(file path: String, role: ArchiveReaderRole) { return nil }
    required init?(data: Data, role: ArchiveReaderRole) { return nil }
    func numberOfEntries() -> Int32 { Int32(reader.entries.count) }
    func name(ofEntry i: Int32) -> String? { reader.entries[Int(i)].name }
    func contents(ofEntry i: Int32) -> Data? { try? readContents(ofEntry: i) }
    func readContents(ofEntry i: Int32) throws -> Data { try reader.read(reader.entries[Int(i)]) }
    func uncompressedSize(ofEntry i: Int32) -> Int64 { Int64(reader.entries[Int(i)].uncompressedSize!) }
    func entryHasSize(_ i: Int32) -> Bool { reader.entries[Int(i)].uncompressedSize != nil }
    func entryIsDirectory(_ i: Int32) -> Bool { reader.entries[Int(i)].kind == .directory }
    func entryIsEncrypted(_ i: Int32) -> Bool { reader.entries[Int(i)].isEncrypted }
    func isEncrypted() -> Bool { false }
    func setPassword(_ password: String) { reader.password = password }
    func solidGroup(ofEntry i: Int32) -> Int32 { Int32(reader.entries[Int(i)].solidGroup) }
    func reopened() -> sending (any ArchiveEngine)? { try? J1Archive(reader.reopen(), bytes: bytes) }
    func reopened(role: ArchiveReaderRole) throws -> sending (any ArchiveEngine)? {
        J1Archive(try reader.reopen(options: KaitoKitEngine.options(role: role)), bytes: bytes)
    }
    func discardDecodedState() { if let fresh = try? reader.reopen() { reader = fresh } }
    static var defaultZipLazyLocalHeaders: Bool { true }
    static func setDefaultZipLazyLocalHeaders(_ enabled: Bool) {}
}

extension OpenFlowConcurrencyTests {
    func testJ1FixtureBandwidthAndVisibleFrames() async throws {
        let root = URL(fileURLWithPath: "FIXTURE_ABSOLUTE_PATH")
        let folder = root.appendingPathComponent("test-book-color")
        let input = try Data(contentsOf: folder.appendingPathComponent("10-volume.cbr"), options: .mappedIfSafe)
        let config = try String(contentsOf: root.appendingPathComponent("cases.txt"), encoding: .utf8)
        for line in config.split(separator: "\n") {
            let args = line.split(separator:" ").map(String.init)
            let rate = Double(args[0])!, gate = args[1] == "repeat", lead = Double(args[2])!
            let src = J1ThrottledBytes(input, rate: rate * 1_000_000)
            let factory = ArchiveEngineFactory(openFile: { _,_,role in try J1Archive(src, role: role) },
                                              openData: { _,_,role in try J1Archive(src, role: role) })
            let suite = "test.cooViewer.solid-reading."+UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let settings = SettingsStore(defaults: defaults)
            settings.readMode = .leftToRightSingle
            settings.sortMode = .literalName
            settings.pageTurnAnimation = .none
            defaults.set(true, forKey:"AdvancedSettingsEnabled")
            defaults.set(1, forKey:"AdvancedSpoolPolicy")
            defaults.set(2, forKey:"AdvancedPrefetchAhead")
            let hist = root.appendingPathComponent("history-"+UUID().uuidString)
            let controller = ReaderWindowController(window: NSWindow(contentRect:NSRect(x:0,y:0,width:480,height:360),styleMask:[.titled],backing:.buffered,defer:false), history: BookHistoryStore(defaults: defaults, directory:hist), settings:settings)
            let win = try XCTUnwrap(controller.window)
            controller.setUpContentViews(in:win)
            win.orderBack(nil)
            controller.mediaProbe = { _,_ in .init(profile: MediaProfile(mediaClass:.network)) }
            controller.openSourceFactory = { _ in
                NestedFolderSource(folder:try FolderSource(url:folder,readSubFolders:true),engineFactory:factory)
            }
            let start=ProcessInfo.processInfo.systemUptime
            func now() -> Double { ProcessInfo.processInfo.systemUptime-start }
            let opening=controller.openBook(at:folder,atPage:0)
            var firstFrame=0.0
            while now()<15, controller.readerViewForInput.pageIDs.isEmpty {
                try await Task.sleep(for:.milliseconds(5))
            }
            win.displayIfNeeded();CATransaction.flush();firstFrame=now()
            await opening.value
            let book=try XCTUnwrap(controller.book)
            let boundary=try XCTUnwrap(book.entries.firstIndex { $0.pathInBook.contains("10-volume") })
            let indices=Dictionary(uniqueKeysWithValues:book.entries.enumerated().map{($0.element.id,$0.offset)})
            XCTAssertEqual(book.entries.count,38);XCTAssertEqual(boundary,8)
            controller.bindings = .builtInDefaults
            let initialBytes=src.consumed()
            var frameLog=[[String:Double]](), keyLog=[[String:Double]]()
            var last = -1, sent=0
            let beginning=now(), cadence=0.150
            var next=beginning+lead
            while now()-beginning < lead+20 {
                let time=now()
                if let id=controller.readerViewForInput.pageIDs.first,let current=indices[id], current != last {
                    win.displayIfNeeded();CATransaction.flush()
                    let elapsed=now()
                    let view=controller.readerViewForInput
                    let source=try XCTUnwrap(view.images.first)
                    var color = [UInt8](repeating:0,count:4)
                    color.withUnsafeMutableBytes { storage in
                        let ctx=CGContext(data:storage.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                        ctx.draw(source,in:CGRect(x:0,y:0,width:1,height:1))
                    }
                    let expected=[(31+37*current)%240,(53+61*current)%240,(87+29*current)%240]
                    XCTAssertTrue(zip(color.prefix(3),expected).allSatisfy { abs(Int($0)-$1)<=3 }, "color for page \(current): \(color) vs \(expected)")
                    frameLog.append(["t":elapsed,"index":Double(current),"r":Double(color[0]),"g":Double(color[1]),"b":Double(color[2])])
                    last=current
                }
                if sent<28,time>=next {
                    let prev=book.currentIndex
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber:win.windowNumber, context:nil,
                        characters:" ",charactersIgnoringModifiers:" ",isARepeat:gate && sent>0,keyCode:49))
                    XCTAssertTrue(controller.handleKeyEvent(event))
                    let accepted = book.currentIndex != prev
                    keyLog.append(["t":time,"prior":Double(prev),"after":Double(book.currentIndex),"accepted":accepted ? 1:0])
                    sent+=1;next+=cadence
                }
                if sent==28, last==book.currentIndex, last>=boundary { break }
                try await Task.sleep(for:.milliseconds(8))
            }
            let result:[String:Any] = ["rate":rate,"gate":gate,"lead":lead,"firstFrame":firstFrame,"boundary":boundary,
                "initialBytes":initialBytes,"bytes":src.consumed(),"keys":keyLog,"frames":frameLog,"last":last,"finalIndex":book.currentIndex]
            let file=root.appendingPathComponent("result-"+args.joined(separator:"-")+".json")
            try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]).write(to:file)
            print("J1TT result",file.lastPathComponent,"first",firstFrame,"boundary",boundary,"frames",frameLog.count,"final",last)
            win.orderOut(nil)
            controller.windowWillClose(Notification(name:NSWindow.willCloseNotification))
            defaults.removePersistentDomain(forName:suite)
            try? FileManager.default.removeItem(at:hist)
            try await Task.sleep(for:.milliseconds(120))
        }
    }
}
```

</details>
