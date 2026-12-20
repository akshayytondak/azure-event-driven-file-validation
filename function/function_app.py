"""Event Grid puts a message in a queue for each new file. This function checks the file and moves it."""
import datetime, functools, json, logging, os, pathlib, posixpath

import azure.functions as func
from azure.core import MatchConditions
from azure.core.exceptions import ResourceNotFoundError

from validate import validate

app = func.FunctionApp()
CONTRACTS = {p.stem: json.loads(p.read_text()) for p in (pathlib.Path(__file__).parent / "contracts").glob("*.json")}
PREFIX = "/blobServices/default/containers/landing/blobs/"
MAX_BYTES = 50 * 1024 * 1024  # the file is read into memory


@functools.cache
def lake():
    from azure.identity import DefaultAzureCredential
    from azure.storage.filedatalake import DataLakeServiceClient
    return DataLakeServiceClient(os.environ["LAKE_URL"], credential=DefaultAzureCredential())


@app.queue_trigger(arg_name="msg", queue_name="%QUEUE_NAME%", connection="AzureWebJobsStorage")
def validate_file(msg: func.QueueMessage) -> None:
    # Any exception here means: try again, and after 5 tries move the message to the poison queue.
    event = json.loads(msg.get_body())
    if not event["subject"].startswith(PREFIX):
        raise ValueError("not a file in landing")
    process(event["subject"][len(PREFIX):], lake())


def process(path: str, service) -> dict | None:
    source = service.get_file_client("landing", path)
    try:
        info = source.get_file_properties()
    except ResourceNotFoundError:
        # Event Grid can deliver an event twice. The first one already moved the file.
        logging.info("Already handled, nothing to do: %s", path)
        return None

    dataset = path.split("/")[0] if "/" in path else None
    contract = CONTRACTS.get(dataset)
    if contract is None:
        result = _single_error("unknown_dataset")
    elif info.size > MAX_BYTES:
        result = _single_error("file_too_large")
    else:
        data = source.download_file(etag=info.etag, match_condition=MatchConditions.IfNotModified).readall()
        result = validate(data, contract)

    # The etag changes with every upload, so two files with the same name never overwrite each other,
    # and a retry of the same file always writes to the same place.
    version = info.etag.strip('"').lower().removeprefix("0x")
    folder, name = posixpath.split(path)
    stem, extension = posixpath.splitext(name)
    target = posixpath.join(folder, f"{stem}__{version}")
    zone = "quarantine" if result["error_count"] else "validated"

    report = {"status": zone, "dataset": dataset, "source": f"landing/{path}", "moved_to": f"{zone}/{target}{extension}",
              "checked_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), **result}
    # Report first, move last: if we stop in between, the file is still in landing and the retry repeats both.
    service.get_file_client("reports", target + ".json").upload_data(json.dumps(report, indent=2).encode(), overwrite=True)
    if folder:
        service.get_file_system_client(zone).create_directory(folder)
    source.rename_file(report["moved_to"], source_etag=info.etag, source_match_condition=MatchConditions.IfNotModified)
    logging.info("%s -> %s, %s rows, %s errors", path, zone, result["rows"], result["error_count"])
    return report


def _single_error(rule):
    return {"rows": 0, "error_count": 1, "errors": [{"line": None, "column": None, "rule": rule}]}
