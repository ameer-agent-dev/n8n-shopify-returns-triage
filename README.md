# Shopify Returns, Exchanges & Damaged-Item Triage (n8n)

Automated return, exchange, and shipping-inquiry triage built for a 1,000–2,000 order/month DTC Shopify store. Connects Gmail, Shopify Admin GraphQL (`2026-10`), Shippo, Slack, Google Sheets, OpenAI, and PostgreSQL 14+ to cut 8–12 hours/week of inbox sorting while blocking double refunds and premature restocking of damaged goods.

## Operational Background

Support staff were spending over an hour every morning opening Gmail threads, copying order numbers into Shopify Admin, checking carrier tracking links, calculating prorated refunds after discount codes, and updating a shared RMA spreadsheet. Dedicated enterprise returns portals ($300+/month) were overkill for a lean DTC brand that handles most requests over email and Slack—yet basic auto-responders created expensive mistakes: refunding the same ticket twice, auto-replying `"still on the way"` to porch-piracy `DELIVERED` claims, or restocking torn/damaged items back into sellable inventory.

## System Topology

![Shopify Returns Triage Orchestrator](assets/01-orchestrator-overview.png)

| File | Display Name | Responsibility |
|---|---|---|
| `workflows/00-returns-triage-orchestrator.json` | Shopify Returns Triage Orchestrator | Polls Gmail every 2 min, receives signed Slack approval callbacks (`200 OK` < 300ms), and coordinates sub-workflows |
| `workflows/01-intake-dedupe-pii-sanitizer.json` | Returns Intake Dedupe & PII Sanitizer | Strips emails/phones/card digits, escapes formula prefixes, blocks auto-responders, and deduplicates in `rma_events` |
| `workflows/02-ai-intent-classifier-reply-drafter.json` | Returns AI Intent Classifier & Reply Drafter | Classifies redacted tickets (`temp: 0.1`, 15s timeout, 3 retries) with `confidence >= 0.75` and degraded fallback |
| `workflows/03-shopify-policy-proration-stock.json` | Shopify Policy, Proration & Stock Engine | Queries Shopify GraphQL, enforces 30-day window & 72h in-transit gate, computes integer-cents proration, flags repeat refunders |
| `workflows/04-hitl-refund-exchange-ledger-sync.json` | HITL Refund, Exchange & Ledger Execution | Acquires atomic PostgreSQL lock, runs approved Shopify/Shippo/Gmail actions, updates Google Sheets by row index, resolves Slack card |
| `workflows/05-error-handler-cooldown-heartbeat.json` | Returns Triage Error Handler & Heartbeat | Scrubs PII, enforces 60-min error cooldown, monitors hourly `returns_triage_orchestrator` heartbeat, posts Slack + SMTP fallback |

## AI vs. Deterministic Split

| Handled by OpenAI | Handled by JavaScript & PostgreSQL |
|---|---|
| Classifying intent (`WISMO`, `SIZE_EXCHANGE`, `DAMAGED_ITEM`, `REFUND_REQUEST`, `POLICY_EXCEPTION`, `UNKNOWN`) | Deduplicating `gmail_message_id` and checking open `gmail_thread_id` records |
| Extracting claimed order #, SKU, size, reason, and photo flag from redacted prose | Computing the 30-day UTC window from `deliveredAt` and 72-hour `IN_TRANSIT` carrier freshness gate |
| Drafting a customer reply for human review or verified in-transit replies | Calculating integer-cents refund/tax/discount proration, variant stock checks, and repeat-refunder flags (`>= 2` in 90d or `>= 3` lifetime) |
| — | Enforcing raw-body Slack HMAC verification, atomic `AWAITING_APPROVAL -> EXECUTING` locks, and separate `"Item Inspected & Restockable"` inventory restock |

## Key Workflow Views

### AI Intent Classifier & Reply Drafter (`02-ai-intent-classifier-reply-drafter.json`)

![Returns AI Intent Classifier](assets/02-ai-intent-classifier.png)

Incoming support emails never reach the model raw. Upstream, `01-intake-dedupe-pii-sanitizer.json` halts duplicate Gmail IDs and out-of-office loops before spending tokens. Only PII-redacted text enters the classifier; if OpenAI times out or returns confidence below `0.75`, the ticket drops cleanly into the manual triage queue (`degraded_mode: true`).

### Shopify Policy, Proration & Stock Engine (`03-shopify-policy-proration-stock.json`)

![Shopify Policy, Proration and Stock Engine](assets/03-shopify-policy-engine.png)

All financial and eligibility decisions run deterministically against live Shopify Admin GraphQL data. A shipping inquiry only qualifies for an automated reply when carrier status is `IN_TRANSIT` with a scan under 72 hours old. Any `DELIVERED` dispute, out-of-window claim, damaged item, or repeat refunder is forced to Slack approval.

### HITL Refund, Exchange & Ledger Execution (`04-hitl-refund-exchange-ledger-sync.json`)

![HITL Refund, Exchange and Ledger Execution](assets/04-hitl-refund-execution.png)

Slack button clicks pass raw-body `X-Slack-Signature` verification and a 5-minute replay check in the orchestrator before reaching execution. Inside PostgreSQL, `UPDATE rma_cases SET status = 'EXECUTING' WHERE case_id = $1 AND status = 'AWAITING_APPROVAL' RETURNING *` guarantees double clicks cannot trigger a second refund. Damaged items never restock; standard returns only increment inventory on an explicit warehouse inspection click.

## Deployment Checklist

1. **Provision PostgreSQL 14+:**
   ```bash
   psql "$DATABASE_URL" -f sql/schema.sql
   ```
   Creates `rma_events`, `rma_cases`, `rma_error_fingerprints`, and `rma_heartbeats`.
2. **Import sub-workflows first (`01`–`05`), then `00`:**
   Import `workflows/01-*.json` through `workflows/05-*.json`, copy their generated n8n IDs into the `REPLACE_WITH_*_WORKFLOW_ID` fields in `workflows/00-returns-triage-orchestrator.json`, and assign `05-error-handler-cooldown-heartbeat.json` as the Error Workflow in Settings for `00`–`04`.
3. **Replace placeholders & bind credentials:**
   Update `YOUR_STORE.myshopify.com`, `REPLACE_WITH_SHEET_ID`, and ops alert emails (`alerts@yourcompany.com` / `ops@yourcompany.com`), then bind Gmail, Shopify, Shippo, Slack, OpenAI, Google Sheets, SMTP, and PostgreSQL credentials.
4. **Verify before activating:**
   Leave `00`–`04` inactive while pinning sample payloads (an in-window size exchange, a `DELIVERED` shipping inquiry, and a duplicate Gmail message ID) with external write nodes disabled to confirm routing and locks before turning production triggers on.

## Notes

- Monetary figures are stored and computed exclusively as integer cents (`BIGINT`) to avoid IEEE-754 rounding drift.
- All exported JSONs ship with credentials, instance IDs, and webhook IDs stripped.
