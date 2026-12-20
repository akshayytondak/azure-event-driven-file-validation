#!/usr/bin/env bash
# Deploys everything into ONE resource group in your current subscription.
# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"
LOCATION="${LOCATION:-eastus}"

echo "Resource group: $RG ($LOCATION)"
for NS in Microsoft.Web Microsoft.EventGrid Microsoft.Storage Microsoft.Insights Microsoft.OperationalInsights; do
  az provider register --namespace "$NS" --wait
done
az group create --name "$RG" --location "$LOCATION" --output none
az deployment group create --resource-group "$RG" --name filecheck \
  --template-file infra/main.bicep --output none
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
