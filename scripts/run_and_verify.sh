#!/usr/bin/env bash
# Drops files into landing and checks where each one ends up. Includes failures made on purpose.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
APP=$(out appName); LAKE=$(out lakeName); HOST=$(out hostName); QUEUE=$(out queueName)
STAMP=$(date -u +%H%M%S)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
BAD=0

list() { az storage fs file list --account-name "$LAKE" --file-system "$1" --auth-mode login --query '[?!isDirectory].name' -o tsv; }
download() { az storage fs file download --account-name "$LAKE" --file-system "$1" -p "$2" -d "$3" --overwrite --auth-mode login --only-show-errors --output none >/dev/null; }
upload() { # local file, path in landing, blob|dfs: the two APIs send different events
  if [ "$3" = dfs ]; then
    az storage fs file upload --account-name "$LAKE" --file-system landing -s "$1" -p "$2" --auth-mode login --only-show-errors --output none >/dev/null
  else
    az storage blob upload --account-name "$LAKE" --container-name landing --file "$1" --name "$2" --overwrite --auth-mode login --no-progress --only-show-errors --output none
  fi
}
peek() { az storage message peek --account-name "$HOST" --queue-name "$1" --num-messages 32 --auth-mode login --only-show-errors --query '[].content' -o tsv; }
wait_reports() { # path without extension, how many reports to wait for
  for _ in $(seq 1 40); do
    REPORTS=$(list reports | grep -F "$1__" || true)
    [ "$(grep -c . <<<"$REPORTS")" -ge "$2" ] && return 0
    sleep 8
  done
  return 1
}
check() { # label, local file, path in landing, expected zone, expected errors
  local STEM="${3%.*}" ZONE=none ERRORS='' ROWS=- RESULT=OK FOUND=0 R MOVED
  if wait_reports "$STEM" 1; then
    while read -r R; do
      download reports "$R" "$TMP/report.json"
      MOVED=$(jq -r .moved_to "$TMP/report.json")
      # The report is written just before the move, so give the move a moment.
      for _ in 1 2 3 4 5 6; do download "${MOVED%%/*}" "${MOVED#*/}" "$TMP/moved" 2>/dev/null && break; sleep 5; done
      if cmp -s "$2" "$TMP/moved"; then # the file itself must arrive unchanged
        FOUND=1; ZONE=$(jq -r .status "$TMP/report.json"); ROWS=$(jq -r .rows "$TMP/report.json")
        ERRORS=$(jq -r '[.errors[] | [.line, .column, .rule] | map(select(. != null) | tostring) | join(":")] | join(" ")' "$TMP/report.json")
      fi
    done <<<"$REPORTS"
  fi
  if [ $FOUND = 0 ] || [ "$ZONE" != "$4" ] || [ "$ERRORS" != "$5" ] || list landing | grep -xF "$3" >/dev/null; then RESULT=WRONG; BAD=1; fi
  printf '%-34s %-11s %-11s %4s  %s\n' "$1" "$4" "$ZONE" "$ROWS" "$RESULT"
  if [ $RESULT = WRONG ]; then echo "     errors: $ERRORS"; fi
}

F="orders/$STAMP"
echo "Uploading files..."
upload samples/good.csv           "${F}_good.csv"    dfs
upload samples/bad_values.csv     "${F}_values.csv"  blob
upload samples/missing_column.csv "${F}_column.csv"  blob
upload samples/empty.csv          "${F}_empty.csv"   blob
upload samples/good.csv           "invoices/${STAMP}_good.csv" blob

printf '\n%-34s %-11s %-11s %4s  %s\n' case expected got rows result
check "1 good file" samples/good.csv "${F}_good.csv" validated ""
check "2 seven bad rows" samples/bad_values.csv "${F}_values.csv" quarantine \
  "3:order_date:not_date 4:status:not_allowed 5:quantity:not_integer 6:quantity:below_min 7:order_id:duplicate_key 8:store:required 9:wrong_column_count"
cp "$TMP/report.json" "$TMP/example.json"
check "3 missing column" samples/missing_column.csv "${F}_column.csv" quarantine "1:quantity:missing_column"
check "4 empty file" samples/empty.csv "${F}_empty.csv" quarantine "empty_file"
check "5 no contract for this folder" samples/good.csv "invoices/${STAMP}_good.csv" quarantine "unknown_dataset"

# The same file name again, with new content. The first version must still be there.
sed 's/^100/400/' samples/good.csv > "$TMP/second.csv"
upload "$TMP/second.csv" "${F}_good.csv" blob
wait_reports "${F}_good" 2 || true
check "6 same name, new content" "$TMP/second.csv" "${F}_good.csv" validated ""
COPIES=$(list validated | grep -cF "${F}_good__" || true)
if [ "$COPIES" != 2 ]; then echo "     expected 2 versions, found $COPIES: WRONG"; BAD=1; fi

# Stop the function. The event must wait in the queue, not get lost.
az functionapp stop -g "$RG" -n "$APP" --output none
sleep 60 # "stopped" comes back at once, but a running instance kept working for another 30 seconds
upload samples/good.csv "${F}_waiting.csv" blob
sleep 60
WAITING=$(peek "$QUEUE" | while read -r M; do base64 -d <<<"$M"; echo; done | grep -cF "${F}_waiting.csv" || true)
if [ "$WAITING" = 1 ] && list landing | grep -xF "${F}_waiting.csv" >/dev/null; then R=OK; else R=WRONG; BAD=1; fi
printf '%-34s %-11s %-11s %4s  %s\n' "7a function stopped" "1 in queue" "$WAITING in queue" - "$R"
az functionapp start -g "$RG" -n "$APP" --output none
check "7b function started again" samples/good.csv "${F}_waiting.csv" validated ""

# Event Grid can deliver an event twice. Send one again for a file that was already moved, then a message
# the function cannot read. The first must do nothing, the second must end in the poison queue after 5 tries.
AGAIN=$(printf '{"subject":"/blobServices/default/containers/landing/blobs/%s"}' "${F}_good.csv" | base64 -w0)
BROKEN=$(printf '{"broken":"%s"}' "$STAMP" | base64 -w0)
for M in "$AGAIN" "$BROKEN"; do
  az storage message put --account-name "$HOST" --queue-name "$QUEUE" --content "$M" --auth-mode login --only-show-errors --output none
done
POISON=''
for _ in $(seq 1 40); do
  POISON=$(peek "$QUEUE-poison" 2>/dev/null || true)
  grep -F "$BROKEN" <<<"$POISON" >/dev/null && break
  sleep 8
done
if [ "$(list validated | grep -cF "${F}_good__" || true)" = 2 ] && ! grep -F "$AGAIN" <<<"$POISON$(peek "$QUEUE")" >/dev/null; then
  GOT=ignored; R=OK; else GOT=handled; R=WRONG; BAD=1; fi
printf '%-34s %-11s %-11s %4s  %s\n' "8 same event delivered again" ignored "$GOT" - "$R"
if grep -F "$BROKEN" <<<"$POISON" >/dev/null; then GOT=poison; R=OK; else GOT=none; R=WRONG; BAD=1; fi
printf '%-34s %-11s %-11s %4s  %s\n' "9 unreadable message" poison "$GOT" - "$R"

echo; echo "Report for case 2:"
jq -c 'del(.errors), .errors[]' "$TMP/example.json"
exit $BAD
