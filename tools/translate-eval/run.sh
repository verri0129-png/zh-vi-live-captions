#!/bin/bash
# 對一個模型跑完整組測試句，記錄延遲與 token 用量。
#
# 用法：./run.sh <workdir> <model> [extra-json] [id ...]
#   workdir     prep.py 產生的目錄（含 meta.json / bodies / sys）
#   extra-json  額外塞進 body 的 JSON，例如 Qwen3 要關思考：
#               '{"chat_template_kwargs":{"enable_thinking":false}}'
#   id          只跑這幾句（省略=全部）
#
# 產出：<workdir>/out/<model>/<id>.{time,sse,txt,usage}
#   .time   "首包秒數 總秒數"（curl 的 time_starttransfer / time_total）
#   .txt    串流內容接起來的譯文
#   .usage  prompt/completion tokens 與 estimated_cost
set -u
WORK=${1:?用法: ./run.sh <workdir> <model> [extra-json] [id ...]}
MODEL=${2:?缺 model}
if [ $# -ge 3 ] && [ -n "${3:-}" ]; then EXTRA=$3; else EXTRA='{}'; fi
[ $# -ge 3 ] && shift 3 || shift 2

KEY=$(awk -F= '/^DEEPINFRA_API_KEY/{print $2}' "${DEEPINFRA_ENV:-$HOME/.config/zh-vi-captions/deepinfra.env}")
URL=${DEEPINFRA_URL:-https://api.deepinfra.com/v1/openai/chat/completions}
THROTTLE_S=${THROTTLE_S:-0.4}
DIR="$WORK/out/$(echo "$MODEL" | tr '/' '_')"
mkdir -p "$DIR"
printf %s "$MODEL" > "$DIR/model.name"   # 資料夾名的 / 被換成 _，真名記在這裡給 summary.py 用

ids=("$@")
if [ ${#ids[@]} -eq 0 ]; then
  while IFS= read -r x; do ids+=("$x"); done < <(jq -r '.[].id' "$WORK/meta.json")
fi

for id in "${ids[@]}"; do
  [ -s "$DIR/$id.time" ] && continue
  jq -n --arg m "$MODEL" --rawfile s "$WORK/sys/$id.txt" --rawfile u "$WORK/bodies/$id.txt" \
     --argjson x "$EXTRA" \
     '{model:$m,temperature:0.1,max_tokens:([96,(($u|length)*6)]|max),stream:true,
       stream_options:{include_usage:true},
       messages:[{role:"system",content:$s},{role:"user",content:$u}]} + $x' > "$DIR/$id.body.json"
  for attempt in 1 2 3; do
    curl -sN -o "$DIR/$id.sse" -w '%{time_starttransfer} %{time_total}\n' \
      -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
      ${EXTRA_HEADER:+-H "$EXTRA_HEADER"} \
      -d @"$DIR/$id.body.json" "$URL" > "$DIR/$id.time"
    if grep -qiE 'rate.?limit|too many requests|"code": ?429' "$DIR/$id.sse" 2>/dev/null; then
      rm -f "$DIR/$id.time"
      echo "  [$MODEL/$id] 撞到 429/rate limit → sleep 25s（第 $attempt 次）" >&2
      sleep 25
      continue
    fi
    break
  done
  [ -s "$DIR/$id.time" ] || continue
  sed -n 's/^data: //p' "$DIR/$id.sse" | grep -v '^\[DONE\]' \
    | jq -rs '[.[] | .choices[]?.delta.content // empty] | join("")' > "$DIR/$id.txt"
  grep '"usage":' "$DIR/$id.sse" | tail -1 | sed 's/^data: //' \
    | jq -c '{pt:.usage.prompt_tokens,ct:.usage.completion_tokens,cost:.usage.estimated_cost}' \
    > "$DIR/$id.usage" 2>/dev/null
  sleep "$THROTTLE_S"
done
echo "done $MODEL -> ${DIR}（$(find "$DIR" -name '*.time' | wc -l | tr -d ' ') 句）"
