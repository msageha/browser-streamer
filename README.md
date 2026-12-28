# browser-streamer

[![CI](https://github.com/msageha/browser-streamer/actions/workflows/ci.yaml/badge.svg?event=pull_request)](https://github.com/msageha/browser-streamer/actions/workflows/ci.yaml)

Web ページをコンテナの中の Chromium で開き、その画面と音声を YouTube Live と Twitch へ同時に配信するコンテナです。配信するかどうかは、別に用意した状態の URL が決めます。状態の URL が「配信中」を返している間だけ送り、そうでなくなったら止めます。

```mermaid
graph LR
    Page["PAGE_URL<br/>(配信する画面)"] -->|HTTPS| Chromium["Chromium<br/>(Xvfb の 1920x1080)"]
    Status["STATUS_URL<br/>(on_air と title)"] -->|15 秒ごと| Loop[送出の制御]
    Chromium -->|"画面 (x11grab)"| FFmpeg["ffmpeg (配信先ごと)<br/>H.264 (VAAPI) + AAC"]
    Chromium -->|"音声 (PipeWire の null sink)"| FFmpeg
    Loop -->|on_air の間だけ起動| FFmpeg
    Loop -->|送り始める前に配信枠を用意| YTAPI[YouTube Data API]
    FFmpeg -->|RTMPS| YouTube[YouTube Live]
    FFmpeg -->|RTMPS| Twitch[Twitch]
```

## 状態の URL

`STATUS_URL` は、GET に対して次の JSON を返します。

```json
{ "on_air": true, "title": "<配信のタイトル>" }
```

| キー     | 型      | 意味                                                                                                                                                |
| -------- | ------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `on_air` | boolean | `true` の間だけ配信する                                                                                                                             |
| `title`  | string  | YouTube の配信枠を作るときのタイトル。`<`・`>` を除き、先頭の 100 文字を使う。`on_air` が `false` のときは空でもよいが、`true` のときは空にできない |

応答の本文は、この形の JSON の文書 1 つだけにします。15 秒ごとに読み (1 回の期限は 5 秒)、`on_air` が `true` に変わったら送り始め、`false` に変わったら止めます。4 回続けて読めない (接続の失敗・4xx / 5xx・形の誤り) ときも止めます。それより短い失敗の間は、今の状態を続けます。状態を返す側が再起動しても、YouTube のアーカイブを分けないためです。

## 配信先ごとの動き

- **YouTube Live**: 送り始める前に、Data API で配信枠 (broadcast) を用意します。`YOUTUBE_STREAM_KEY` の stream に結びついた配信中の枠か、自動開始の待機中の枠があればそれを使い、無ければ作って結びつけます (作った枠を結びつけられなければ、次はその枠を結びつけ直します)。使う枠が自動終了でなければ、止めても枠は閉じないので、YouTube Studio で終えます。作る枠は、公開・子ども向けではない・自動開始・自動終了です。送り始めると配信が始まり、止めると約 1 分後に枠が閉じてアーカイブに残ります。YouTube がアーカイブを残すのは 12 時間未満の配信だけなので、`on_air` が続く時間は状態を返す側で 12 時間未満にします。
- **Twitch**: 送り始めると配信が始まり、止めると終わります。タイトルは変えません。

送出は配信先ごとの ffmpeg が行います。1 つの配信先との接続が切れても、ほかの配信先への送出は続け、その配信先だけを 10 秒後に送り直します。1 分続かずに失敗し続けるときは、送り直すまでの間隔を 60 秒まで延ばし、YouTube の API の 1 日の quota を使い切らないようにします。YouTube へ送り直すときに、自動終了で枠が閉じていれば新しい枠を作ります。

## 一部の配信先にだけ載せる音声

読み上げのように、一部の配信先にだけ載せたい音声は、ページから出力機器 `voice` に鳴らします。`VOICE_DESTINATIONS` の配信先には、ふだんの音声 (既定の出力機器に鳴らしたもの) に `voice` の音声を足して送り、ほかの配信先にはふだんの音声だけを送ります。

```js
const devices = await navigator.mediaDevices.enumerateDevices();
const voice = devices.find(({ kind, label }) => kind === "audiooutput" && label === "voice");
if (voice !== undefined) {
  const context = new AudioContext();
  await context.setSinkId(voice.deviceId);
  // context.destination に鳴らした音声が、VOICE_DESTINATIONS の配信先にだけ載る
}
```

- `VOICE_DESTINATIONS` を設定していないと、`voice` はありません。そのときに既定の出力機器へ鳴らすと、すべての配信先に載ります。
- `voice` は、`PAGE_URL` の origin のページから使えます。埋め込んだ別の origin のページには見えません。ブラウザの制約で、`PAGE_URL` は HTTPS (か localhost) にします。
- 2 つの音声は音量を変えずに足し、足して最大の振幅を超えるところだけ音量を下げます。`voice` の音量はページで決めます。

## 動かす

コンテナには Intel の GPU (VAAPI。`/dev/dri/renderD128`) を渡し、その device の group で動かします。root を持たず、root file system を読み取り専用にして `/tmp` だけを tmpfs にしても動きます。

```yaml
services:
  browser-streamer:
    build:
      context: https://github.com/msageha/browser-streamer.git#<commit SHA>
    image: browser-streamer:latest
    restart: unless-stopped
    init: true
    stop_grace_period: 30s
    shm_size: 512m
    environment:
      PAGE_URL: https://example.com/stream/
      STATUS_URL: https://example.com/api/broadcast
      YOUTUBE_STREAM_KEY: ${YOUTUBE_STREAM_KEY:-}
      YOUTUBE_CLIENT_ID: ${YOUTUBE_CLIENT_ID:-}
      YOUTUBE_CLIENT_SECRET: ${YOUTUBE_CLIENT_SECRET:-}
      YOUTUBE_REFRESH_TOKEN: ${YOUTUBE_REFRESH_TOKEN:-}
      TWITCH_STREAM_KEY: ${TWITCH_STREAM_KEY:-}
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "<renderD128 の group の ID>"
    read_only: true
    tmpfs:
      - /tmp
      - /tmp/.X11-unix:mode=1777
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
```

| 環境変数                                                                | 必須                                | 内容                                                                                                                                                                                                      |
| ----------------------------------------------------------------------- | ----------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `PAGE_URL`                                                              | 必須                                | 配信する画面の URL。応答するまで 30 秒ごとに確かめてから開く                                                                                                                                              |
| `PAGE_READY_SELECTOR`                                                   | 任意                                | 配信する画面を描き終えたときにだけ現れる要素の CSS selector。文書を開いて 30 秒たっても無ければ開き直す ([仕組みと制限](#仕組みと制限))。selector として読めなければ起動時に止まる                        |
| `STATUS_URL`                                                            | 必須                                | 状態の URL                                                                                                                                                                                                |
| `YOUTUBE_STREAM_KEY`                                                    | どちらかの stream key が必須        | YouTube Live の stream key。この key の stream が、配信枠を結びつける先になる。ほかの配信と共用しない                                                                                                     |
| `YOUTUBE_CLIENT_ID` / `YOUTUBE_CLIENT_SECRET` / `YOUTUBE_REFRESH_TOKEN` | `YOUTUBE_STREAM_KEY` を使うとき必須 | 配信枠を作る OAuth の client と refresh token。scope は `https://www.googleapis.com/auth/youtube`                                                                                                         |
| `TWITCH_STREAM_KEY`                                                     | どちらかの stream key が必須        | Twitch のプライマリストリームキー                                                                                                                                                                         |
| `VOICE_DESTINATIONS`                                                    | 任意                                | 出力機器 `voice` の音声も載せる配信先 ([一部の配信先にだけ載せる音声](#一部の配信先にだけ載せる音声))。`youtube`・`twitch` を `,` で区切り、空白は入れない。stream key の無い配信先を含むと起動時に止まる |

ログの stream key は `<YOUTUBE_STREAM_KEY>`・`<TWITCH_STREAM_KEY>` に伏せます。

### 映像と音声

| 項目 | 値                                                                                                                                |
| ---- | --------------------------------------------------------------------------------------------------------------------------------- |
| 映像 | 1920x1080・30fps・H.264 High・CBR 5.8 Mbps・keyframe は 2 秒ごと (YouTube の 1080p30 の下限 5 Mbps と、Twitch の上限 6 Mbps の間) |
| 音声 | AAC・128 kbps・48 kHz・stereo                                                                                                     |

## 仕組みと制限

- Chromium の音声は、PulseAudio ではなく PipeWire の null sink に出します。PulseAudio の null sink は、音を出す client がいない間は monitor が実時間より遅く進み、ffmpeg が音声に合わせて画面の取り込みを待たせて、映像が数 fps に落ちるためです。
- ffmpeg の TLS は既定で証明書を検証しないので、配信先ごとに検証させ、stream key を偽の相手に渡さないようにしています。配信先ごとに ffmpeg を分けるのは、1 つの ffmpeg で複数の配信先へ送ると、1 つの配信先の切断でほかの配信先への送出も止まるためです。ffmpeg の tee muxer を使わないのは、tee が開く出力にはこの検証の設定が渡らないためです。
- Chromium は sandbox を使いません (`--no-sandbox`)。sandbox は user namespace を作るので、Docker の既定の seccomp では起動できないためです。開くのは `PAGE_URL` とそれが埋め込むページだけです。
- Chromium・Xvfb・PipeWire が終わったときはコンテナが終わるので、restart policy で起動し直させます。配信先や状態の URL の不調では、コンテナを終わらせません。
- SIGTERM を受けると、ffmpeg に配信先との接続を閉じさせてから終わります。状態の URL の応答を待つ間 (最長 5 秒) は受けられないので、接続を閉じる時間も見込んで `stop_grace_period` を 30 秒にします。
- Chromium は、502 等の応答を受けたページを読み直しません。接続できずに Chromium の誤りのページになったときは自分で読み直しますが、失敗が続くと間隔を最長 30 分まで延ばします。そのため 15 秒ごとに、開いているページが読み込みに失敗していないかを確かめます。失敗とみなすのは、ページの応答の status が 400 以上のときと、接続できずに Chromium の誤りのページになったときです。`PAGE_READY_SELECTOR` を設定すると、文書を開いてから 30 秒たってもその要素が無いときも失敗とみなします (HTML は読めたが script を読めずに描けない等)。ページを調べられないことが 3 回続いたとき (renderer の crash・script の無限ループ等) も失敗とみなします。失敗していれば `PAGE_URL` が応答するのを待って開き直し、`ERROR: the page failed` で始まる行をログに書きます。ページが自分を読み直したときの失敗 (読み直しが配信する側のサーバーの再起動に当たった等) も、これで戻ります。
- それ以外では `PAGE_URL` を読み込み直しません。画面を変えたときは、コンテナを起動し直すか、ページが自分で読み直すようにします。

## 開発

ツール・git hook・CI の構成は [dope-corp/template](https://github.com/dope-corp/template) を元にし、CI の一部と Renovate の設定は [msageha/.github](https://github.com/msageha/.github) を版を固定して参照します。セットアップと検査は [dope-corp/template の README](https://github.com/dope-corp/template#readme) を参照してください。

```sh
mise trust
mise install
mise run check-image  # イメージを build し、中身と設定の不足の検出を確かめる (Docker が要る)
```

## ライセンス

Copyright (C) 2026 Mizuki Sango (msageha)

[AGPL-3.0-only](LICENSE) で公開しています。配布するときは、著作権表示を残し、受け取る人にソースコードを同じライセンスで提供する必要があります。改変版をネットワーク越しに使わせるときも、使う人にソースコードを同じように提供する必要があります。

## タスク

`mise run <task>` で実行します。一覧は `mise.toml` の `[tasks]` から hook が生成します。

<!-- dprint-ignore-start -->
<!-- mise-tasks -->
## `build-image`

- **Usage:** `build-image`

Docker イメージ browser-streamer:latest を build する

## `check-image`

- Depends: build-image

- **Usage:** `check-image`

Docker イメージを build し、配信に使うコマンドと H.264 の VAAPI encoder があるかと、送出のスクリプトが設定の不足で止まり、状態の URL が on_air の間に送出を始め、SIGTERM で終わるかを確かめる (CI の image job と同じ)。GPU と配信先は使わず、送出の ffmpeg は GPU が無いので失敗する

## `docs`

- **Usage:** `docs`

README.md のタスク一覧を mise.toml から生成し直す

## `pre-commit`

- **Usage:** `pre-commit`

全ファイルに pre-commit の hook を実行する (CI の prek job と同じ検査)
<!-- /mise-tasks -->
<!-- dprint-ignore-end -->
