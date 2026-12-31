# 内部の構成

## ファイル

- `Sources/CMpv` — libmpv の system library target（`module.modulemap`。ヘッダーとライブラリの場所は `Package.swift` で `.deps/prefix` を指定）
- `Sources/CAribCaption` — libaribcaption の system library target
- `Sources/CoaxPlayer/App.swift` — SwiftUI の画面と AppDelegate（終了時の後始末）。視聴画面だけの 1 ページ（上にデバイスの状態とボタン、映像とその下のチャンネルと番組の行、下に受信状態の 1 行。番組表は映像に重ねる）。設定画面（チューナー・スキャン・表示・番組表・録画・予約・実況の 7 つのタブ）
- `Sources/CoaxPlayer/PlayerModel.swift` — 起動引数、選局・停止、録画、予約録画の開始と終わり、スキャン、受信状態の保持
- `Sources/CoaxPlayer/Reservation.swift` — 予約録画（`RecordingReservation`）と、その一覧の保持・保存（`ReservationStore`）
- `Sources/CoaxPlayer/SharedRecordingState.swift` — 録画の状態をほかのアプリに知らせるファイル（`recording-state.json`）の書き出し
- `Sources/CoaxPlayer/Mp4Converter.swift` — 録画の TS を VideoToolbox で MP4 にする引数と、1 本ずつ順に変換するキュー
- `Sources/CoaxPlayer/Recordings.swift` — 録画一覧（`RecordingLibrary`。`~/Movies/coax/` を読んで .ts と .mp4 をまとめ、長さを測る）、一覧の画面（`RecordingListPage`）、再生中の操作の行（`PlaybackBar`）と再生位置（`PlaybackClock`）
- `Sources/CoaxPlayer/MPVPlayer.swift` — libmpv の初期化、ソフトウェアレンダラでの描画、トラックの選択、イベント処理
- `Sources/CoaxPlayer/Enhancer.swift` — 高精細化（ノイズ除去と超解像、macOS 26 以降）
- `Sources/CoaxPlayer/PixUserland.swift` — PIX-DT295 を pix-userland で使うための、pixd と pix-ts の場所と引数、`pixd --list-json` の読み取り（[dt295.md](dt295.md)）
- `Sources/CoaxPlayer/CoaxProcess.swift` — `coax tune`・`coax scan`・`coax pcsc` とデコーダーの子プロセス。stdout を fd で返し（tune はデコーダーか中継へ）、stderr を 1 行ずつ通知
- `Sources/CoaxPlayer/StreamTee.swift` — coax の出力を mpv へ中継し、録画中はファイルにも書く。字幕の PES もここで取り出す
- `Sources/CoaxPlayer/CaptionExtractor.swift` — TS から、再生中の番組の字幕の PES を取り出す
- `Sources/CoaxPlayer/LogoExtractor.swift` — TS の CDT から局ロゴの PNG を取り出し、パレットを足す
- `Sources/CoaxPlayer/CaptionRenderer.swift` — 字幕を libaribcaption で解読し、映像の表示領域の実ピクセル数で描く
- `Sources/CoaxPlayer/Updater.swift` — GitHub の最新の Release（API の `releases/latest`）で新しい版を確かめ、Homebrew で入れていれば brew で更新して起動し直す
- `Sources/CoaxPlayer/Guide.swift` — 視聴中に集めた番組表（`--schedule` の行）の保持と保存。ネットから取った番組との合わせ
- `Sources/CoaxPlayer/NetGuide.swift` — J:COM の番組表からの番組表の取得
- `Sources/CoaxPlayer/GuideView.swift` — 番組表（視聴画面の下半分に重ねる）
- `Sources/CoaxPlayer/Jikkyo.swift` — ニコニコ実況の設定・状態（`JikkyoModel`）。見ている局に合わせた接続の切り替え、NG ワード、遅れの調整
- `Sources/CoaxPlayer/JikkyoClient.swift` — NX-Jikkyo の WebSocket（視聴セッションとコメント）の受信と再接続
- `Sources/CoaxPlayer/JikkyoArchive.swift` — 録画に合わせた実況の保存と再生。`.jk.json` の形と読み書き（`JikkyoArchive`・`JikkyoArchiveWriter`）、録画 1 本ぶんの記録（`JikkyoRecorder`）、録画の再生中に再生位置に合わせて流す（`JikkyoReplay`）
- `Sources/CoaxPlayer/JikkyoChannels.swift` — 局 → 実況チャンネル（jk）の既定の対応と、設定での上書き
- `Sources/CoaxPlayer/JikkyoOverlay.swift` — コメントの配置（`CommentStage`。行の衝突回避と間引き）と描画（`CommentCanvas`）
- `Sources/CoaxPlayer/DebugSnapshot.swift` — 動作確認用。`--debug` と環境変数 `COAXPLAYER_SNAPSHOT` のときだけ、自分のウィンドウを撮り、実況のオン・オフや局の切り替えを決まった時刻に行う
- `Sources/CoaxPlayer/Channels.swift` — `scan.json` から受信できたチャンネルを読む（リモコンの番号、局ロゴの在りかも）。スキャンで選べる範囲
- `scripts/build-deps.sh` — libmpv と依存ライブラリのビルド
- `scripts/bundle.sh` — `.app` の組み立て
- `scripts/fake-coax.sh` — 動作確認用の coax の代わり

## 選局と再生の流れ

1. 局を選ぶと（起動時は前回最後に見た局）`coax tune --ch N --stats --program --schedule` を起動する（デコーダーを指定していれば、その stdin につなぐ）
2. 出力は `StreamTee` が読んで、パイプ経由で `fdclose://N` として mpv に渡す（mpv が読み終えたら閉じる）。録画中はファイルにも書き、字幕の PES も取り出す
3. coax の stderr の行を画面下に表示する。`now` の行（`--program`）は今の番組として映像の下の行に出す。`now` の行と、それに続く `now-text`・`now-item` の詳細の行は、番組詳細のパネルにも出す（`next` で始まる次の番組の行は使わない）（詳細の行の `\n`・`\t`・`\\` は元に戻す）。それ以外は受信状態として最新の 1 行をそのまま出す（coax がエラーで終わったときはそのメッセージが残る）
4. 「停止」・チャンネル切替・ウィンドウを閉じる・Ctrl-C/SIGTERM では、子プロセスへ SIGTERM を送り、3 秒で終わらなければ SIGKILL して終了を待つ

設定画面でチューナーを PIX-DT295 にしたときは、1 の `coax tune --ch N` の代わりに、pix-userland の `pix-ts` の出力を `coax tune --input - --stats --program --schedule` に流す。デコーダーは通さない。pixd の起動と止め方は [dt295.md](dt295.md) にある。

デバイスの状態は `coax list --tuners --json` で各デバイスを開いて確かめる。`tuners` は開けなくても型番から埋まるので、`probe_error` が無いものだけを見つかったとみなす。選局中は開けないので、確かめる前に再生を止め、見つかったら最後に見た局を選局し直す。coax の再起動は、`pkill -x coaxd` で止めて終わるのを待ち（最大 3 秒）、coax pcsc を立て直してから確かめ直す（coaxd は次の coax が起動する）。

チャンネル一覧（番組表の局の並び、左右の矢印キーの順）は、リモコンの番号（NIT の TS 情報記述子の `remote_control_key_id`）の順に、番号とサービス名を並べる。番号が同じ局が複数受かるときは、スキャンで受けた TS のビットレート（`analysis.bitrate_mbps`）の大きい局を先にする（ワンセグの階層しか受からない局は約 0.4 Mbps になり、後ろへ回る）。起動したときと数字キーで選ぶのは先の局になる。番号が無い古い `scan.json` では物理チャンネル（`27ch` など）を出す。

スキャンは設定画面から、`coax scan --discover=ISDBT --lock-timeout 3s --include '^(選んだ範囲)$' --output <--scan のパス> --restart` を実行し、終わると一覧を読み込み、一覧の先頭の局を見始める（前回の局が一覧にあればその局）。チューナーが PIX-DT295 のときは、`--data-timeout 5s --tune-command <pix-ts のコマンド>` を足す（[dt295.md](dt295.md#スキャン)）。
実行中は設定画面に進捗の行を出し、「中止」で止められる。coax は進捗を残すので、中止した次のスキャンだけは `--restart` を付けずに続きから調べる。

## 番組表

番組表は、視聴中の選局に付けた `coax tune --schedule` の行（EIT のスケジュールの 1 セクションを 1 行の JSON にしたもの）から作る（`Guide.swift`）。地上波の TS には同じ物理チャンネルのサービスの番組表しか無いので、見た局だけが埋まる。27ch（NHK 総合）で、8 日分がそろうまで約 60 秒だった。

1. 物理チャンネルごとに、セクション（original_network_id・transport_stream_id・service_id・テーブル ID・セクション番号）の最新の版を持つ。版が変われば置き換えるので、番組の変更や取り消しも反映される
2. 基本情報（テーブル ID の下位 4 ビットが 0〜7。番組名と説明）と拡張情報（8〜F。詳しい説明の項目だけ）を、サービスと番組 ID でまとめて 1 番組にする。セクションは 1 分ほど続けて届くので、並べ直しは 1 秒まとめて行う
3. 一つの局に複数のサービスがあるときは、最初のサービス（局名を取るもの、`serviceID`）の番組だけを出す
4. セクションのまま `~/Library/Application Support/CoaxPlayer/guide.json` に保存する。書くのは、変わったものがあるときの停止（チャンネル切替）と終了のとき。番組がすべて終わって 1 日たったセクションは捨てる
5. 開始時刻は時差の付かない日本時間の文字列なので、Asia/Tokyo として読む

設定でオンにすると、J:COM の番組表（tvguide.myjcom.jp）のページが使う API からも取る（`NetGuide.swift`）。

1. 局は `2_<サービス ID>_<元のネットワーク ID>` で指し、地域によらない。`scan.json` の最初のサービスの `service_id` と `original_network_id` から作る
2. `https://tvguide.myjcom.jp/api/getEpgInfo/?channels=<局>_<YYYYMMDD>,...` で、1 日ずつ全局をまとめて取る（9 回）。9 日先まで載っている。番組 ID（`eventId`）は EIT と同じ
3. 日の境目の番組は前後の日の両方に入るので、番組 ID でまとめる
4. 放送から集めた番組と、サービスと番組 ID が同じもの、時間が重なるものは捨て、残りを足す。放送の方が新しく、拡張情報もある
5. 保存はせず、起動・スキャンのし直し・オンにしたときに取り、その後は 6 時間ごとに取り直す（失敗したら 10 分後）

番組表（`GuideView.swift`）は、視聴画面の映像の下半分に半透明で重ねる。横に局（一覧と同じ並び）、縦に 1 分 3 ポイントで 1 日（5 時から翌 5 時）を並べる。縦横を 1 つのスクロールにし、局名の行は上に留める（横には表と一緒に動く）。

## 局ロゴ

アンテナで受けた TS には、局ロゴの PNG が CDT（PID 0x29、ARIB STD-B21）で数分おきに流れる。scan.json のサービスのロゴの情報（`logo_transmission_type` が 1 のときの `download_data_id` と `logo_id`。coax は 0 を省くので、無ければ 0）で目当てのロゴを探し、HD 大（64x36、`logo_type` 5）を使う。

1. 中継（`StreamTee.swift`）で TS を読み、CDT のセクションを組み立てる（`LogoExtractor.swift`）
2. ロゴの PNG にはパレットが無く、ARIB の共通固定色（128 色。0〜64 は不透明、65〜127 は半透明）を使う決まりなので、PLTE と tRNS を足してから画像にする
3. `~/Library/Application Support/CoaxPlayer/logos/<物理チャンネル>.png` に保存し、選局したらまずそれを出す。届いたロゴが保存したものと違えば置き換える

## mpv の設定

- 低ビットレートのワンセグで表示開始を早めるため、`demuxer-lavf-probesize=200000`、`demuxer-lavf-analyzeduration=0.5`、`cache=no`、`profile=low-latency` で動かす
- `profile=low-latency` はストリームの解析を省くが、そのままではトラックが一つも見つからないので、`demuxer-lavf-probe-info=yes` で解析させる
- 音声出力は `ao=avfoundation`。mpv にパッチを当てて、AVSampleBufferAudioRenderer に先に渡す量を約 2 秒から 0.25 秒にしている（docs/build.md）。そのうえで `audio-buffer=0.5` を `profile=low-latency`（0 にする）より後に置く。受信はまとまって届くので、溜めが無いと再生が受信の端に追いつき、ほぼ 1 秒ごとに音が途切れるため。実測（温まった状態）で、選局から動き出すまでは約 5.0 秒から 2.3〜2.6 秒に、放送からの遅れは 1.6〜1.8 秒から 0.1〜0.4 秒になり、40 秒の再生で途切れは無かった
- 選局してから 5 秒経っても映像が 1 コマも描かれなければ、1 回だけ選局し直す（`PlayerModel.watchVideo`）。mpv が最初の解析で映像の種類を判定できないと（`Could not find codec parameters for stream 0`）、その再生の間ずっと映像が出ないため。実機で 17 回に 1 回ほど起きた
- `--debug` のときは、選局を始めてからの経過を `trace:` の行で出す（前の再生を止めた・coax とデコーダーの起動・中継の最初のバイトと PCR・mpv の file-loaded と最初のコマと再生開始）。1 秒ごとの `debug:` の行の `lag` は、中継が読んだ最新の PCR と再生位置の差で、放送からの遅れの目安になる
- フルセグは 1080i なので、インターレースの映像だけ解除する（`deinterlace=auto`。bwdif で 1 フィールドずつ出すので、約 60 フレーム/秒になる）
- 二か国語や解説の番組（デュアルモノ。左に主音声、右に副音声）は、そのままだと両方が同時に鳴る。`ad-lavc-o=dual_mono_mode=main` で主音声だけを両方のスピーカーから鳴らす。普通のステレオの番組には効かない。「二か国語」のボタンで `main`・`sub`・`both` を切り替えるときは、`ad-lavc-o` を書き換えてから音声のトラックを外して付け直し、デコーダーを作り直す（音声が一瞬途切れる）

### トラックの選択

アンテナで受けた TS にはフルセグとワンセグの両方が入っていて、mpv は先頭のフルセグを選ぶ。
フルセグを再生できないときはそのままだと何も映らないので、トラックを選ぶ前（`on_preloaded` のフック）にアプリが映像と、それと同じ番組の音声を指定する。

- フルセグを選ぶのは、デコーダーを指定しているとき（`--decoder`）か、解析で映像の大きさが分かったとき（再生できるファイル）
- それ以外と、「ワンセグ」がオンのときは、ワンセグ（H.264）を選ぶ
- 「ワンセグ」を切り替えたときは、再生中のまま同じ選び方で指定し直す（`vid`・`aid` を書き換えるだけで、選局も中継もやり直さない。映像の出力が作り直されるまで数十 ms）
- ワンセグの有無は `track-list/count` を監視して調べ、H.264 の映像のトラックがあるかを画面に知らせる（無ければ「ワンセグ」のボタンを押せなくする）。ワンセグの PMT（0x1FC8）は送られる間隔が長く、`on_preloaded` の後でトラックが増えることがあるので、「ワンセグ」がオンでまだフルセグを映していれば、見つかったところで選び直す
- 録画は中継が受けた TS をそのまま書くので、どちらを映していても全番組（フルセグとワンセグ）を含む

### 音声のトラックの選択（主音声・副音声）

主音声と副音声が別の ES で送られる番組では、映像と同じ番組に音声のトラックが複数ある。アプリは映像を選んだあと、その番組の音声を主音声が先頭になるよう並べ、先頭（利用者が切り替えていればそのトラック）を `aid` に指定する。

- 主音声は、PMT のストリーム識別記述子（0x52）のコンポーネントタグで見分ける。TR-B14 では音声のタグは 0x10〜0x2F で、既定の ES（主音声）が 0x10、ワンセグは 0x83 が主音声になる。番組の中でタグがいちばん小さいものを主音声、残りを副音声とする。タグが取れないときは PID の小さい順に並べ、「音声1」「音声2」と出す
- タグは `CaptionExtractor` が PMT を読むときに、音声（stream_type 0x03・0x04・0x0F・0x11）の PID ごとに集める。ライブは中継の PMT から、録画とファイルの再生は先頭 4 MB から読む。mpv のトラックとは `src-id`（mpegts では PID）で突き合わせる
- mpv（FFmpeg）のトラックの順は、主音声・副音声の区別を表さず、選局のたびに変わる。2026-12-31 の紅白（NHK 総合、主音声 0x110・副音声 0x111）では、PMT はどちらも主音声が先なのに、1 回目の選局は id=1 が 0x110、選局し直すと id=1 が 0x111 になった。以前は同じ番組の最初の音声を選んでいたので、選局の巡り合わせで副音声が鳴り、選局し直すまでそのままだった
- 視聴画面の音声の切り替えは `aid` を書き換えるだけ。選んだトラックは `load`（選局・録画を開く）と `stop` で忘れ、主音声に戻す。`track-list/count` が変わって同じ番組の音声の顔ぶれが変わったとき（PMT の更新で副音声が足されたなど）は選び直す。選んだトラックが残っていればそのまま使う
- 番組が分からない（MP4 など）ときは、音声が 1 つなら mpv に任せる
- `--debug` のときは、選ぶたびに全ての音声のトラック（id・PID・番組・コーデック・lang・title・タグ・チャンネル数・ff-index）と、選んだ `aid` とその理由を出す

## 描画

ソフトウェアレンダラ（`vo=libmpv` + `MPV_RENDER_API_TYPE_SW`）で、映像の表示サイズのまま `bgra` で、IOSurface 付きの CVPixelBuffer に直接描く。
それをそのまま CALayer の contents にし、拡大縮小は CALayer（縦横比を保つ）に任せる。

ソフトウェアレンダラを選んだ理由:

- 主な対象のワンセグ（320x180、15fps）は、CPU で描いても負荷が小さい
- OpenGL は macOS で非推奨で、NSOpenGLView/CGL のコンテキスト管理とスレッドの扱いが増える。SW なら描画キュー 1 本と CALayer だけで済む
- 拡大はレイヤの補間に任せるので、ウィンドウサイズを変えても再描画は要らない

描く先を IOSurface にしてコピーをなくし、CPU での拡大（フルセグの 1440→1920）は `sws-scaler=bilinear` にした。
フルセグ相当（MPEG-2 1440x1080i、15Mbps）で M4 Pro の 1 コアの約 26%（デコード自体は約 2%）。インターレース解除を入れると約 50%。

### 高精細化（macOS 26 以降）

ワンセグのような小さな映像は、使える環境なら常に VideoToolbox で次のように処理してから表示する（切り替えの設定は無い）。

1. 時間方向のノイズ除去（`VTTemporalNoiseFilter`、強さ 0.5）。遅れが出ないよう、後ろのフレームは待たず直前の 1 フレームだけを参照する
2. 低遅延の超解像（`VTLowLatencySuperResolutionScaler`）。対応する一番大きな倍率で拡大する（ワンセグは 4 倍の 1280x720）

- 処理は 1 フレームあたり 3 ms 前後。ワンセグでの CPU 使用率は 1 コアの約 6% から約 11% になる（M4 Pro）
- 超解像が対応しない大きさ（フルセグなど）や、macOS 25 以前、対応しない Mac では何もしない

## 字幕

mpv には字幕を描かせず（`sid=no`）、アプリが別のレイヤーに描く。mpv は映像の大きさ（ワンセグなら 320x180）でしか描けず、拡大すると粗くなるため。

1. 中継（`StreamTee.swift`）で TS を読み、再生中の映像と同じ番組の字幕の PES を取り出す（`CaptionExtractor.swift`）。PMT は PAT からたどるほか、PAT を含まないワンセグの TS のため、決まった PID（0x1FC8〜0x1FCF）も読む。フルセグも届いているときは、mpv が再生している映像の PID で番組を選ぶ
2. libaribcaption で解読し、画面上の映像の表示領域の実ピクセル数（Retina では 2 倍）で描く（`CaptionRenderer.swift`）。文字は CoreText でヒラギノなどのシステムのフォントで描く
3. 0.1 秒ごとに mpv の `time-pos` と字幕の PTS を比べ、その時刻の字幕を出す。`rebase-start-time=no` にして、`time-pos` を放送の時刻（PTS）のままにしている
4. ワンセグの字幕には位置の情報が無い（TR-B14）ので、FFmpeg と同じく左右の中央で下から積む
5. 字幕には縁も背景も無いものが多く、明るい場面で読めないので、すべての文字に不透明の黒の縁（背景なしでは 3 ドット、背景を敷くときは 1.5 ドット）を付ける。libaribcaption の強制縁取りは縁の色に背景色を使うので、解読した字幕の文字ごとに縁の色を黒にしてから描く。放送側の背景は描かない（`aribcc_renderer_set_force_no_background`）
6. 行ごとに半透明の黒を敷く。設定（`captionBackground`）で「なし」を選んだときは敷かない

ファイルの再生では中継を通らないので、字幕は出ない。

## 録画

1. 録画中は、中継しているバイト列を `~/Movies/coax/日時_リモコンの番号_局名_番組名.ts` にも書く。受信したままの TS なので、字幕や番組情報も残る
2. 止めたら、設定画面の「MP4 への自動変換」がオフで、「録画の変換」に引数があるときだけ、同梱の ffmpeg で変換する。`{video}`・`{audio}` は、止めた時点で再生していたもの（`current-tracks/video/src-id` と `audio/src-id`）を `0:i:<PID>` にして渡す（フルセグも届いているときに、再生していない方を選ばないため）。TS は残す。変換の進み具合と結果は画面に出さず、失敗したときだけ stderr に出す
3. 録画中に MP4 を直接書かないのは、MP4 は最後に目次（moov）を書くので、途中で落ちると全体が読めなくなるため
4. 録画を始めるのは、手動（録画のボタン、`--record`）も予約も `startRecording(to:...)` を通し、止めるのはすべて `finishRecording(_:)` を通す。録画の出所（`RecordingSource`。手動か、どの予約か）は `PlayerModel` が持つ

### MP4 への自動変換

設定画面の「録画」タブの「MP4 への自動変換」がオン（最初の設定）のときは、「録画の変換」の引数は使わず、次の引数を配列のまま同梱の ffmpeg に渡す（`Mp4Converter.swift`）。

```
-hide_banner -loglevel error -y -dual_mono_mode main -i <TS> -map <映像> -map <音声>
-vf bwdif=mode=send_frame:parity=auto:deint=interlaced
-c:v <h264_videotoolbox|hevc_videotoolbox> -b:v <ビットレート> [-tag:v hvc1]
-c:a aac -b:a 128k -movflags +faststart <TS の拡張子を .mp4 にしたもの>
```

1. `<映像>`・`<音声>` は「録画の変換」の `{video}`・`{audio}` と同じく、止めた時点で再生していた映像と、その番組の主音声（`0:i:<PID>`。取れなければ `0:v:0`・`0:a:0`）。音声の切り替えで副音声を鳴らしていても、主音声にする
2. ビットレートは画質で決める。H.264 は高画質 10M・標準 6M・省容量 3M、HEVC は 6M・3.5M・2M
3. 放送の 1080i をそのまま圧縮すると動く輪郭に縞が残るので、bwdif でインターレースを解除する。`send_frame` で 1 フレームから 1 フレームを作り、29.97p のままにする（60p にはしない）。`deint=interlaced` なので、インターレースの印が付いたフレームだけを解除し、プログレッシブの映像は手を加えずに通す。bwdif は CPU で動くが、変換の時間はほぼ変わらない（3 分の 1080i で約 17.7 秒、CPU 時間は約 2 割増える）
4. HEVC は QuickTime と Finder のプレビューで開けるよう `-tag:v hvc1` を付ける
5. 変換は直列の DispatchQueue で 1 本ずつ行う。予約が続いて録画がいくつも終わっても、エンコーダーを取り合わない
6. ffmpeg の終了コードが 0 で MP4 が空でなければ成功とする。失敗したら作りかけの MP4 を消し、TS を残して stderr に出す（ffmpeg のエラーもそのまま stderr に出る）
7. 「変換できたら TS を消す」がオン（最初の設定、`mp4DeleteTS`）なら、さらに次をすべて満たすときだけ、その変換の元の TS を消す。どれかを満たさなければ TS を残し、理由を stderr に出す。消したときはファイル名・大きさ・両方の長さを stderr に出す
   - TS の長さが読める。同梱の ffmpeg は ffprobe を持たないので、`ffmpeg -i` の `Duration:` を読む（ffprobe の `format=duration` と同じ値）。stderr には局名が UTF-8 でないまま出るので、読めないバイトは置き換えて読む
   - MP4 を AVFoundation で開け、再生でき、映像のトラックがあり、各トラックのサンプルの合計（`totalSampleDataLength`）がファイルの大きさに収まる。AVFoundation で開けることで、Finder・QuickTime で開けることも確かめる。faststart の MP4 は目次が頭にあり、後ろが切れても長さは読めるので、サンプルの合計で切れていないかを見る
   - 長さの差が 5 秒以内。TS の長さは EPG・データ放送などのストリームを含めた全体で、映像と音声だけの MP4 より 1〜2 秒長く出る（3 分の実録画で TS 182.12 秒、MP4 180.38 秒）。受信が途切れて途中が欠けた TS では、差は数十秒以上になる
8. `scripts/build-deps.sh` の ffmpeg は、必要なものだけを入れる構成なので、`--enable-encoder` に `h264_videotoolbox,hevc_videotoolbox` を足してある。古い `.deps` で組んだ ffmpeg にはこれが無く、変換は失敗する（TS は残る）

## 録画一覧と再生

視聴画面の「録画一覧」で、`RecordingListPage` を映像の上に重ねる（`PlayerModel.showsRecordings`。番組表とは同時に出さない）。

1. 開くたびに `RecordingLibrary.refresh()` で `~/Movies/coax/` を読み直す。読み込みと長さの測定は直列の DispatchQueue で行い、画面を止めない。拡張子を除いたパスが同じ `.ts` と `.mp4` は 1 件（`RecordingItem`）にまとめる。並びはファイル名の日時の新しい順
2. 日時・局名・番組名はファイル名を `_` で 5 つまでに分けて読む（`yyyy-MM-dd`・`HHmm`・番号・局名・残りが番組名）。読めなければファイル名と作成日時を使う
3. 長さは再生に使うファイルで測る。MP4 は AVFoundation の `duration`、TS は `ffmpeg -i` の `Duration:`（`Mp4ConvertQueue.duration(of:)`。AVFoundation は TS を開けず、同梱の ffmpeg は ffprobe を持たない）。測った長さは、パスごとに大きさと更新日時が同じ間だけ使い回す
4. 再生に使うのは MP4（無ければ TS）。ただし `Mp4ConvertQueue` が変換を待っている・変換中の TS（`isConverting`）があれば、作りかけの MP4 は使わず TS を使う
5. 消せないのは、録画中（`PlayerModel.recording` か、`recording-state.json` の `filePath` が同じ。後者は読むだけ）と変換中のもの。消すときは `FileManager.trashItem` でゴミ箱に入れる（数秒かかることがあるので裏のスレッドで行う）

再生（`PlayerModel.playRecording(_:)`）は次の順に行う。

1. 録画中（`recording`）、予約の録画が途切れて続きを待っているとき（`activeReservationID`）、予約の選局を待っているとき、スキャン中は再生しない。`stop()` は録画も止めるため
2. `stop()` でライブを止めてチューナーを放し、`player.prefersOneSeg` を false にする（録画の TS にワンセグがあってもフルセグを映す）
3. mpv に `loadfile <path> replace -1 rebase-start-time=yes,vd-lavc-threads=0` で渡す。ライブ向けの `rebase-start-time=no`（字幕の PTS と比べるため）と、low-latency のプロファイルの 1 スレッドのデコードを、このファイルの間だけ戻す。これで `time-pos` は 0 から始まり、`seek <秒> absolute` がそのまま使える
4. 0.25 秒ごとに `time-pos`・`duration`・`pause` を読んで `PlaybackClock` に入れる（シークバーだけがこれを見るので、画面全体は描き直さない）。シークバーはドラッグ中は `absolute+keyframes`、離したときは `absolute+exact` で移る
5. mpv の END_FILE が「ストリーム終了」かエラーなら、再生をやめて録画一覧に戻る。ライブを止めた直後に前の中継の END_FILE が届くことがあるので、録画の START_FILE が届くまでの END_FILE は無視する。8 秒経っても mpv の `path` が録画にならなければ、開けなかったとして一覧に戻る

`stop()` は再生の後始末（`endPlayback()`）も行う。一時停止を解き、`prefersOneSeg` を視聴の設定に戻す。「ライブに戻る」は `stop()` のあと `watchLast()` で最後に見ていた局を選ぶ。予約録画の開始時刻には、ファイルの再生と同じく `play` で予約の局へ切り替える。

録画に `.jk.json` があれば、再生を始めるときに `JikkyoReplay.load` で読み、保存した実況を流す（下の「録画に合わせた実況」）。削除では `.jk.json` も一緒にゴミ箱に入れる（`RecordingItem.files`）。

同梱の FFmpeg（libmpv も使う）に、MP4 を読む `mov` のデマルチプレクサーと、HEVC のデコーダー・パーサーを入れてある（`scripts/build-deps.sh`）。古い `.deps` で組んだものでは、MP4 は「unrecognized file format」で開けない（一覧に戻って理由を出す）。

## 予約録画

番組表の番組を右クリックして予約する（`GuideView.swift` の `GuideCell` の contextMenu）。始まっている番組は予約できない。予約は `RecordingReservation`（物理チャンネル・局名・番号・サービス ID・番組 ID・番組名・開始・終わり・状態・録画したファイル・失敗の理由）として、`~/Library/Application Support/CoaxPlayer/reservations.json` に保存する（`ReservationStore`。一時ファイルに書いてから置き換える）。

1. 終わりは予約した時点の番組表の長さで決める（長さの無い番組は 1 時間）。あとから番組表が変わっても動かさない
2. 状態は scheduled（予約中）・recording（録画中）・completed（完了）・failed（失敗）・cancelled（取消）。取り消しは cancelled にして残し、終わったものは利用者が設定画面の「予約」タブで消すまで残す
3. アプリが動いている間だけ実行する（launchd などは使わない）。`PlayerModel` が 2 秒ごとのタイマーで予約を確かめる

開始時刻を過ぎた scheduled の予約は次のように始める。

1. 手動で録画していれば割り込まず、その予約を failed（手動録画中）にする。スキャン中も failed にする
2. ほかの予約を録画中なら failed にする。ただし、前の予約が延長（番組の終わりから 60 秒）の間なら、前の録画を completed にして止め、次の予約を始める（同じ局の続けての番組で、後の番組の頭を落とさないため）
3. 見ている局が予約の局でなければ `play` で切り替え、画面下の行にその旨を出す（ファイルの再生中も切り替える）
4. 予約の局の中継（`StreamTee`）ができたら録画を始める。選局には数秒かかるので、開始時刻から 30 秒の間は試し続け、それでも始められなければ failed にする。同時に始まる予約が複数あれば、開始・予約の早いものを先にし、ほかは待たせる
5. ファイル名は手動の録画と同じ形で、日時は番組の開始時刻、番組名は予約した番組名にする。同じ名前があれば `_2` などを付ける

番組の終わりの 60 秒後に録画を止め（`finishRecording(.scheduled)`）、completed にする。止めたあとの変換は手動の録画と同じ。

録画中の予約は、止まり方で状態を決める。

- 録画のボタンで止めたら cancelled（理由を残す）。アプリを終了したら failed
- 選局し直し（映像が出ないときの選び直し、デコーダーが終わったときのワンセグへの切り替え、coax の終了など）で止まったら、予定の時間内なら recording のまま続きを待つ。同じ局の中継ができたら、`_2`・`_3` を付けた続きのファイルに書く。10 秒たっても選局されなければ予約の局を選び直し、60 秒たっても再開できなければ failed にする。ほかの局に切り替えられたら failed にする（そこまでのファイルは残す）

起動したときは、開始時刻（から 30 秒）を過ぎた scheduled を failed（取り逃し）に、recording のまま残っていたもの（落ちたとき）を failed にする。

## 共有の録画の状態

ほかのアプリ（RemoTV）がチューナーの競合を避けられるよう、録画を始めたときと止めたときに `~/Library/Application Support/TorneShared/recording-state.json` を書く（`SharedRecordingState.swift`）。書き出しは `startRecording(to:...)` と `finishRecording(_:)`（と予約を終えるところ）にまとめてある。

```json
{
  "recording": true,
  "channel": { "physical": "27", "name": "ＮＨＫ総合１・東京" },
  "program": { "title": "番組名", "startedAt": "2026-12-28T21:00:00+09:00", "plannedEndAt": "2026-12-28T22:01:00+09:00" },
  "source": "reservation",
  "filePath": "/Users/.../Movies/coax/2026-12-28_2100_1_ＮＨＫ総合１・東京_番組名.ts",
  "updatedAt": "2026-12-28T21:00:02+09:00"
}
```

1. `physical` は `Channel.channel` のまま（`27` や `C13`）。日時は日本時間の ISO 8601
2. `plannedEndAt` は手動の録画では null、予約では番組の終わり + 60 秒。`program.title` は、手動の録画で番組名が分からなければ null
3. 止めたら `recording` を false にし、`channel`・`program`・`source`・`filePath` を null にする（ファイルは消さない）
4. 予約の録画が選局し直しで途切れて続きを待つ間は、録画中のままにしておく（その間にほかのアプリにチューナーを使わせない）。続きを書き始めたら `filePath` を続きのファイルに書き直す（`startedAt` は番組の開始時刻のまま）
5. 一時ファイルに書いてからリネームする。書けなくても録画は止めず、stderr に出す
6. 起動したとき、ファイルが録画中のまま残っていれば（前回落ちたとき）false に書き直す

## ニコニコ実況

NX-Jikkyo（tsukumijima/NX-Jikkyo）から受信だけを行う（`JikkyoClient`）。外部のライブラリは使わず、`URLSessionWebSocketTask` で話す。手順は NX-Jikkyo の `server/app/routers/websocket.py` と KonomiTV の `LiveCommentManager.ts` に合わせた。

1. 視聴セッション `wss://nx-jikkyo.tsukumijima.net/api/v1/channels/jkN/ws/watch` につなぎ、`{"type":"startWatching","data":{"reconnect":false}}` を送る。`seat`（`keepIntervalSec`）と `room`（`messageServer.uri`・`threadId`・`yourPostKey`）が届く。`ping` には `pong` を返し、`keepIntervalSec` ごとに `keepSeat` を送る（今のサーバーはどちらも読み捨てるが、互換のため送る）
2. `room` の `messageServer.uri`（コメントの WebSocket。サブプロトコルは付けない）につなぎ、旧ニコ生と同じ `[{"ping":{"content":"rs:0"}},{"ping":{"content":"ps:0"}},{"thread":{"version":"20061206","thread":<threadId>,"threadkey":<yourPostKey>,"user_id":"","res_from":-10}},{"ping":{"content":"pf:0"}},{"ping":{"content":"rf:0"}}]` を送る
3. `thread`（`resultcode` が 0）のあと過去のコメントが届き、`rf:0` の ping が返る。そこから後が今のコメント。過去のものは出さない
4. コメントは `{"chat":{...}}`。`date`・`date_usec`（投稿の時刻）、`content`（本文）、`mail`（`184`・色の名前か `#RRGGBB`・`ue`/`naka`/`shita`・`big`/`medium`/`small`。後ろの語を優先）、`user_id` を使う。色の値は KonomiTV の `CommentUtils` に合わせた。`premium` が 2 以上で `/` で始まるもの（運営のコマンド）は出さない。改行は空白にし、120 文字で切る
5. 視聴セッションの `disconnect`・`error`、どちらかのソケットが閉じたら、両方を閉じて 2 秒から倍々（最大 60 秒）の間隔でつなぎ直す。60 秒以上つながっていたら間隔を 2 秒に戻す（番組の切れ目の `END_PROGRAM` など）
6. 無受信の見張り。コメントのソケットだけが、エラーも閉じる知らせも無いまま黙って止まることがある（視聴のソケットの `statistics` は届き続ける）。そこで、ソケットごとに最後に何かを受けた時刻を持ち、次のどれかでセッションを張り直す
   - コメントのソケットから、しきい値（既定 90 秒）を超えて何も届かない。コメントの少ない局で誤って張り直さないよう、30 秒ごとに `[{"ping":{"content":"keep:N"}}]` を送る。サーバーはこれをそのまま返すので、生きていれば 30 秒に 1 回は必ず届く（返りもコメントも受信として数える）。あわせて `URLSessionWebSocketTask.sendPing` も打ち、失敗したら張り直す
   - 視聴のソケットから、90 秒（しきい値が 90 秒より長ければしきい値）を超えて何も届かない。サーバーは 30 秒ごとに `ping` を送ってくる
   - `statistics` のコメント数が 3 件以上増えたのに、しきい値を超えてコメント（`chat`）が 1 件も届かない
   見張りで張り直すときは 2 秒待ち、続けて張り直すたびに 10・30・60 秒と間を空ける。今のコメントが 1 件届けば最初に戻す。発動したら `COAXPLAYER_JIKKYO_LOG` の有無によらず、`jikkyo: 見張り発動 [表示用|録画用] 時刻 jkN: 理由` を stderr に出す。しきい値と ping の間隔は環境変数 `COAXPLAYER_JIKKYO_STALL_SEC`（最小 5）・`COAXPLAYER_JIKKYO_HEARTBEAT_SEC`（最小 5）で変えられる。試験用の `COAXPLAYER_JIKKYO_SIMULATE_STALL_SEC=N` は、つないでから N 秒後にコメントのソケットから届くものを読み捨て（クライアントごとに最初の 1 回だけ）、止まった状態をまねる
7. 受信の処理（ソケットごとの受信の繰り返し、`keepSeat`、ping）は別の Task で回し、セッションは「どれかが終わる・見張りが発動する・取り消される」の最初の 1 つで終える。`URLSessionWebSocketTask.receive()` は、アプリの中ではソケットを閉じても戻らないことがあり、タスクグループで全部の子を待つとセッションが終わらない（つなぎ直しが起きず、局を替えるたびに前のセッションも残っていた）。残った子は取り消して待たずに置いていき、そのあとに戻ってきたものは捨てる

`PlayerModel.current` が変わるたびに `JikkyoModel.setChannel` を呼び、jk が変われば切ってつなぎ直す。オフ、チャンネルを見ていない、対応が無いときはつながない。どれもメインスレッドで動くが待たないので、選局・再生・録画の処理には入らない。

描画は `CommentOverlayView`（映像と同じ枠）。SwiftUI のビューのままだと映像の NSView の下に隠れるので、`NSHostingView`（`hitTest` で nil を返し、クリックは下へ通す）に `CommentCanvas` を載せ、映像の上・字幕の下に重ねる。mpv には触らない。`TimelineView(.animation)` で毎フレーム `CommentStage.advance` を呼び、`Canvas` に `Text(verbatim:)` で描く（本文はマークアップとして読まない）。縁取りは影のフィルター（暗い色の文字は白、ほかは黒）。

1. 出す時刻は「投稿の時刻 + 遅れの調整」（届いた時刻より前にはしない。15 秒より先にもしない）。待つ列は 400 件まで（溢れたら古いものを捨てる）
2. 映像の高さを `13 / 文字の大きさの倍率` 行に分ける。流れるコメントはどれも `流れる速さ` の秒数で横切る（速さは `(映像の幅 + 文字の幅) / 秒数`）。上の行から、先のコメントの尾が右端から出きっていて、かつ追いつかない行を探す。無ければ、重なる相手の中で最も前に出たものの行へ重ねる
3. 上・下の固定コメントは 3 秒出す。上（下）から空いた行に置き、無ければ最も古い固定コメントを消してその行へ置く。幅に収まらないときは縮める
4. 同時に出すのは 80 件まで。超えたら古い順に消す
5. 出すものが無い間は `TimelineView` を止める。`JikkyoModel.revision` はコメントが届いたときと、出し終わる時刻（`CommentStage.busyUntil`）を過ぎたときに増え、そのたびに `TimelineView` の止める・動かすを決め直す
6. `Canvas` の中で `timeline.date` を読む。読まないと、SwiftUI は `Canvas` が変わっていないとみなして毎フレームは描き直さず、コメントが届いたときにしか描かれない（流れずに止まって見える）

## 録画に合わせた実況

保存（`JikkyoRecorder`）:

1. `PlayerModel.startRecording` が録画を始めたら `JikkyoModel.startRecording` を呼ぶ。設定「録画時に実況も保存する」（`jikkyoRecord`、最初はオン）がオンで、その局の jk があれば、録画と同じ名前の `.jk.json` を作って記録を始める。`finishRecording` で閉じる（予約の録画が途切れて続きのファイル `_2` に移るときは、ファイルごとに別の `.jk.json` になる）
2. 受信の経路は `JikkyoModel.syncRecorder` が決める。表示用の `JikkyoClient` が同じ jk を受けていれば、その受信（`handle(.comment)`）をそのまま回す。表示がオフ・別の jk のときは、録画用に別の `JikkyoClient` を張る（記録を閉じたら切る）。表示を途中で入り切りしたら、その場で切り替える
3. 書くのは録画を始めた時刻以後に投稿されたものだけ。NG ワードも含めてすべて書く（NG は再生のときに当てる）。つなぎ直したときの過去のコメント（最大 10 件）は、録画中に投稿されたものなら書く（切れていた間の穴埋め）。同じコメント（投稿の時刻・user_id・本文が同じ）は直近 500 件の中で二度書かない
4. `t`（ミリ秒）は「投稿の時刻 + 遅れの調整 − 録画を始めた時刻」。遅れの調整は録画を始めたときの値を足し込み、`delayMs` にも残す。ライブでは届く前には出せないので負の調整は効き切らないが、保存では足し込んだとおりの時刻になる
5. 書き込みは裏の直列キューで 1 件ずつ書き足す（`{"…ヘッダー…","comments":[` のあとに 1 行 1 件）。閉じるときに `],"endedAt":…,"count":N}` を書く。記録に使っている接続（表示用の共有でも裏の接続でも）が途切れてつなぎ直したときは、その録画の経過ミリ秒・理由・見張りによるものかを覚えておき、閉じるときに `"gaps":[{"t":…,"reason":…,"stalled":…}]` として足す（無ければ書かない）。見張りで張り直したときは、その前のしきい値ぶんも取りこぼしている見込みがある。あわせて `jikkyo: 録画用: … の記録に欠けがありうる` を stderr に出す。メモリには溜めない。閉じられなかったファイル（落ちたとき）は、読むときに末尾の `,` を落として `]}` を補う

再生（`JikkyoReplay`）:

1. コメントを `t` の順に読み込み、専用の `CommentStage` に積む。この `CommentStage` は `clock` に再生位置（秒）を返す関数を持ち、出す時刻も描く時刻も再生位置で数える（ライブはこのプロセスの起動からの秒）。レーンの割り当て・流れ方・同時に出す数の上限はライブと同じ
2. 再生位置は、0.25 秒ごとの `tickPlayback` で mpv の `time-pos` に合わせ、その間は経過時間で補う。ずれが 0.1 秒を超えたら合わせ直し、1.5 秒を超えたら飛んだとみなして出し直す
3. 一時停止中は再生位置を止め、`CommentStage.frozen` で `TimelineView` も止める（流れているコメントはその場に止まる）
4. シーク（`seekPlayback`）では、出しているコメントを消し、移った先の時刻以後のコメントから積み直す（前のコメントは遡って出さない）。シークの直後は mpv の `time-pos` がまだ前の位置のことがあるので、移った先に届くまで（最大 2 秒）合わせ直さない
5. 1 秒先までのコメントを積んでおく。再生バーの「実況」（`jikkyoReplayEnabled`、最初はオン）がオフなら積まない

## 実装上の制限

- 拡大は CALayer の補間なので、mpv のスケーラ（シェーダ）による高画質化は効かない。OSD も映像サイズで描かれる（字幕は別のレイヤーに描く）
- 停止は子プロセスの終了を待つ間（最大 3 秒）メインスレッドを止める
- アプリが SIGKILL などで強制終了した場合、子プロセスは直接は止めない。coax は stdout のパイプが閉じて書き込みに失敗した時点で終わる想定
- `estimated-vf-fps` は SW 描画では取れず、インターレース解除後の値も反映しない（`--debug` では描画フレーム数を代わりに出す）
