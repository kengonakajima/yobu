# yobu — エージェントが声で呼び出すアプリ

エージェント(Claude、Codex、Antigravity など)が文を送ると、この Mac が読み上げる。
声で返事するか、窓のボタンを押すか、返事を書き込むまで、目覚まし時計のように何回でも繰り返す。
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
| `POST /call` | 本文が読み上げる文。ヘッダ `X-From`(名前)、`X-Wait`(待つ秒数)。200 = 返事、202 = まだ(ヘッダ `X-Call-Id`) |
| `GET /wait?id=` | 続きを待つ。返り方は同じ |
| `POST /cancel?id=` | 取り消す。待っている側には 410 |
| `GET /status` | 鳴っている呼び出し(JSON) |

## 動き

1. 文を読み上げる(120 字を超える文は、2 回目から冒頭だけ)。声は次の順で選ぶ。
   - VOICEVOX のエンジンが `127.0.0.1:50021` で応えれば、ずんだもん。文は Claude が「〜なのだ」口調に言い換える。
     エンジンは `~/voicevox_engine/macos-arm64/run`、常駐は launchd の `com.voicevox.engine`。
   - 応えなければ Google の Gemini TTS(鍵は `~/keys/gemini-tts-geminitest202501.txt`、1 文で 3〜4 秒)。
   - それも作れなければ Mac の声。
   同じ文の 2 回目からは作り直さずにすぐ鳴る。
2. 読み上げの直後に 8 秒だけマイクを聞く。文字起こしは Mac の中で行う。
3. 何か聞こえたら、返事かどうかを Claude に判定させる(テレビや他人の会話を返事にしないため)。
   返事なら「伝えます」と言って終わる。返事でなければ 1 に戻る。
4. 呼び出しが重なったら順番に 1 件ずつ鳴らす。

判定に送るのは呼び出し文と文字起こしだけ。鍵は `~/keys/for_dictation.txt`。
鍵が無い・通信できないときは、聞こえた文をそのまま返事にする。

## 設定

```bash
defaults write local.yobu judgeModel claude-haiku-5-5   # 判定のモデル(既定は claude-opus-5-5)
defaults write local.yobu zundaStyle あまあま            # ずんだもんの声の種類(既定は ノーマル)
defaults write local.yobu zundaTone off                 # 「〜なのだ」への言い換えをやめる
defaults write local.yobu googleVoice Puck              # Google の声の種類(既定は Kore)
defaults write local.yobu googleModel gemini-3.8-flash-lite-tts   # Google のモデル(既定は gemini-3.8-flash-tts)
defaults write local.yobu tts mac                       # Google を使わず Mac の声にする
defaults write local.yobu voice Kyoko                   # Mac の声の種類
```

## 作り直し・常駐

```bash
./build.sh      # 作り直す。常駐中なら入れ替わる
./install.sh    # launchd に登録(com.yobu.app)、yobu を ~/.local/bin に置く
launchctl bootout gui/$UID/com.yobu.app   # 常駐をやめる
launchctl bootout gui/$UID/com.voicevox.engine   # ずんだもんをやめる(声は Gemini になる)
```

ログは `~/Library/Logs/yobu/yobu.log`。ポートは 9400(`~/servers.txt` に登録済み)。
