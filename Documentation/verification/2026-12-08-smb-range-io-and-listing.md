# 合本の大きな読み出しと一覧・パスの検証（2026-12-08）

2つのSMB共有のどちらでも、大きなメンバーを複数のユーザー空間リクエストに分けるだけでは転送は速くならなかった。現行のRAR5の一括読みを維持する。再帰一覧の永続キャッシュを親の更新時刻だけで確定する案、パス正規化を親のキャッシュと末尾名の連結に置き換える案は、実際の共有上で変更を取りこぼした。いずれも出荷変更を提案しない。

## 合本のページ対応表と並べ替え（M1・B5）

2,000 巻・各 120 ページの合本を新しい Debug テストホストで開き、組み立て直後の物理フットプリントを取得した。合成 RAR4 のハードリンクを APFS に置き、2,000 個の名前から本番の書庫・合本の経路を通した。入力に追加で必要な物理ディスクは 236 KiB。前後の順序を逆転した 2 組で、2 通りの実装とも 240,000 件の ID 列のハッシュが一致し、先頭・中央・末尾の画像を実際に復号できた。

| 実装 | 組み立て後の物理メモリ | 組み立て時間 |
|---|---:|---:|
| ページごとに子・ページを辞書へ登録 | 951–953 MiB | 1.17–1.19 秒 |
| 巻ごとのページ配列とオフセットを使う | 761–762 MiB | 1.08–1.13 秒 |

同じ 2,000 巻を SMB 共有上の別々のファイルとして実アプリで確認した。子を持たない書庫でも既存の画像配列を直接返す最終版では、組み立て後の物理メモリが旧版 951.0 MiB から 605.9 MiB、ピーク RSS が 1025.6 MiB から 680.7 MiB になった。24 万件の ID ハッシュはともに 9851663530143577280。初回に最終版、その後に旧版を測り、組み立てはそれぞれ 26.74 秒、14.95 秒だった。SMB キャッシュ条件が異なるため、この一組から速度差は判定できない。

別の Release 計測で、日付のあるページとないページを含む 32 万件を同じ入力から並べ替えた。作成日では 1.406–1.504 秒から 1.039–1.106 秒、更新日では 1.383–1.477 秒から 0.997–1.064 秒となった。両モードとも全ページの ID 順が前の版と一致した。日付が等しい場合は Finder の名前順で比較する。

## 大きな読み出し（K6/A7）

使用したのは新規に生成した43,098,973 Bの通常のsolid RAR5。うち最初のメンバーの圧縮入力は43,096,394 Bで、その後ろに小さな色付き画像30枚が続く。以下はファイル全体を読んでSHA-256を照合するI/O試験で、画像の先頭フレームや送り時間は計っていない。基準は開いたFDに対する1回の大きなpread（短い読み・EINTRに対応）。比較では同じFDの別オフセットを、既存の出力バッファの重ならない領域へ2件または4件ずつ書く。各バッチ終了後に次へ進み、先読み範囲は最大16 MiB。すべて同一の43,098,973 Bを取得した。

| 共有とバッチ | 組数 | 一括 MB/s | 2件 MB/s | 4件 MB/s | 同じ組内の時間比中央値（2件／4件） |
|---|---:|---:|---:|---:|---:|
| 10G・1 MiBずつ | 8 | 144.1 | 88.3 | 100.2 | 1.776／1.339 |
| HDD共有・1 MiBずつ | 5 | 52.8 | 16.3 | 41.0 | 1.470／1.013 |
| 10G・2×8 MiBまたは4×4 MiB | 5 | 189.6 | 183.2 | 184.0 | 1.032／1.038 |
| HDD共有・2×8 MiBまたは4×4 MiB | 5 | 56.3 | 50.7 | 55.6 | 1.097／1.017 |

Macのクライアントから、初回にファイルの全2,631ページが非常駐であることを mincore で毎回確認した。10Gの最初の行はサーバーで作った別inodeのAPFSクローンを利用。他の行は試験ファイルだけを F_NOCACHE のFDで準備読みした後FDを閉じ、常駐0を確認して通常のFDで計測した。提供元ディスクのキャッシュは維持した。順序は各組で入れ替え、対照と候補の絶対値はそれぞれの中央値。上表の初回読みは合計69回で全SHAが一致した。数組には数秒以上の待ちもあり、単一時点の値より組内比を優先して判断した。43 MBを32〜56 MB/sで読めるときと、帯域を5〜8 MB/sに制限した読書UIの実験は異なる条件である。

### 現行コードとシーク

- cooViewer の `FolderSource` はメディア別の共有ゲートで別々の画像を並行して読み、デコード前にゲートを解放する。ネットワーク媒体の通常設定はファイル読み最大3件、Bookの並列先読み幅2。利用できる経路では複数ページのI/Oは既に重なる。未スプールの単一solidグループでは `ArchiveSource.currentlySupportsParallelPageLoads` が巻き戻しを避ける。
- KaitoKit v0.24.0（f4ee7ad）の `RAR5Reader.makePrefetcher` と `IndependentEntryPrefetcher` は、復号スレッド数と予算に従い、独立した圧縮メンバーを背面で準備する。solidグループはこの経路の対象外。RAR5Decoder は検証済みの当該メンバーの圧縮入力を確保してから、未充填の全範囲を `ByteSource.read` に要求する。`FileByteSource.read` はFDを保持してpreadし、短い読みは呼び手が続きから処理する。macOSのSMB層による転送の分割はアプリからは見えない。
- `ChunkedSourceInput` のヒントは先頭最大16 MiB。`DataByteSource` はマップ済み領域の読み出しを補助するが、SMB上のファイルを開く通常経路の `FileByteSource` はこのヒントを実装していない。またRAR5の上記一括取得は `ChunkedSourceInput` を通らない。これらを既に存在するsolid先行復号とみなすことはできない。
- 試験実装は要求範囲内に限定し、別ファイルへの飛び先や次のメンバーを勝手に読まない。末尾37 B、非アライン位置、往復、オーバーラップする要求等8範囲×3方式も、独立した元データから算出したSHAにすべて一致した。各要求の完了時には処理中バッチも終了する。急なページ移動後に先行要求を引き継ぐ長寿命スケジューラーの取消し性能は本試験に含まない。

## 合本一覧（B6）

合成のSMBフォルダに直下2,950個の空の候補ファイルと1ディレクトリ、その下に2段の階層を用意した。Foundationの `contentsOfDirectory` で本番と同じ isDirectory、作成日、変更日の属性を同時取得。10Gでは初回170.3 ms、同一クライアントの以後4回は3.7〜4.0 ms。10月の別共有・別ファイル集合の3.1秒を追試した値ではない。

実際に提供元から孫のファイルを改名し、子の別ファイルを追加・削除、同名ファイルも置換した。クライアントが新しい名前と変更後の内容を取得できた一方、最上位フォルダのinodeと更新時刻は一度も変わらなかった。改名ではファイルIDが新名に移り、元名は存在しなくなった。同名・同長・同mtimeの置換直後には、SMBのstatが旧inodeと同じ値を返しながら内容のSHAは変わっていた。これは当該マウント・観測時点の結果である。

一覧に含まれる名前やファイル種別と、書庫内のページ数・ソート用日付・内容は別々に変わり得る。親mtime一致だけで前回の一覧を確定する案は採用しない。表示に保存情報を使うなら暫定として扱い、実列挙との差分で削除・改名を反映し、項目を採用する時に実体を確認する必要がある。現行のEPUB再流動ページ数の保存は別用途で、各書庫や全階層が同じ内容かを保証しない。

## 候補パスの正規化（B7）

実際の `CanonicalPath.swift` をリンクして同じ2,950候補を正規化。最初の全件34.7 ms、以後4回22.4〜23.1 ms。対象は普通の名前の空ファイルで、書庫を開く処理や保管庫アクセスを含めていない。`PasswordVault.Key.file` は単体オープンと合本内で同じ実パスのキーを使う。

同じSMBディレクトリに末尾のシンボリックリンクと、ディレクトリを指す祖先リンクを作成。現行コードはどちらも実体のパスと一致した。「親を正規化してから元ファイル名を足す」案は末尾リンクで異なるキーになった。祖先リンクを別の合成ディレクトリへ向け直した後も、現行コードは新しい実体に追従した。以前の親パスをキャッシュすると旧ディレクトリを指したままになる。祖先リンクの先で末尾が欠ける場合にも、候補案と現行コードの欠損時の扱いが異なった。

正規化の省略や、開いた書庫と保存キーが指す実体を保証できない遅延評価は採用しない。暗号・ネスト・単体アクセスでの同一キーを保持することを前提に、保管庫キーを一度も必要としない型だけを対象とする変更なら別に検証できる。今回の普通の名前では回収可能な時間は数十ミリ秒だった。

## 再現と証跡

1. 専用の合成領域に同一の正常なRARを用意する。各組の各方式に別名を使う。クライアントから見えるファイルの SHA-256 は `952eeea213484de1e50eae0b8ec7fa699e1fabb69a20df558cc8e659104c00b8`。
2. 下記Cを `ranges.c` として保存し `cc -O2 -fblocks -Wno-deprecated-declarations ranges.c -o ranges` でビルドする。第一引数はファイル、第二はワーカー数、第三は先頭オフセット、第四はバイト数。長さ0は指定位置からEOFまで。SHA取得は計時外。
3. サーバー側で各組に新しいAPFSクローンを作るか、試験ファイルだけに対し `BENCH_NO_CACHE=1 ./ranges "$FILE" 1 0 0` を実行したあと通常のFDで計測する。測定時の出力が `resident=0` 相当か確認する。クリアできない場合にはcoldに数えない。`./ranges "$FILE" 1 0 0` を対照、`BENCH_BLOCK_MIB=8 ./ranges "$FILE" 2 0 0` 等を比較とし、複数の組で順序を入れ替える。OS全体のキャッシュは操作しない。
4. 一覧計測は下記Swiftを `main.swift` に保存し `swiftc -O CooViewer/Core/CanonicalPath.swift main.swift -o listing-probe` でビルド。`./listing-probe "$SYNTHETIC_LISTING" 5` を実行する。正規化区間にはソートを含めない。ディレクトリ・ファイルID・mtime・サイズを採取し、合成階層の内容に変更を加えたあと再採取する。リンクを変えた後もフルパス正規化と実体の結果を照合する。

今回の証跡は `summary.json`、`ranges.jsonl`、`share-ranges.jsonl`、`Test_10G-large.jsonl`、`Share-large.jsonl`、`seek.jsonl`、`list.txt`、`before.json`、`after.json`、`alias-before.tsv`、`alias-after.tsv`。しきい値・先読みスレッド・保存キーに出荷変更は加えていない。

<details><summary>範囲I/Oの計測</summary>

```c
#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static double mono(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1.0e9;}
static int read_all(int fd,void *v,size_t len, off_t pos){
    char *buf=v;
    while(len){ ssize_t n=pread(fd,buf,len,pos);if(n<0 && errno==EINTR)continue;if(n<=0)return 1;len-=(size_t)n;buf+=n;pos+=n;}
    return 0;
}
int main(int argc,char**argv){
    if(argc!=5)return 1;
    int width=atoi(argv[2]),fd=open(argv[1],O_RDONLY);
    if(fd<0||width<1||width>8)return 2;
    if(getenv("BENCH_NO_CACHE") && fcntl(fd,F_NOCACHE,1)<0){perror("F_NOCACHE");return 3;}
    struct stat st;if(fstat(fd,&st))return 3;
    off_t offset=strtoll(argv[3],NULL,10);size_t count=strtoull(argv[4],NULL,10);if(!count)count=st.st_size-offset;
    if(count>(size_t)st.st_size||offset<0||offset>st.st_size-(off_t)count)return 4;
    size_t pages=(st.st_size+getpagesize()-1)/getpagesize();char*hits=calloc(pages,1);
    void*m=mmap(NULL,st.st_size,PROT_READ,MAP_PRIVATE,fd,0);if(m==MAP_FAILED||mincore(m,st.st_size,hits))return 5;
    size_t cached=0;for(size_t i=0;i<pages;i++)cached+=(hits[i]&1)!=0;
    munmap(m,st.st_size);free(hits);
    char*out=malloc(count);if(!out)return 6;
    size_t block=getenv("BENCH_BLOCK_MIB") ? 1024*1024*atoi(getenv("BENCH_BLOCK_MIB")) : 1024*1024;
    if(!block||block>(16u<<20))return 9;
    double t=mono();int error[8]={0};int *errors=error;
    if(width==1){if(read_all(fd,out,count,offset))return 7;}
    else for(size_t i=0;i<count;i+=width*block){
        size_t workers=(count-i+block-1)/block;if(workers>(size_t)width)workers=width;
        dispatch_apply(workers,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t w){
            size_t start=i+w*block;size_t take=count-start;if(take>block)take=block;
            errors[w]=read_all(fd,out+start,take,offset+start);
        });for(size_t j=0;j<workers;j++)if(errors[j])return 8;
    }
    double dt=mono()-t; unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(out,(CC_LONG)count,digest);free(out);close(fd);
    printf("{\"time\":%.9f,\"resident\":%zu,\"pages\":%zu,\"n\":%zu,\"sha\":\"",dt,cached,pages,count);
    for(size_t i=0;i<sizeof(digest);i++)printf("%02x",digest[i]);puts("\"}");
    return 0;
}
```

</details>

<details><summary>一覧と候補パスの計測</summary>

```swift
import Foundation
import Darwin

let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let loops=Int(CommandLine.arguments[2])!
let keys:[URLResourceKey] = [.isDirectoryKey,.creationDateKey,.contentModificationDateKey]
for i in 0..<loops {
    let t0=ProcessInfo.processInfo.systemUptime
    let urls=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:keys,options:.skipsHiddenFiles)
    let t1=ProcessInfo.processInfo.systemUptime
    let books=urls.filter{$0.pathExtension=="cbz"}.sorted{$0.lastPathComponent<$1.lastPathComponent}
    let t2=ProcessInfo.processInfo.systemUptime
    var checksum=0
    for u in books { checksum += CanonicalPath.normalize(u.path).utf8.count }
    let t3=ProcessInfo.processInfo.systemUptime
    print("round=\(i) entries=\(urls.count) books=\(books.count) listingMS=\((t1-t0)*1000) sortMS=\((t2-t1)*1000) canonicalMS=\((t3-t2)*1000) length=\(checksum)")
    fflush(stdout)
}
```

</details>
