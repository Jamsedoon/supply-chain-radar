"""Flood the real SQS queue with fake packages, for the scaling demo.

Usage (from the project folder):  python3 scripts/flood.py 3000

Sends batches of 10 (the SQS maximum) with 8 batches in flight at once,
using the AWS CLI you're already logged in with. No extra libraries needed.
"""
import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

count = int(sys.argv[1]) if len(sys.argv) > 1 else 3000

# Ask Terraform for the queue address, so it's never typed by hand.
infra = Path(__file__).resolve().parent.parent / "infra" / "main"
queue_url = subprocess.check_output(
    ["terraform", "output", "-raw", "queue_url"], cwd=infra, text=True
).strip()


def send_batch(batch_no: int) -> None:
    entries = []
    for i in range(10):
        n = batch_no * 10 + i
        body = {
            "name": f"flood-test-{n}",
            "weeklyDownloads": 0,
            "publisher": "flood",
            "repositoryUrl": None,
            "publishedAt": None,
        }
        entries.append({"Id": f"m{i}", "MessageBody": json.dumps(body)})

    subprocess.run(
        ["aws", "sqs", "send-message-batch",
         "--queue-url", queue_url,
         "--entries", json.dumps(entries)],
        check=True,
        stdout=subprocess.DEVNULL,
    )


batches = (count + 9) // 10
with ThreadPoolExecutor(max_workers=8) as pool:
    list(pool.map(send_batch, range(batches)))

print(f"queued {batches * 10} packages into {queue_url}")