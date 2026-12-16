# yobu — エージェントが声で呼び出すアプリ

エージェント(Claude、Codex、Antigravity など)が文を送ると、この Mac が読み上げる。
声で返事するか(「はい」などの短い返事か、「ずんだもん、…」と呼びかける)、窓のボタンを押すか、返事を書き込むまで、目覚まし時計のように何回でも繰り返す。
返事は、呼び出したエージェントのコマンドの出力として戻る。

## エージェントからの使い方

```bash
yobu -f Claude "ビルドが終わりました。デプロイしていいですか"
```

- 返事が来るまで止まって待ち、返事を標準出力に出して終了コード 0 で終わる。
- 既定で 100 秒待つ(`-t 秒` で変える)。それまでに返事が無ければ終了コード 3 で戻り、
  `yobu wait <id>` と出る。呼び出しは鳴り続けているので、そのコマンドで続きを待つ。
- `yobu cancel <id>` で取り消し、`yobu status` で鳴っている呼び出しの一覧。
- `-f` は名乗る名前。読み上げは「Claude からです。…」で始まる。
- ボタンだけ押された場合の返事は「(クリックで了解。言葉での返事はなし)」。

CLI を使えない場合は HTTP で直接送る(127.0.0.1 だけで待ち受け)。

| 入口 | 内容 |
|---|---|
| `POST /call` | 本文が読み上げる文。ヘッダ `X-From`(名前)、`X-Wait`(待つ秒数)、`X-Repeat`(繰り返す間隔の秒数)。200 = 返事、202 = まだ(ヘッダ `X-Call-Id`) |
| `GET /wait?id=` | 続きを待つ。返り方は同じ |
| `POST /cancel?id=` | 取り消す。待っている側には 410 |
| `GET /status` | 鳴っている呼び出し(JSON) |

## 動き

1. 文を読み上げる。声は次の順で選ぶ。
   - VOICEVOX のエンジンが `127.0.0.1:50021` で応えれば、ずんだもん。文は Claude が「〜なのだ」口調に言い換える。
     エンジンは `~/voicevox_engine/macos-arm64/run`、常駐は launchd の `com.voicevox.engine`。
   - 応えなければ Mac の声。
   同じ文の 2 回目からは作り直さずにすぐ鳴る。
2. 読み上げのあと、次の読み上げまでマイクを聞き続ける。文字起こしは Mac の中で行う。
3. 声の返事として受け取るのは次の 2 つだけ。それ以外の声(子供の声、テレビ、独り言)は Mac の中で捨て、
   どこにも送らない。
   - 「はい」「OKです」「わかりました」「ちょっと待って」のような、**明らかな短い返事**。そのまま返事になる。
   - 「ずんだもん、デプロイはまだだめ」のように **「ずんだもん」と呼びかけた声**。Claude が返事の部分を
     取り出して整える。ずんだもんのことを他の人と話しているだけなら返事にしない。
   返事を受け取ると「伝えます」と言って終わる。
4. 返事が無いまま 1 分たったら、同じ文をもう一度読み上げて 2 に戻る。間隔は読み上げの始まりから
   次の読み上げの始まりまでで、既定は 60 秒(`yobu -r 秒` で呼び出しごとに、`repeatSeconds` で既定を変える)。
5. 呼び出しが重なったら順番に 1 件ずつ鳴らす。

判定に送るのは呼び出し文と文字起こしだけ。鍵は `~/keys/for_dictation.txt`。
鍵が無い・通信できないときは、聞こえた文をそのまま返事にする。

## 設定

```bash
defaults write local.yobu judgeModel claude-opus-5-5    # 判定と言い換えのモデル(既定は claude-haiku-5-5)
defaults write local.yobu repeatSeconds 30              # 読み上げを繰り返す間隔の既定(秒、既定は 60)
defaults write local.yobu replyWord off                 # 呼びかけ無しのどんな声でも返事として判定する
defaults write local.yobu zundaStyle あまあま            # ずんだもんの声の種類(既定は ノーマル)
defaults write local.yobu zundaTone off                 # 「〜なのだ」への言い換えをやめる
defaults write local.yobu voice Kyoko                   # Mac の声の種類
```

## 作り直し・常駐

```bash
./build.sh      # 作り直す。常駐中なら入れ替わる
./install.sh    # launchd に登録(com.yobu.app)、yobu を ~/.local/bin に置く
launchctl bootout gui/$UID/com.yobu.app   # 常駐をやめる
launchctl bootout gui/$UID/com.voicevox.engine   # ずんだもんをやめる(声は Mac の声になる)
```

ログは `~/Library/Logs/yobu/yobu.log`。ポートは 9400(`~/servers.txt` に登録済み)。
