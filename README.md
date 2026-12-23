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

## VOICEVOX で読み上げるだけ（返事待ちなし）

テキストを受け取って VOICEVOX で音声再生するだけの単純な CLI（`yobu-say` / `yobu say`）も同梱している。
常駐アプリ（`yobu.app`）や LLM は通さず、VOICEVOX エンジン（既定 `http://127.0.0.1:50021`）へ直接投げて `afplay` で再生して終了する。

```bash
yobu-say "ビルドが終わりました"
yobu say "ビルドが終わりました"                # 同じ動作（yobu のサブコマンド経由）
echo "標準入力からも読めます" | yobu-say
yobu-say --style あまあま --speed 1.2 "こんにちは"
yobu-say -s 3 "話者 ID を直接指定"
yobu-say --list                               # 使える話者・スタイル・ID の一覧
```

既定の話者は `ずんだもん`、スタイルは `defaults read local.yobu zundaStyle`（未設定なら `ノーマル`）、URL は `VOICEVOX_URL` または `local.yobu voicevoxURL`（未設定なら `http://127.0.0.1:50021`）。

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
3. マイクで拾った書き起こしは **ずんだもん会話エージェント（Claude Sonnet 5.5 + 構造化出力）** が受け取り、次の 3 つから行動を選ぶ。
   - **無視 (`ignore`)**: 家族との会話・テレビ音声・雑音・読み上げの回り込み・呼び出し内容のオウム返しや家族への説明など。反応せず聞き続ける（迷ったら `ignore`）。
   - **会話 (`reply_to_user`)**: 「ちょっと待って」「え、どのブロック？」などへの待機応答・質問回答・聞き返しをずんだもんの声で返し、会話を続ける（次の催促タイマーも状況に応じて延長）。
   - **伝達 (`complete`)**: 会話全体を通じて呼び出しへの返事が揃ったら、ずんだもんが一言確認を読み上げてから、追加情報・指示を含めた返事を呼び出し元エージェントへ返す。
4. 返事が無いまま 1 分たったら、同じ文をもう一度読み上げて 2 に戻る。間隔は読み上げの始まりから
   次の読み上げの始まりまでで、既定は 60 秒(`yobu -r 秒` で呼び出しごとに、`repeatSeconds` で既定を変える)。
5. 呼び出しが重なったら順番に 1 件ずつ鳴らす。

判定に送るのは呼び出し文と文字起こしだけ。鍵は `~/keys/for_dictation.txt`。
鍵が無い・通信できないときは、聞こえた文をそのまま返事にする。

## 設定

```bash
defaults write local.yobu judgeModel claude-opus-5-5    # 会話エージェントのモデル(既定は claude-sonnet-5-5)
defaults write local.yobu zundaModel claude-haiku-5-5   # 呼び出し文のずんだもん言い換えモデル(既定は claude-haiku-5-5)
defaults write local.yobu repeatSeconds 30              # 読み上げを繰り返す間隔の既定(秒、既定は 60)
defaults write local.yobu replyWord strict              # 「ずんだもん」と呼びかけた声だけを LLM に送る(既定はすべて LLM で判定)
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

ログは 2 種類あり、聞き取った発話(返事にならなかったものも含む)と LLM の判定結果・理由・レイテンシをすべて残す。
- `~/Library/Logs/yobu/yobu.log` — 人が読む用のテキストログ
- `~/Library/Logs/yobu/events.jsonl` — 解析用の構造化 JSON Lines ログ

判定・会話を声を出さずに試すこともできる:
```bash
# 単発判定テスト
./build/yobu.app/Contents/MacOS/yobu --judge "ブロックを戻してください" "戻しました。OKです" "ママおなかすいた"
# マルチターン会話テスト
./build/yobu.app/Contents/MacOS/yobu --chat "オレンジが青に合体したから外して黄緑も正立させて" \
  "なんてブロックついてったから離れさせてくれ。" \
  "え、どのブロック？" \
  "はいはいちょっと待って" \
  "戻したよ、オレンジ少し左にずらしておいた"
```

ポートは 9400(`~/servers.txt` に登録済み)。
