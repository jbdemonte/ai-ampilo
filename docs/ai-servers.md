# AI servers

AI Ampilo can read a server's model list and cumulative token counters. It never submits a generation request or reads a conversation. A model list alone gives no token usage. On shared hardware, the default scope is the entire server, even when you supply an API key.

## Try it locally

Run `python3 scripts/fake-ai-server.py --bearer` from the repository. This example listens only on 127.0.0.1. It generates synthetic counters that rise every second.

1. Choose **Settings → Accounts → + → AI server**. Name the account and enter `http://127.0.0.1:8384`. Enable Bearer and enter the example key `demo-key`. Omit both the switch in the command and the key in the app to test anonymous access.
2. Choose a mode below. Check the exact GET addresses before clicking **Verify**. The test does not save the account. Tests are limited to one every ten seconds per origin. A rate limit from the server pauses tests and regular readings for that origin.
3. Save, then wait for the next refresh. The first reading sets a baseline. Open **History → Tokens** for intervals or cumulative totals. Use the model buttons to choose which series appear.
4. Stop the example with Control-C. Remove its account to delete its saved key and history. To change the connection or rotate a key, create a new account first. Renaming or disabling an account preserves its readings.

| Mode | Example using the local server |
| --- | --- |
| Automatic | Reads both `/v1/models` and `/metrics` with the vLLM profile. Either can work on its own. |
| OpenAI | Reads only `/v1/models`. The response is `{"data":[{"id":"demo"}]}`. The server may expose more names here than it reports in its metrics. |
| Prometheus | Set the path to `metrics`. Select vLLM, or choose Other and enter the exact counter names below and the label `model_name`. Either counter can be omitted. |
| JSON | Set the path to `usage.json`. The example response follows the contract below. |

The base URL may include a path prefix. For instance, `https://example.org/api` uses `/api/v1/models`. Leave off the final `/v1`. Custom paths are relative to the prefix. Credentials, query strings, fragments, redirects and changes of origin are rejected. Only use endpoints you trust. When enabled, the Bearer key goes to **all** the previewed paths. Keys must contain 1–256 ASCII letters, digits, dots, underscores or hyphens.

Use HTTPS with a trusted certificate on other machines. For a service that only speaks HTTP, use an HTTPS reverse proxy or an SSH tunnel to a local port, then point the app to `http://127.0.0.1:PORT`. Plain HTTP is limited to literal 127.0.0.1 and [::1] with direct connections. Other connections use system proxy settings. If macOS denies local network access, check **System Settings → Privacy & Security → Local Network**.

## JSON contract, version 1

```json
{"version":1,"status":"online","scope":"server","models":[
  {"name":"demo","input_tokens_total":1200,"output_tokens_total":300}
]}
```

Include version 1 and a models array. Each model needs a unique nonempty name after trimming and Unicode NFC normalization. Both counters are optional and independent. Omit a missing counter. Zero means a measured zero. Unknown fields are ignored. Status defaults to online. Send offline to retain the last reading without producing a sample. Scope defaults to server. Use personal only if the producer isolates the user's traffic. Explain whether input includes cached tokens and avoid counting them twice.

## Prometheus text 0.0.4

```text
# TYPE vllm:prompt_tokens_total counter
vllm:prompt_tokens_total{model_name="demo"} 1200
# TYPE vllm:generation_tokens_total counter
vllm:generation_tokens_total{model_name="demo"} 300
```

Use classic ASCII metric and label names. OpenMetrics and PromQL are unsupported. Each distinct label set must describe disjoint traffic for that model. A missing model label produces a separate whole-server series. A duplicate or malformed selected series invalidates the reading. The producer defines the input counter's cache semantics.

Use a stable endpoint. Different replicas must have distinct labels within one response. Alternating indistinguishable workers behind a load balancer can produce false increases. A change to an unlabeled `process_start_time_seconds` or a falling counter starts a new baseline. A restart can still go undetected.

## Reading the numbers

The app compares consecutive recorded counters before grouping replicas. With readings 100 → 130 → 4 → 12 it observes 38 tokens. It cannot infer usage during a reset. Changes count at the second reading, so the first interval can include usage before the selected range or local midnight. The panel follows local calendar days. Chart buckets start at the beginning of the selected rolling range. Empty intervals have no measurement. Increases after a gap longer than 45 minutes appear at the next reading. Scope changes break comparisons. Counts indicate observed usage, not invoices.

Responses are limited to 4 MiB and 15 seconds per request. Counters must be integers from 0 to 9007199254740991. Model names allow 1–256 UTF-8 bytes and no control characters. Discovery retains the first 128 distinct names plus the remaining count. Counter sources allow 128 models, 256 series and 64 KiB per history line.

Connection addresses and model names are stored locally. Keep secrets out of names, paths and labels. Bearer keys are saved in the login Keychain. Label fingerprints identify time series and do not provide anonymity. At startup and daily maintenance, each server history keeps up to two years and the most recent 128 MiB of complete readings. Busy servers can have a shorter history.
