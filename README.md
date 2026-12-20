# 📥 Event-driven file validation with Event Grid and Azure Functions

[![ci](https://github.com/akshayytondak/azure-event-driven-file-validation/actions/workflows/ci.yml/badge.svg)](https://github.com/akshayytondak/azure-event-driven-file-validation/actions/workflows/ci.yml) ![Event Grid](https://img.shields.io/badge/Event%20Grid-0078D4?logo=microsoftazure&logoColor=white) ![Azure Functions](https://img.shields.io/badge/Azure%20Functions-Python%203.12-0062AD?logo=azurefunctions&logoColor=white) ![Bicep](https://img.shields.io/badge/IaC-Bicep-0078D4) ![License](https://img.shields.io/badge/license-MIT-green)

Check every CSV file as soon as it arrives. **Good files move on. Bad files go to quarantine, with a report that names the line, the column and the broken rule.**

There is no schedule, and the function sleeps while no files arrive. In my test a file was checked about 15 seconds after upload, including the time the function needed to wake up.

```mermaid
flowchart LR
  U[New CSV file] --> L[(landing)]
  L -- file finished --> E[Event Grid]
  E --> Q[[Queue]]
  Q --> F[Function: check against contract]
  F -- no errors --> V[(validated)]
  F -- errors --> X[(quarantine)]
  F --> R[(reports: one JSON per file)]
  Q -- failed 5 times --> P[[Poison queue]]
```

## What you will learn
- Reacting to new files with **Event Grid** instead of looking for them on a schedule
- Putting a **queue** between the event and the code, so events wait when the function is down
- Describing a file in a small **contract** and checking types, dates, allowed values and duplicates
- Moving files safely when the same event arrives twice or a run stops halfway
- Connecting all of it with **managed identities**: storage keys are switched off and there are no secrets in the repo

## Run it yourself
You need an Azure subscription where you are **Owner** (the template assigns roles). Open [Azure Cloud Shell](https://shell.azure.com) in **Bash** mode, where every tool used here is already installed.

```bash
git clone https://github.com/akshayytondak/azure-event-driven-file-validation
cd azure-event-driven-file-validation

az account show --query name -o tsv     # check this is the subscription you want
export LOCATION=eastus                  # any region your subscription allows

./scripts/deploy.sh                     # about 5 minutes
./scripts/run_and_verify.sh             # about 6 minutes
```

The test script uploads the files in [`samples/`](samples), then breaks things on purpose. Output from a real run:

```
case                               expected    got         rows  result
1 good file                        validated   validated      5  OK
2 seven bad rows                   quarantine  quarantine     8  OK
3 missing column                   quarantine  quarantine     0  OK
4 empty file                       quarantine  quarantine     0  OK
5 no contract for this folder      quarantine  quarantine     0  OK
6 same name, new content           validated   validated      5  OK
7a function stopped                1 in queue  1 in queue     -  OK
7b function started again          validated   validated      5  OK
8 same event delivered again       ignored     ignored        -  OK
9 unreadable message               poison      poison         -  OK
```

For every file it checks, the script also confirms that the moved file is byte for byte the one that was uploaded, that it left `landing`, and that the report lists exactly the expected errors. This is the report for case 2:

```
{"status":"quarantine","dataset":"orders","source":"landing/orders/152238_values.csv","moved_to":"quarantine/orders/152238_values__8df5ead17f2b4a4.csv","checked_at":"2026-12-20T15:22:48+00:00","rows":8,"error_count":7}
{"line":3,"column":"order_date","rule":"not_date"}
{"line":4,"column":"status","rule":"not_allowed"}
{"line":5,"column":"quantity","rule":"not_integer"}
{"line":6,"column":"quantity","rule":"below_min"}
{"line":7,"column":"order_id","rule":"duplicate_key"}
{"line":8,"column":"store","rule":"required"}
{"line":9,"column":null,"rule":"wrong_column_count"}
```

Line 3 holds the date 30 February. It looks like a date, so a simple pattern check would let it through. The report never repeats the bad value, because it could be personal data.

## Add your own file type
Add a JSON file to [`function/contracts/`](function/contracts), then run `deploy.sh` again. `customers.json` checks every file that arrives in `landing/customers/`.

| Field | Meaning |
|---|---|
| `key` | The column that must be unique inside one file |
| `name` | Column name. Names and order must match the header line |
| `type` | `integer`, `decimal`, `date` (2026-03-31) or `string` |
| `required` | `true` means the value may not be empty |
| `min`, `allowed` | Optional: lowest number, list of accepted values |

## How it stays correct
**Only finished files count.** A Data Lake upload sends one event when the file is created, still empty, and another when it is complete. The subscription lets through only the calls that [finish a file](https://learn.microsoft.com/azure/event-grid/event-schema-blob-storage), such as `FlushWithClose` and `PutBlob`.

**The same event can arrive twice.** Event Grid promises [at least one delivery](https://learn.microsoft.com/azure/event-grid/delivery-and-retry), not exactly one. The second time, the file is no longer in `landing`, so the function does nothing (case 8).

**A run can stop halfway.** The report is written first and the file is moved last. If the function stops in between, the file is still in `landing` and the retry does both steps again, with the same names. Only the offline tests cover this.

**Two files can have the same name.** The file's etag, which changes with every upload, becomes part of the new name. The second `orders.csv` does not replace the first one (case 6).

## Problems I met
**Event Grid refused a role that looked right.** I gave Event Grid's identity the role *Storage Queue Data Message Sender* on the one queue it needs. The deployment failed with `Managed Identity Authorization Error`:

```
Managed identity for event subscription does not have authorization to deliver to the endpoint.
```

I first thought the new role only needed time, but it still failed about 11 minutes later. With the same role on the **storage account**, it worked within about 30 seconds. The container for undelivered events had the same problem. The template now sets both roles on the account, and a clean deployment passed on the first try.

**"Stopped" did not mean stopped yet.** Case 7 failed in one of my runs: the file was processed while the function was "stopped". The logs showed that Azure answered at once, but an instance that was already awake kept working for another 30 seconds. The test now waits a minute after stopping.

## What it does not do
- **Large files.** The function reads the whole file into memory, so files over 50 MB go to quarantine as `file_too_large`.
- **Other formats.** Only comma-separated UTF-8 files with a header line.
- **Alerts.** Nobody is told about a quarantined file or a message in the poison queue. Look there, or add an alert.
- **Waiting forever.** Queue messages expire. The file itself stays in `landing`, but it needs a new event, so upload it again.

The template asks Event Grid to save events it cannot deliver in the container `undelivered-events`. I have not tested that part.

## Clean up
```bash
./scripts/teardown.sh    # deletes the resource group and everything in it
```

**Cost:** you pay per event, for function time, and for a few KB of storage and logs. Small tests should fit inside the monthly free amounts of [Functions](https://azure.microsoft.com/pricing/details/functions/), [Event Grid](https://azure.microsoft.com/pricing/details/event-grid/) and [Azure Monitor](https://azure.microsoft.com/pricing/details/monitor/). Check the prices for your region.

## Good to know
**"Location not allowed" errors.** Some subscriptions limit which regions you can use. List yours, then set `LOCATION` to one that also appears in the second list:

```bash
az policy assignment list --query "[].parameters.listOfAllowedLocations.value" -o json
az functionapp list-flexconsumption-locations --query "[].name" -o tsv
```

**Two storage accounts.** One is the data lake. The other holds the queue and the function's own files, so they stay apart from your data.

## What is in the repo
| Path | Purpose |
|---|---|
| `infra/main.bicep` | Storage, queue, Event Grid, function app, identities and roles, logs |
| `function/validate.py` | The checks, in plain Python |
| `function/function_app.py` | Reads the event, writes the report, moves the file |
| `function/contracts/` | One JSON file per type of file |
| `samples/` | Invented test files, good and bad |
| `scripts/` | Deploy, run and verify, tear down |
| `tests/` | Offline checks, run on every push |

## Ideas to extend it
- Start a Data Factory pipeline when a file reaches `validated`
- Send an alert when a file is quarantined
- Let good rows through and quarantine only the bad rows

## 👤 Author
**Akshay Tondak**, Microsoft Certified Trainer · [LinkedIn](https://www.linkedin.com/in/akshay-tondak)

Data: invented orders, in `samples/`.
