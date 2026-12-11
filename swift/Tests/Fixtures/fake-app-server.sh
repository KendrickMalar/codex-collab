#!/bin/bash
# 使い方: fake-app-server.sh <fixture> [mode]
# replay (既定): 要求 1 行ごとに、fixture を「次の応答行（{"id":..,"result"..}）まで」流す。fixture を使い切ったら終了。
# reverse: 要求を 2 件読み、id を逆順で返す。その後終了。
# exit: 要求を 1 件読んだら、何も返さず stderr に書いて終了 3。
# unknown: 要求を 1 件読み、知らない method の知らせ → 応答の順で返して終了。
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
