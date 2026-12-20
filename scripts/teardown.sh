#!/usr/bin/env bash
# Deletes the resource group and everything in it. Asks first.
set -euo pipefail
RG="${RG:-rg-file-validation}"
az group delete --name "$RG"
