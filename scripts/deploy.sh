#!/usr/bin/env bash
# Deploys everything into ONE resource group in your current subscription.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
LOCATION="${LOCATION:-eastus}"
PREFIX="${PREFIX:-filecheck}" # 3 to 10 letters or digits, used in resource names

echo "Resource group: $RG ($LOCATION)"
for NS in Microsoft.Web Microsoft.EventGrid Microsoft.Storage Microsoft.Insights Microsoft.OperationalInsights; do
  az provider register --namespace "$NS" --wait
done
az group create --name "$RG" --location "$LOCATION" --output none
# Event Grid checks at once that it may write to the queue, but its new role needs a few minutes to take effect.
LOG=$(mktemp)
for i in 1 2 3 4 5 6; do
  if az deployment group create --resource-group "$RG" --name filecheck \
    --template-file infra/main.bicep --parameters prefix="$PREFIX" --output none 2>"$LOG"; then break; fi
  if [ "$i" = 6 ] || ! grep "Managed Identity Authorization Error" "$LOG" >/dev/null; then cat "$LOG"; exit 1; fi
  echo "  Event Grid's new role is not active yet, trying again in a minute ($i/5)"; sleep 60
done
rm -f "$LOG"
APP=$(out appName); LAKE=$(out lakeName); HOST=$(out hostName); QUEUE=$(out queueName)

echo "Publishing the function code..."
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
python3 -c 'import shutil, sys; shutil.make_archive(sys.argv[1], "zip", "function")' "$TMP/app"
retry 5 30 az functionapp deployment source config-zip -g "$RG" -n "$APP" --src "$TMP/app.zip" --build-remote true

has_function() { az functionapp function list -g "$RG" -n "$APP" --query "[].name" -o tsv | grep validate_file >/dev/null; }
echo "Waiting for the function and for your access to the storage..."
retry 20 15 has_function
retry 20 15 az storage fs file list --account-name "$LAKE" --file-system landing --auth-mode login
retry 20 15 az storage message peek --account-name "$HOST" --queue-name "$QUEUE" --auth-mode login
echo "Deployed. Next: ./scripts/run_and_verify.sh"
