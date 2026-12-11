#!/bin/bash
# 使い方: fake-app-server.sh <fixture> [mode]
# replay (既定): 要求 1 行ごとに、fixture を「次の応答行（{"id":..,"result"..}）まで」流す。fixture を使い切ったら終了。
# reverse: 要求を 2 件読み、id を逆順で返す。その後終了。
# exit: 要求を 1 件読んだら、何も返さず stderr に書いて終了 3。
# unknown: 要求を 1 件読み、知らない method の知らせ → 応答の順で返して終了。
# job: Job の試験用。受けた行を全部 $FAKE_RECORD へ書く（あれば）。fixture を順に流し、
#   応答の行は要求（id と method のある行）を 1 件受けてから、その要求の id に付け替えて出す。
#   サーバーからの頼み（{"method":..,"id":..}）は出した後、返事（method の無い行）を受けるまで止まる。
#   {"_sent"..} の行（録画の控え）は飛ばす。{"_exit"..} の行で終了 3（途中で落ちる codex）。fixture を使い切ったら、標準入力の終わりまで読み続け、
#   要求には {"thread":{"id":"t-fake"},"turn":{"id":"u-fake","status":"inProgress"}} を返す。
fixture="$1"; mode="${2:-replay}"
getmethod() { sed -E 's/.*"method":"([^"]*)".*/\1/' <<<"$1"; }
getid() { sed -E 's/^\{"id":([0-9]+).*/\1/' <<<"$1"; }
case "$mode" in
reverse)
  read -r a; read -r b
  ia=$(getid "$a"); ib=$(getid "$b")
  echo "{\"id\":$ib,\"result\":{\"echo\":$ib,\"method\":\"$(getmethod "$b")\"}}"
  echo "{\"id\":$ia,\"result\":{\"echo\":$ia,\"method\":\"$(getmethod "$a")\"}}"
  ;;
exit)
  read -r a
  echo "fake: dying" >&2
  exit 3
  ;;
grandchild)
  read -r a
  sleep 30 &
  exit 3
  ;;
unknown)
  read -r a
  ia=$(getid "$a")
  echo '{"method":"totally/unknown","params":{"x":1}}'
  echo "{\"id\":$ia,\"result\":{}}"
  ;;
job)
  record() { [ -n "$FAKE_RECORD" ] && printf '%s\n' "$1" >> "$FAKE_RECORD"; return 0; }
  isreq() { [[ $1 == '{"id":'* && $1 == *'"method":'* ]]; }
  readreq() { while IFS= read -r q; do record "$q"; if isreq "$q"; then return 0; fi; done; return 1; }
  readreply() { while IFS= read -r q; do record "$q"; if [[ $q != *'"method":'* ]]; then return 0; fi; done; return 1; }
  if [ "$fixture" != /dev/null ]; then
    while IFS= read -r l <&3 || [ -n "$l" ]; do
      [ -z "$l" ] && continue
      [[ $l == '{"_sent"'* ]] && continue
      [[ $l == '{"_exit"'* ]] && { echo "fake: exit mid-turn" >&2; exit 3; }
      if [[ $l == '{"id":'* && ( $l == *'"result":'* || $l == *'"error":'* ) ]]; then
        readreq || exit 0
        rid=$(getid "$q")
        printf '%s\n' "$(sed -E "s/^\{\"id\":[0-9]+/{\"id\":$rid/" <<<"$l")"
      elif [[ $l =~ ^\{\"method\":\"[^\"]*\",\"id\": ]]; then
        printf '%s\n' "$l"
        readreply || exit 0
      else
        printf '%s\n' "$l"
      fi
    done 3< "$fixture"
  fi
  while IFS= read -r q; do
    record "$q"
    if isreq "$q"; then
      echo "{\"id\":$(getid "$q"),\"result\":{\"thread\":{\"id\":\"t-fake\"},\"turn\":{\"id\":\"u-fake\",\"status\":\"inProgress\"}}}"
    fi
  done
  ;;
*)
  mapfile -t lines < "$fixture" 2>/dev/null || { while IFS= read -r l; do lines+=("$l"); done < "$fixture"; }
  n=${#lines[@]}; i=0; last=-1
  for ((k=0;k<n;k++)); do [[ ${lines[$k]} == '{"id":'* && ${lines[$k]} == *'"result":'* ]] && last=$k; done
  while [ $i -le $last ] && read -r _req; do
    while [ $i -lt $n ]; do
      l="${lines[$i]}"; i=$((i+1))
      printf '%s\n' "$l"
      if [[ $l == '{"id":'* && $l == *'"result":'* ]]; then break; fi
    done
  done
  # 残り（最後の応答の後ろの知らせ）
  while [ $i -lt $n ]; do printf '%s\n' "${lines[$i]}"; i=$((i+1)); done
  ;;
esac
