-- ============================================================================
-- Suite 1: Shopify Returns, Exchanges & Damaged-Item Triage + Restock Pipeline
-- Target RDBMS: PostgreSQL 16+
-- Monetary values stored as integer cents (BIGINT) to prevent floating-point drift.
-- ============================================================================

CREATE TABLE IF NOT EXISTS rma_events (
    idempotency_key TEXT PRIMARY KEY,
    source          TEXT NOT NULL CHECK (source IN ('gmail', 'approval_callback', 'manual')),
    received_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_rma_events_received_at
    ON rma_events (received_at DESC);

CREATE TABLE IF NOT EXISTS rma_cases (
    case_id           TEXT PRIMARY KEY,
    gmail_thread_id   TEXT NOT NULL,
    shopify_order_gid TEXT,
    order_name        TEXT,
    customer_email_hash TEXT,
    intent            TEXT NOT NULL CHECK (
        intent IN (
            'WISMO',
            'SIZE_EXCHANGE',
            'DAMAGED_ITEM',
            'REFUND_REQUEST',
            'POLICY_EXCEPTION',
            'UNKNOWN'
        )
    ),
    status            TEXT NOT NULL CHECK (
        status IN (
            'OPEN',
            'AUTO_REPLIED_WISMO',
            'AWAITING_APPROVAL',
            'EXECUTING',
            'APPROVED_REFUND',
            'APPROVED_EXCHANGE',
            'LABEL_ISSUED',
            'INSPECTED_RESTOCKED',
            'DRAFT_ONLY',
            'REJECTED',
            'MANUAL_QUEUE'
        )
    ),
    amount_cents      BIGINT NOT NULL DEFAULT 0,
    sheet_row_index   INTEGER,
    payload_json      JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_rma_cases_gmail_thread_id
    ON rma_cases (gmail_thread_id);

CREATE INDEX IF NOT EXISTS idx_rma_cases_shopify_order_gid
    ON rma_cases (shopify_order_gid);

CREATE INDEX IF NOT EXISTS idx_rma_cases_status_updated
    ON rma_cases (status, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_rma_cases_customer_90d
    ON rma_cases (customer_email_hash, created_at DESC);

CREATE TABLE IF NOT EXISTS rma_error_fingerprints (
    fingerprint      TEXT PRIMARY KEY,
    last_alerted_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    occurrence_count INTEGER NOT NULL DEFAULT 1,
    last_workflow    TEXT,
    last_error_summary TEXT
);

CREATE TABLE IF NOT EXISTS rma_heartbeats (
    service_name TEXT PRIMARY KEY,
    last_ok_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    status       TEXT NOT NULL DEFAULT 'OK'
);
