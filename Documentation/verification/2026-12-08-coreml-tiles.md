# Real-ESRGAN の実行デバイスとタイル一括推論

Apple M4 Max で、アプリに同梱する設定と同じ Real-ESRGAN anime6b 4× モデル（256 px、余白 8 px）を測定した。入力は色勾配と格子から生成した 960×1280 px の PNG 一枚で、各回の出力は 3840×5120 px、24 タイル。同一モデルとコンパイル済みキャッシュを全条件で再利用した。

| computeUnits | 1回のタイル数 | 1ページ中央値 (ms) | 推論後の最大フットプリント (MiB) | 出力ハッシュの先頭12桁 |
|---|---:|---:|---:|---|
| all | 1 | 1159.6 | 117.2 | a43118cb16b2 |
| ane | 1 | 1153.8 | 116.7 | a43118cb16b2 |
| gpu | 1 | 1288.2 | 656.4 | 474b8c1071f7 |
| all | 4 | 1143.2 | 188.6 | a43118cb16b2 |
| ane | 4 | 1208.5 | 193.8 | a43118cb16b2 |
| gpu | 4 | 1293.8 | 718.7 | 474b8c1071f7 |
| all | 8 | 1234.4 | 248.9 | a43118cb16b2 |

計算計画は `MLComputePlan` の preferred device を確認した。全276演算が、`.all` と `.cpuAndNeuralEngine` では ANE、`.cpuAndGPU` では GPU を優先した。GPUで得た画素はANEの画素と異なり、各デバイス内では決定的だった。

測定は上表の条件を順方向と逆方向に1回ずつ、各条件を新しいプロセスで3反復した。中央値は各プロセスの初回を除く4回。ページ時間はピクセル変換・タイル入出力・推論を含み、モデルロード・PNGの符号化を除く。4枚一括の差は約1.4%で、推論時メモリが増えた。現行の `.all` と超解像の1枚ずつの推論を維持する判断とした。ノイズ除去は別モデルで、アプリは既に複数タイルの一括推論を使う。

再測定には開発用 `enhance-bench info --model-dir <model> --units <all|ane|gpu>` と `enhance-bench run --model-dir <model> --in page.png --out out.png --units <units> --batch <1|4|8> --repeat 3 --json result.json` を使用する。モデルの SHA-256 は `d33e0d579cd4deb3595cffa797f57f5aed0ec093ac7d8c86ea0bac088fc8fb63`。
