# Shopify Returns, Exchanges & Damaged-Item Triage Pipeline (n8n + Postgres)

Automates return, size-exchange, damaged-item, and "where is my order" (WISMO) triage for a 1,000–2,000 order/month DTC Shopify store by connecting Gmail, Shopify Admin GraphQL, Shippo/EasyPost, Slack, Google Sheets, and PostgreSQL. Keeps AI strictly limited to reading PII-redacted emails and drafting replies while deterministic JavaScript and Postgres enforce 30-day return windows, carrier tracking gates, integer-cents proration, and 1-click Slack approval before any refund or inventory mutation.

## The Problem This Solves

A DTC Shopify brand shipping 1,000 to 2,000 orders a month typically burns 8 to 12 hours a week bouncing between Gmail, Shopify Admin, carrier tracking pages, and a returns spreadsheet. Most of that time goes to repetitive checks: verifying delivery dates, checking whether a replacement size is actually in stock, calculating discounted/tax-prorated partial refunds, and replying to routine shipping questions.

When volume spikes, three expensive failure modes show up:
- **Double refunds and race conditions:** Two support reps click refund on the same email thread, or a Slack button gets clicked twice.
- **Premature restocking of damaged items:** A damaged item gets auto-restocked when the refund is processed, then sold to the next customer.
- **Porch-piracy auto-replies:** An automated WISMO responder tells a customer "your package is on the way" when tracking actually says `DELIVERED`, escalating a stolen-package claim into a chargeback.

Dedicated returns portals ($300–$600/month) push customers into rigid forms they ignore in favor of replying directly to order confirmation emails, and still do not enforce custom warehouse inspection restock rules or repeat-refunder flags. This suite handles email-first returns directly on your existing stack with PostgreSQL as the state lock.

## System Architecture

![Shopify Returns Triage Architecture Overview](assets/01-architecture-overview.png)

| Workflow | Role | Trigger / Invocation |
|---|---|---|
| `MW00` — `MW00-shopify-returns-triage-orchestrator.json` | Polls support inbox, verifies raw-body Slack HMAC callbacks (`200 OK < 300ms`), and orchestrates `SW01` through `SW04`. | Gmail Trigger (2m) + Webhook `POST /webhook/rma-approval-action` |
| `SW01` — `SW01-ingestion-thread-dedupe-pii-sanitizer.json` | Escapes spreadsheet formula prefixes (`=`, `+`, `-`, `@`), redacts PII, and drops duplicate messages or auto-responders via Postgres `ON CONFLICT DO NOTHING`. | Sub-workflow (`MW00`) |
| `SW02` — `SW02-ai-intent-classifier-reply-drafter.json` | Classifies redacted email text into 6 fixed intents (`WISMO`, `SIZE_EXCHANGE`, `DAMAGED_ITEM`, `REFUND_REQUEST`, `POLICY_EXCEPTION`, `UNKNOWN`) and drafts a reply. Falls back to `degraded_mode: true` if confidence `< 0.75` or schema fails. | Sub-workflow (`MW00`) |
| `SW03` — `SW03-deterministic-shopify-policy-proration-stock.json` | Queries Shopify Admin GraphQL (`2026-10`), computes 30-day UTC delivery delta, 72-hour `IN_TRANSIT` gate, replacement variant stock, integer-cents proration, and repeat-refunder flags (`>= 2` in 90d or `>= 3` lifetime). | Sub-workflow (`MW00`) |
| `SW04` — `SW04-hitl-execution-return-label-ledger-sync.json` | Acquires an atomic Postgres lock (`AWAITING_APPROVAL -> EXECUTING`), runs the approved Shopify/carrier action, sends/drafts the Gmail reply, updates the Google Sheet row by Postgres row index (`PUT values.update`), and updates the Slack card. | Sub-workflow (`MW00`) |
| `SW05` — `SW05-global-error-handler-cooldown-heartbeat.json` | Catches workflow errors, scrubs PII, hashes a SHA-256 fingerprint, enforces a 60-minute alert cooldown, and runs an hourly heartbeat check with Slack + SMTP email fallback. | Error Trigger + Hourly Schedule |

## Where AI Stops & Deterministic Code Takes Over

| LLM Responsibility (`SW02` Only) | Deterministic Code + PostgreSQL (`SW01`, `SW03`, `SW04`, `MW00`) |
|---|---|
| Classifying messy customer email prose into one of 6 fixed intent enums | Deduplicating Gmail message IDs and open threads (`rma_events`, `rma_cases`) |
| Extracting claimed order number, SKU, requested size, reason, and photo attachment flag | Computing 30-day UTC eligibility from Shopify `deliveredAt` |
| Drafting a polite customer reply from PII-redacted text (`temp: 0.1`, 15s timeout) | Enforcing the carrier 72-hour `IN_TRANSIT` gate (never auto-replying on `DELIVERED`, `PRE_TRANSIT > 48h`, or `EXCEPTION`) |
| — | Calculating integer-cents refund, tax, and discount proration |
| — | Checking live Shopify variant stock and repeat-refunder history |
| — | Enforcing 1-click Slack HMAC-verified HITL approval before any `refundCreate`, `draftOrderCreate`, label generation, or separate `"Item Inspected & Restockable"` inventory adjustment |

## Walkthrough With Workflow Overviews

### 1. AI Intent Classifier & Reply Drafter (`SW02`)

![AI Intent Classifier and Reply Drafter Overview](assets/02-stage-intake-guardrail.png)

Incoming support emails are normalized into a single envelope before hitting `SW01`. Duplicate Gmail message IDs or out-of-office loops halt immediately without spending LLM tokens. Only sanitized, PII-redacted text reaches `SW02`, and if the model times out or returns confidence below `0.75`, the case drops cleanly into the manual triage queue instead of guessing.

### 2. Deterministic Shopify Policy, Proration & Stock Engine (`SW03`)

![Deterministic Shopify Policy, Proration and Stock Engine](assets/03-stage-deterministic-engine.png)

`SW03` pulls the real order, fulfillments, transactions, and variant inventory from Shopify Admin GraphQL, then runs fixed-point integer-cents math in a single Code node. A WISMO inquiry only qualifies for `AUTO_REPLY_WISMO` when the carrier status is `IN_TRANSIT` with a scan under 72 hours old. Any `DELIVERED` dispute, out-of-window claim, damaged item, or repeat refunder is forced to `REQUEST_HITL_APPROVAL`.

### 3. HITL Execution, Return Label & Serialized Ledger Sync (`SW04`)

![HITL Execution, Return Label and Serialized Ledger Sync Overview](assets/04-stage-hitl-approval.png)

Every Slack button click hits `POST /webhook/rma-approval-action`, where `MW00` verifies the raw-body `X-Slack-Signature` HMAC-SHA256 and 5-minute replay window before returning `200 OK` in under 300ms. Downstream, `SW04` runs `UPDATE rma_cases SET status='EXECUTING' WHERE case_id=$1 AND status='AWAITING_APPROVAL' RETURNING *` so double clicks cannot trigger a second refund. `DAMAGED_ITEM` cases never touch inventory; standard returns only restock on a separate `"Item Inspected & Restockable"` click.

## Setup & Safe Testing (Mock Data First)

1. **Apply the PostgreSQL schema:**
   ```bash
   psql "$DATABASE_URL" -f sql/schema.sql
   ```
   This creates `rma_events`, `rma_cases`, `rma_error_fingerprints`, and `rma_heartbeats`.
2. **Import sub-workflows first, then the orchestrator:**
   Import `workflows/SW01-*.json` through `workflows/SW05-*.json` into n8n first. Note each imported workflow's ID.
3. **Wire workflow IDs and Error Workflow:**
   Import `workflows/MW00-*.json`. Replace every `REPLACE_WITH_S1_SW0X_WORKFLOW_ID` placeholder in the `Execute Sub-Workflow` nodes and in `Settings -> Error Workflow` (attach `S1-SW05` to `MW00` and `SW01`–`SW04`).
4. **Bind credentials:**
   Connect your PostgreSQL, Gmail OAuth2, Slack API, OpenAI API, SMTP, and Shopify/Shippo HTTP Request credentials. Leave `MW00` and `SW01`–`SW04` **inactive**.
5. **Run safe mock-data dry runs before activating:**
   Pin synthetic payloads on the trigger nodes while keeping external write/send nodes disabled or pointed at a sandbox store:
   - **Happy-path size exchange:** Order `#10428`, delivered 12 days ago, replacement size in stock -> should route to `REQUEST_HITL_APPROVAL` (never auto-mutate).
   - **Adversarial WISMO (`DELIVERED`):** Carrier status `DELIVERED` -> must block `AUTO_REPLY_WISMO` and route to `REQUEST_HITL_APPROVAL`.
   - **Duplicate message ID:** Re-run the same `gmail_message_id` -> must halt in `SW01` before calling `SW02`.

## Notes

- Built for n8n (`executionOrder: "v1"`) and PostgreSQL 14+.
- All exported workflow JSONs are sanitized with placeholder credentials and workflow IDs; no secrets, tokens, or personal data are included.
- MIT License.
