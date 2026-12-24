#!/usr/bin/env bash
# PAGE_URL を仮想ディスプレイ (Xvfb) の Chromium で開き、STATUS_URL が on_air を返す間だけ、その画面と Chromium が鳴らす音声を
# H.264 (Intel GPU の VAAPI) と AAC に encode して、stream key を設定した YouTube Live・Twitch へ RTMPS で送る。
# YouTube へは、送り始める前に自動開始・自動終了の配信枠を用意するので、送出を止めると約 1 分後に枠が閉じてアーカイブに残る。
# 送出は配信先ごとの ffmpeg が担い、切れたら (相手の ingest の切断・回線の不調)、Chromium とほかの配信先への送出は
# そのままに、その配信先への送出だけをやり直す。開いたページが読み込みに失敗していれば、PAGE_URL が応答するのを待って
# 開き直す。外部の不調ではコンテナを終わらせない。
# Chromium・Xvfb・PipeWire (pipewire・wireplumber・pipewire-pulse) が終わったときは、コンテナごと終えて restart policy に
# 起動し直させる
set -euo pipefail
shopt -s inherit_errexit

: "${PAGE_URL:?PAGE_URL must be set}"
: "${STATUS_URL:?STATUS_URL must be set}"

# 配信先の名前 (ログに使う) から RTMPS の URL
declare -A ingests=()
if [[ -n "${YOUTUBE_STREAM_KEY:-}" ]]; then
  : "${YOUTUBE_CLIENT_ID:?YOUTUBE_CLIENT_ID must be set with YOUTUBE_STREAM_KEY}"
  : "${YOUTUBE_CLIENT_SECRET:?YOUTUBE_CLIENT_SECRET must be set with YOUTUBE_STREAM_KEY}"
  : "${YOUTUBE_REFRESH_TOKEN:?YOUTUBE_REFRESH_TOKEN must be set with YOUTUBE_STREAM_KEY}"
  ingests[youtube]="rtmps://a.rtmps.youtube.com/live2/$YOUTUBE_STREAM_KEY"
fi
if [[ -n "${TWITCH_STREAM_KEY:-}" ]]; then
  ingests[twitch]="rtmps://ingest.global-contribute.live-video.net/app/$TWITCH_STREAM_KEY"
fi
if ((${#ingests[@]} == 0)); then
  echo "ERROR: set YOUTUBE_STREAM_KEY or TWITCH_STREAM_KEY" >&2
  exit 1
fi

# ページが出力機器 voice に鳴らす音声も送る配信先の名前
declare -A voice_destinations=()
IFS=, read -ra voice_names <<<"${VOICE_DESTINATIONS:-}"
for name in "${voice_names[@]}"; do
  if [[ -z $name || -z ${ingests[$name]:-} ]]; then
    echo "ERROR: VOICE_DESTINATIONS has \"$name\", which is not a destination with a stream key" >&2
    exit 1
  fi
  voice_destinations[$name]=1
done

# STATUS_URL を見る間隔の秒数と、続けて読めなかったら送出を止める回数。on_air を確かめられないまま送り続けないよう止めるが、
# 状態を返す側の再起動の間に止めて YouTube のアーカイブを分けないよう、1 分ほどは送り続ける
readonly status_interval=15 status_failure_limit=4

# ffmpeg は接続に失敗すると URL (stream key を含む) をログに書くので、ログに出る前に伏せる
redact() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -n "${YOUTUBE_STREAM_KEY:-}" ]]; then
      line=${line//"$YOUTUBE_STREAM_KEY"/<YOUTUBE_STREAM_KEY>}
    fi
    if [[ -n "${TWITCH_STREAM_KEY:-}" ]]; then
      line=${line//"$TWITCH_STREAM_KEY"/<TWITCH_STREAM_KEY>}
    fi
    printf '%s\n' "$line"
  done
}

# YouTube の OAuth の access token を出す。断られたら理由 (invalid_grant 等) を書く。
# secret はプロセスの一覧から読めないよう、引数ではなく環境変数から jq で form に組み、curl に stdin で渡す
youtube_token() {
  local response
  response=$(jq -nr '"client_id=\(env.YOUTUBE_CLIENT_ID | @uri)&client_secret=\(env.YOUTUBE_CLIENT_SECRET | @uri)&refresh_token=\(env.YOUTUBE_REFRESH_TOKEN | @uri)&grant_type=refresh_token"' |
    curl -sS --max-time 20 --data @- https://oauth2.googleapis.com/token) || return 1
  if ! jq -er .access_token <<<"$response" 2>/dev/null; then
    echo "ERROR: could not get a YouTube access token: $(jq -r '.error // "no reason"' <<<"$response" 2>/dev/null)" >&2
    return 1
  fi
}

# YouTube Data API を呼び、応答の JSON を出す。失敗したら、何をしようとして API がどの理由で断ったかを書く (HTTP の失敗の
# status は curl が書く)。access token は引数に置くとプロセスの一覧から読めるので、curl の設定として stdin から渡す。
# $1 は access token、$2 は method、$3 は https://www.googleapis.com/youtube/v3/ からの path と query、$4 は JSON の body
youtube_api() {
  local token=$1 method=$2 path=$3 body=${4:-} response
  if ! response=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
    curl -sS --fail-with-body --max-time 20 --config - -X "$method" -H 'Content-Type: application/json' \
      ${body:+--data "$body"} "https://www.googleapis.com/youtube/v3/$path"); then
    echo "ERROR: YouTube API $method ${path%%\?*} failed: $(jq -r '.error.errors[0].reason // .error.message // "no reason"' <<<"$response" 2>/dev/null)" >&2
    return 1
  fi
  printf '%s\n' "$response"
}

# YouTube Data API の一覧を全ページ読み、items をつないだ {"items": [...]} を出す。$2 は youtube_api の path と同じで、query を含む
youtube_list() {
  local token=$1 path=$2 page_token='' pages='' response
  while
    response=$(youtube_api "$token" GET "$path${page_token:+&pageToken=$page_token}") || return 1
    pages+=$response$'\n'
    page_token=$(jq -r '.nextPageToken // empty' <<<"$response") || return 1
    [[ -n $page_token ]]
  do :; done
  jq -cs 'if all(.[]; (.items | type) == "array") then {items: map(.items) | add} else error("unexpected list response") end' <<<"$pages"
}

# YOUTUBE_STREAM_KEY の stream に、配信を始められる枠 (配信中か、自動開始の待機中) が結びついていなければ用意する。
# 前に作って結びつけられなかった枠 (作成の応答を失った枠を含む) は、どの stream にも結びついていない待機中の枠のうち、
# この関数が作る枠と題名・公開範囲・自動開始・自動終了が同じで、開始予定が 24 時間前から 2 分後までのもの (複数あれば最も
# 新しいもの) として見つけ、作り直さずに結びつける。人が先の日時に予約した枠と、開始予定の無い枠 (API は 1970 年として返す)
# は使わない。
# 枠は自動開始・自動終了にするので、送り始めると配信が始まり、送出が止まって約 1 分たつと閉じてアーカイブに残る。
# 自動開始は stream に映像が届いていない間しか設定できないので、送り始める前に呼ぶ。
# 呼び出し元は失敗を wait の status で受けるが、関数の中は set -e に頼らず、各段階の失敗を明示して返す
prepare_youtube_broadcast() {
  local title=$1 token streams stream_id active upcoming since soon broadcast_id start body
  token=$(youtube_token) || return 1
  streams=$(youtube_list "$token" 'liveStreams?part=id,cdn&mine=true&maxResults=50') || return 1
  stream_id=$(jq -er --arg key "$YOUTUBE_STREAM_KEY" '[.items[] | select(.cdn.ingestionInfo.streamName == $key) | .id][0] // error("no stream has YOUTUBE_STREAM_KEY")' <<<"$streams") || return 1
  # 一覧の条件の broadcastStatus は mine と同時に指定できず、自分の枠だけを返す
  active=$(youtube_list "$token" 'liveBroadcasts?part=id,contentDetails&broadcastStatus=active&broadcastType=event&maxResults=50') || return 1
  upcoming=$(youtube_list "$token" 'liveBroadcasts?part=id,snippet,status,contentDetails&broadcastStatus=upcoming&broadcastType=event&maxResults=50') || return 1
  # 開始予定は秒まで (小数秒の有無に左右されないよう先頭の 19 文字) を文字列で比べる
  since=$(date -u -d '-24 hours' +%Y-%m-%dT%H:%M:%S) || return 1
  soon=$(date -u -d '+2 minutes' +%Y-%m-%dT%H:%M:%S) || return 1
  # 結びついた使える枠があれば "bound"、結びつける枠があればその ID、どちらも無ければ "new" を出す。応答の形が違えば失敗する
  # 一覧は 1 つの引数の上限 (128 KiB) を超えうるので、引数ではなく stdin で渡す
  broadcast_id=$(printf '%s\n%s\n' "$active" "$upcoming" | jq -sr --arg stream "$stream_id" --arg title "$title" --arg since "$since" --arg soon "$soon" '
    .[0] as $active | .[1] as $upcoming |
    def broadcasts: if all(.items[]; (.id | type) == "string" and .id != "") then .items[] else error("unexpected broadcast list") end;
    if any($active | broadcasts; .contentDetails.boundStreamId == $stream)
      or any($upcoming | broadcasts; .contentDetails.boundStreamId == $stream and .contentDetails.enableAutoStart == true) then "bound"
    else [$upcoming | broadcasts | select(.contentDetails.boundStreamId == null and .snippet.title == $title
        and .status.privacyStatus == "public" and .contentDetails.enableAutoStart == true and .contentDetails.enableAutoStop == true
        and (.snippet.scheduledStartTime | type) == "string" and .snippet.scheduledStartTime[:19] >= $since
        and .snippet.scheduledStartTime[:19] <= $soon)]
      | max_by(.snippet.scheduledStartTime) // {id: "new"} | .id
    end') || return 1
  case $broadcast_id in
    bound) return 0 ;;
    new)
      # 開始予定の時刻は API に届いた時点で未来でないと断られる。自動開始なので、実際の開始は送り始めた時になる
      start=$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ) || return 1
      body=$(jq -nc --arg title "$title" --arg start "$start" '{
        snippet: {title: $title, scheduledStartTime: $start},
        status: {privacyStatus: "public", selfDeclaredMadeForKids: false},
        contentDetails: {enableAutoStart: true, enableAutoStop: true, monitorStream: {enableMonitorStream: false}}
      }') || return 1
      broadcast_id=$(youtube_api "$token" POST 'liveBroadcasts?part=id,snippet,status,contentDetails' "$body" | jq -er .id) || return 1
      echo "created YouTube broadcast $broadcast_id: $title" >&2
      ;;
  esac
  youtube_api "$token" POST "liveBroadcasts/bind?id=$broadcast_id&part=id&streamId=$stream_id" >/dev/null || return 1
}

# 背面で起動した子をすべて止め、終わるまで待つ。子を起動してから $! を記録するまでの間に signal が届いても止められるよう、
# 記録した PID ではなく jobs から取る。
# ShellCheck 0.12.0 は、trap からだけ呼ぶ関数 (stop_jobs・cleanup) を呼ばれないものと誤って判定する
# shellcheck disable=SC2329
stop_jobs() {
  local pids
  mapfile -t pids <<<"$(jobs -p)"
  kill "${pids[@]}" 2>/dev/null || true
  wait || true
}
display_file=
# shellcheck disable=SC2329
cleanup() {
  stop_jobs
  rm -f "$display_file"
}
trap cleanup EXIT
# bash は前面のコマンドが終わるまで trap を実行しないので、子は背面で起動して wait で待つ。
# ffmpeg は SIGTERM を受けると送出を閉じてから終わるので、配信先には配信の終わりとして伝わる
trap 'echo "received a signal; stopping" >&2; exit 143' TERM INT

# -displayfd: 起動して接続を受けられるようになったら、ディスプレイの番号を書く
display_file=$(mktemp)
Xvfb -displayfd 3 -screen 0 1920x1080x24 -nolisten tcp 3>"$display_file" &
xvfb_pid=$!
until [[ -s "$display_file" ]]; do
  kill -0 "$xvfb_pid"
  sleep 0.1
done
DISPLAY=":$(<"$display_file")"
export DISPLAY

# Chromium の音声の出力先 (null sink)。ffmpeg はその monitor を録る。PulseAudio の null sink は、音を出す client が
# 無い間は monitor が実時間より遅く進み、ffmpeg は音声に合わせて映像の取り込みを待たせて数 fps に落ちるので、
# 時計で graph を動かす PipeWire を使う。Chromium と ffmpeg は PipeWire の PulseAudio 互換の server につなぐ
export XDG_RUNTIME_DIR="$HOME/runtime"
# restart policy で同じコンテナを起動し直すと、tmpfs でなければ前の起動のディレクトリが残る
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
pipewire &
pipewire_pid=$!
wireplumber &
wireplumber_pid=$!
pipewire-pulse &
pipewire_pulse_pid=$!
base_pids=("$xvfb_pid" "$pipewire_pid" "$wireplumber_pid" "$pipewire_pulse_pid")
# Xvfb・PipeWire・Chromium のどれかが終わっていたらコンテナごと終える。kill -0 は、複数の PID を渡すと 1 つでも生きていれば
# 成功するので、1 つずつ確かめる
require_running() {
  local pid
  for pid in "${base_pids[@]}"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "ERROR: Chromium, Xvfb or PipeWire exited" >&2
      exit 1
    fi
  done
}
until pactl info >/dev/null 2>&1; do
  require_running
  sleep 0.1
done
pactl load-module module-null-sink sink_name=live >/dev/null
if ((${#voice_destinations[@]} > 0)); then
  # ページは出力機器を description の名前で見分ける
  pactl load-module module-null-sink sink_name=voice sink_properties=device.description=voice >/dev/null
  # live と voice を足した音声。ffmpeg に 2 つを録らせて足すと、録り始めた時刻と、送出が詰まったときの欠け方の差だけ
  # ずれるので、PipeWire の中で足す
  pactl load-module module-null-sink sink_name=live-voice >/dev/null
  # sink の port は、sink を作った後に wireplumber が作るので、できるまで待つ
  link_deadline=$((SECONDS + 10))
  for source in live voice; do
    for channel in FL FR; do
      until pw-link "$source:monitor_$channel" "live-voice:playback_$channel"; do
        if ((SECONDS >= link_deadline)); then
          echo "ERROR: could not link the audio output $source to live-voice" >&2
          exit 1
        fi
        sleep 0.1
      done
    done
  done
fi
pactl set-default-sink live

# 起動してすぐに誤りのページ (502 等) を映さないよう、PAGE_URL が応答するまで開かない。
# 応答が途中で止まっても待ち続けないよう、1 回の確認に期限を付ける
until curl -fsS --max-time 10 -o /dev/null "$PAGE_URL"; do
  require_running
  echo "ERROR: $PAGE_URL is not available; retrying in 30 seconds" >&2
  sleep 30 &
  wait $!
done

# 開いたページを調べて開き直すために、Chromium の DevTools Protocol を、TCP の port を開かずに pipe で使う (Chromium は
# fd 3 から読み、fd 4 へ書く。メッセージは NUL で区切った JSON)。
# FIFO は読み書きの両方で開き、相手が開くのを待たずに開けるようにする。開いた後は名前が要らないので消す
cdp_dir=$(mktemp -d)
mkfifo "$cdp_dir/to-chromium" "$cdp_dir/from-chromium"
exec {cdp_in}<>"$cdp_dir/to-chromium" {cdp_out}<>"$cdp_dir/from-chromium"
rm "$cdp_dir/to-chromium" "$cdp_dir/from-chromium"
rmdir "$cdp_dir"

# DevTools Protocol の要求を送り、その id を出す。$1 は method、$2 は params の JSON、$3 は session ID (省略可)。
# Chromium は id が 32 bit の整数に収まらない要求に応答しないので、id は 30 bit の乱数にする
cdp_send() {
  local method=$1 params=${2:-'{}'} session=${3:-} id=$((RANDOM << 15 | RANDOM))
  jq -nj --argjson id "$id" --arg method "$method" --argjson params "$params" --arg session "$session" \
    '{id: $id, method: $method, params: $params} + if $session == "" then {} else {sessionId: $session} end' >&"$cdp_in" || return 1
  printf '\0' >&"$cdp_in"
  echo "$id"
}

# DevTools Protocol の method を呼び、応答の result を出す。引数は cdp_send と同じ。
# 応答までに届いたほかのメッセージ (event・期限を過ぎた前の応答) は読み捨て、応答を 10 秒待って諦める。
# 応答は 1 つの pipe から読むので、同時に呼ぶのは 1 つのプロセスだけにする (ほかの呼び出しの応答を読み捨てるため)
cdp() {
  local method=$1 id deadline=$((SECONDS + 10)) message
  id=$(cdp_send "$@") || return 1
  while ((SECONDS < deadline)) && read -r -d '' -t "$((deadline - SECONDS))" -u "$cdp_out" message; do
    if jq -e --argjson id "$id" '.id == $id' <<<"$message" >/dev/null 2>&1; then
      jq -ec '.result // error("DevTools \(.error.message)")' <<<"$message" || return 1
      return 0
    fi
  done
  echo "ERROR: DevTools $method did not respond" >&2
  return 1
}

# 開いているページが読み込みに失敗したかを調べる関数の式。引数は PAGE_READY_SELECTOR (無ければ空文字列) で、失敗していれば
# 理由を、していなければ空文字列を返す。文書を開いてから 30 秒は、読み込みの途中として PAGE_READY_SELECTOR の要素を待つ
readonly page_check='((readySelector) => {
  if (location.protocol === "chrome-error:") {
    return "the browser shows its error page";
  }
  const navigation = performance.getEntriesByType("navigation")[0];
  if (navigation !== undefined && navigation.responseStatus >= 400) {
    return location.href + " returned " + navigation.responseStatus;
  }
  if (readySelector !== "" && document.querySelector(readySelector) === null && performance.now() > 30000) {
    return "no element matches PAGE_READY_SELECTOR";
  }
  return "";
})'

# PAGE_URL を開き直す。失敗の応答がキャッシュされていると、開き直してもそれを映すので、先にキャッシュを消す。
# PAGE_URL が fragment を含み、開いているページと fragment の前まで同じだと、navigate は文書を読み直さない
# (応答に loaderId が無い) ので、読み直させる
reopen_page() {
  local result
  cdp Network.clearBrowserCache '{}' "$page_session" >/dev/null || return 1
  result=$(cdp Page.navigate "$(jq -nc --arg url "$PAGE_URL" '{url: $url}')" "$page_session") || return 1
  if ! jq -e .loaderId <<<"$result" >/dev/null; then
    cdp Page.reload '{}' "$page_session" >/dev/null || return 1
  fi
}

# page_check_interval 秒ごとに、開いているページが読み込みに失敗していれば、PAGE_URL が応答するときに開き直す (応答しない
# 間に開いても失敗するため)。ページは読み込み直している途中にも調べられないことがあるので、調べられないのが
# page_inspect_failure_limit 回続いたときだけ、ページが応答しない (renderer の crash・script の無限ループ等) とみなして
# 開き直す。状態の URL の確認を待たせないよう、背面で動かす
readonly page_check_interval=15 page_inspect_failure_limit=3
watch_page() {
  local check reason failures=0
  check=$(jq -nc --arg check "$page_check" --arg selector "${PAGE_READY_SELECTOR:-}" \
    '{expression: "\($check)(\($selector | tojson))", returnByValue: true}')
  while true; do
    sleep "$page_check_interval"
    if reason=$(cdp Runtime.evaluate "$check" "$page_session" |
      jq -er 'if .exceptionDetails then error(.exceptionDetails.exception.description // .exceptionDetails.text) else .result.value end'); then
      failures=0
    else
      failures=$((failures + 1))
      echo "ERROR: could not inspect the page ($failures in a row)" >&2
      ((failures >= page_inspect_failure_limit)) || continue
      reason="the page did not respond"
    fi
    [[ -n $reason ]] || continue
    if curl -fsS --max-time 10 -o /dev/null "$PAGE_URL"; then
      echo "ERROR: the page failed ($reason); reopening $PAGE_URL" >&2
      # 応答しない renderer は、同じ site への navigate を受けても新しい文書を開けないので、先に終わらせる。
      # renderer が終わると Page.crash への応答は返らないので、待たない
      if ((failures >= page_inspect_failure_limit)); then
        cdp_send Page.crash '{}' "$page_session" >/dev/null || echo "ERROR: could not stop the renderer of the page" >&2
      fi
      reopen_page || echo "ERROR: could not reopen $PAGE_URL" >&2
      failures=0
    else
      echo "ERROR: the page failed ($reason) and $PAGE_URL is not available; checking again in $page_check_interval seconds" >&2
    fi
  done
}

# --no-sandbox: Chromium の sandbox は user namespace を作るので、Docker の既定の seccomp では起動できない。
# 開くのは PAGE_URL とそれが埋め込むページだけで、コンテナは root を持たない。
# --autoplay-policy: 埋め込んだ映像を、音を出したまま操作なしで再生させる。
# --log-level=3: D-Bus が無いことの ERROR を起動のたびに数十行書くので、FATAL だけにする
# 開くページが読めるわけではないが、Chromium が使わない secret は渡さない
env -u YOUTUBE_STREAM_KEY -u YOUTUBE_CLIENT_ID -u YOUTUBE_CLIENT_SECRET -u YOUTUBE_REFRESH_TOKEN -u TWITCH_STREAM_KEY \
  chromium \
  --remote-debugging-pipe \
  --no-sandbox \
  --kiosk \
  --no-first-run \
  --no-default-browser-check \
  --password-store=basic \
  --user-data-dir="$HOME/chromium" \
  --autoplay-policy=no-user-gesture-required \
  --window-position=0,0 \
  --window-size=1920,1080 \
  --log-level=3 \
  about:blank 3<&"$cdp_in" 4>&"$cdp_out" &
base_pids+=("$!")
# 調べて開き直すのは、起動時に開いたタブ。Chromium は起動を終えるまで DevTools Protocol に応答しない
until page_target=$(cdp Target.getTargets | jq -er 'first(.targetInfos[] | select(.type == "page")).targetId'); do
  require_running
  sleep 1
done
page_session=$(cdp Target.attachToTarget "$(jq -nc --arg target "$page_target" '{targetId: $target, flatten: true}')" | jq -er .sessionId)
# CSS selector として読めない PAGE_READY_SELECTOR は、開き直しても直らない設定の誤りなので、起動時に止める。
# PAGE_URL のページは応答しないこともあるので、何も読み込まない about:blank で調べてから PAGE_URL を開く
if [[ -n ${PAGE_READY_SELECTOR:-} ]]; then
  selector_check=$(cdp Runtime.evaluate "$(jq -nc --arg selector "$PAGE_READY_SELECTOR" \
    '{expression: "document.createDocumentFragment().querySelector(\($selector | tojson))"}')" "$page_session")
  if jq -e .exceptionDetails <<<"$selector_check" >/dev/null; then
    echo "ERROR: PAGE_READY_SELECTOR is not a valid CSS selector: $PAGE_READY_SELECTOR" >&2
    exit 1
  fi
fi
# Chromium は、マイクの許可を持つページにだけ、既定でない出力機器を見せて音声を鳴らさせる
if ((${#voice_destinations[@]} > 0)); then
  cdp Browser.setPermission "$(jq -nc --arg url "$PAGE_URL" '{permission: {name: "microphone"}, setting: "granted", origin: $url}')" >/dev/null
fi
# navigate の応答を待てなくても Chromium は開き続け、開けなければ誤りのページになるので、その後は watch_page に任せる
cdp Page.navigate "$(jq -nc --arg url "$PAGE_URL" '{url: $url}')" "$page_session" >/dev/null || echo "ERROR: could not open $PAGE_URL" >&2
watch_page &

# 映像は YouTube の 1080p30 の下限 (5 Mbps) を超え、音声と合わせて Twitch の上限 (6 Mbps) に収まる CBR にする。
# keyframe は両方が推奨する 2 秒ごと。x11grab の RGB を GPU で BT.709 の YUV に変換し、その色の情報を付ける。
# ffmpeg の TLS は既定で証明書を検証しないので、stream key を偽の相手に渡さないよう、出力ごとに検証させる。
# 配信先が接続を閉じずに受け取りを止めると、ffmpeg は書き込みで止まったまま終わらないので、10 秒進まなければ終わらせて
# 送出をやり直させる (-rw_timeout。送信のバッファが埋まるまでは書き込めるので、終わるのは止まってから数十秒後)。
# 書き込みが止まっている間は取り込んだ画面が encode されずに溜まり、1 枚が約 8 MB なので、溜める数を 32 枚 (約 1 秒) に
# 抑え、コンテナのメモリの上限を超えないようにする
ffmpeg_input_args=(
  -hide_banner -nostats -loglevel warning
  -thread_queue_size 32 -f x11grab -draw_mouse 0 -framerate 30 -video_size 1920x1080 -i "$DISPLAY"
)
ffmpeg_audio_args=(-thread_queue_size 512 -f pulse -i live.monitor)
# 足した音声は最大の振幅を超えうるので、超えた分を切り落とさない浮動小数点で録り、alimiter で歪まないように抑える
ffmpeg_voice_audio_args=(-thread_queue_size 512 -c:a pcm_f32le -f pulse -i live-voice.monitor -af alimiter=level=0)
ffmpeg_output_args=(
  -vaapi_device /dev/dri/renderD128
  -vf "hwupload,scale_vaapi=format=nv12:out_color_matrix=bt709:out_color_primaries=bt709:out_color_transfer=bt709:out_range=tv"
  -c:v h264_vaapi -profile:v high -rc_mode CBR -b:v 5800k -maxrate 5800k -bufsize 11600k -g 60 -bf 0
  -c:a aac -b:a 128k -ar 48000
  -tls_verify 1 -ca_file /etc/ssl/certs/ca-certificates.crt
  -rw_timeout 10000000
  -f flv
)

# 1 つの配信先へ送り続け、ffmpeg が終わったら起動し直す。1 つの ffmpeg で複数の配信先へ送ると、1 つの
# 配信先の切断でほかの配信先への送出も止まるので、配信先ごとに別のプロセスにする。tee muxer を使わないのは、tee が
# 開く出力には上の TLS の option が渡らないため (ffmpeg 7.1)。
# YouTube へは送るたびに配信枠を確かめる。送り直しまでに自動終了で枠が閉じていれば、新しい枠で配信を続ける。
# 送り直すまでの待ちは、送出が 1 分以上続いた後は 10 秒にし、それより早く失敗するたびに 60 秒まで倍にする。失敗し続けるとき
# (GPU や stream key の誤り等) に YouTube の API を 10 秒ごとに呼び、1 日の quota (既定 10,000 units) を使い切らないため。
# SIGTERM を受けたら ffmpeg に送り、配信先との接続を閉じさせてから終わる
stream_to() {
  local name=$1 url=$2 title=$3 status started retry_delay=10 audio_args=("${ffmpeg_audio_args[@]}")
  if [[ -n ${voice_destinations[$name]:-} ]]; then
    audio_args=("${ffmpeg_voice_audio_args[@]}")
  fi
  trap 'stop_jobs; exit 143' TERM
  while true; do
    status=0
    if [[ $name == youtube ]]; then
      # API を何度か呼ぶので、止める指示をすぐ受けられるよう背面で動かして待つ
      prepare_youtube_broadcast "$title" &
      wait $! || status=$?
    fi
    if ((status != 0)); then
      echo "ERROR: could not prepare a YouTube broadcast; retrying in $retry_delay seconds" >&2
    else
      started=$SECONDS
      ffmpeg "${ffmpeg_input_args[@]}" "${audio_args[@]}" "${ffmpeg_output_args[@]}" "$url" 2> >(redact >&2) &
      wait $! || status=$?
      if ((SECONDS - started >= 60)); then
        retry_delay=10
      fi
      echo "ERROR: ffmpeg for $name exited with status $status; restarting the stream to $name in $retry_delay seconds" >&2
    fi
    sleep "$retry_delay" &
    wait $!
    retry_delay=$((retry_delay * 2 > 60 ? 60 : retry_delay * 2))
  done
}

stream_pids=()
start_streams() {
  local title=$1 name
  for name in "${!ingests[@]}"; do
    stream_to "$name" "${ingests[$name]}" "$title" &
    stream_pids+=("$!")
  done
  echo "started streaming: $title" >&2
}
stop_streams() {
  kill "${stream_pids[@]}" 2>/dev/null || true
  wait "${stream_pids[@]}" 2>/dev/null || true
  stream_pids=()
  echo "stopped streaming" >&2
}

# STATUS_URL は {"on_air": <bool>, "title": <配信のタイトル>} を 1 つだけ返す。YouTube の題名は 1〜100 文字で < と > を使えない
# ので、ここで合わせ、on_air なのに題名が空なら形の誤りとみなす。制御文字 (区切りに使うタブ・read が行を切る改行・bash が
# 持てない NUL を含む) は空白にし、前後の空白 (全角・NBSP を含む) を除いてから、空かどうかを見る。
# 続けて読めなければ (形の誤りを含む)、on_air でないとみなす。応答を待つ間は SIGTERM を受けても止まれないので、期限を短くする
failures=0
while true; do
  require_running
  if status=$(curl -fsS --max-time 5 "$STATUS_URL") &&
    status=$(jq --slurp --exit-status --raw-output 'if length == 1 and (.[0].on_air | type) == "boolean" and (.[0].title | type) == "string"
      then .[0] | .title |= (gsub("[<>]"; "") | gsub("[\u0000-\u001f\u007f-\u009f]"; " ") | sub("^[ \u00a0\u3000]+"; "") | sub("[ \u00a0\u3000]+$"; "") | .[:100])
      | if .on_air and .title == "" then error("title is empty") else "\(.on_air)\t\(.title)" end
      else error("the status must be one object with a boolean on_air and a string title") end' <<<"$status") &&
    IFS=$'\t' read -r on_air title <<<"$status"; then
    failures=0
  else
    failures=$((failures + 1))
    echo "ERROR: could not read the status from $STATUS_URL ($failures in a row)" >&2
    if ((failures < status_failure_limit)); then
      on_air=$([[ ${#stream_pids[@]} -gt 0 ]] && echo true || echo false)
    else
      on_air=false
    fi
  fi
  if [[ $on_air == true ]] && ((${#stream_pids[@]} == 0)); then
    start_streams "$title"
  elif [[ $on_air == false ]] && ((${#stream_pids[@]} > 0)); then
    stop_streams
  fi
  sleep "$status_interval" &
  wait $!
done
