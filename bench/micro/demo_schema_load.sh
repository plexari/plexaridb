#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Demo-schema data loader for the four-way Mapped Graph benchmark.
#
# Populates the four-schema demo (hr / sales / support / finance) created by
# test/sql/plexaridb_demo_schema.sql with synthetic data at a chosen scale,
# using set-based generate_series inserts (no per-row round trips).
#
# Shape (so the benchmark question has a deterministic answer):
#   - hr.employees:   Alice Rivera is employee 1 (root, manager_id NULL).
#                     REPS reps report directly to Alice (manager_id = 1).
#                     Every customer's account is owned by one of those reps,
#                     so EVERY customer matches "rep's manager is Alice".
#   - sales.customers: CUSTOMERS rows, one account each, round-robin rep.
#   - support.tickets: ~1 per customer, opened in the last 30 days.
#   - sales.orders -> finance.payments -> finance.refunds: ~1 chain per
#                     customer, a refund on ~every 5th payment.
#
# Expected benchmark answer: all CUSTOMERS customers match.
#
# Usage:  ./bench/micro/demo_schema_load.sh <db> <customers> [container]
# ============================================================================
set -euo pipefail

DB="${1:?usage: demo_schema_load.sh <db> <customers> [container]}"
CUSTOMERS="${2:?usage: demo_schema_load.sh <db> <customers> [container]}"
CONTAINER="${3:-${PDB_CONTAINER:-plexaridb-dev}}"

# Number of sales reps reporting to Alice. Kept small and fixed so the manager
# chain is depth-2 (Alice -> rep) and every account maps to an Alice report.
REPS=20

# ID base offsets keep generated rows clear of the demo schema's built-in
# sanity rows (employees 1-5, customers 101-103, accounts 1001-1003, ...).
# Alice is intentionally employee 1 (the schema already seeds her there);
# we delete the seed rows first to start from a clean, known state.

psql() { docker exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 -U postgres -d "$DB" "$@"; }

echo "  loading demo data: customers=$CUSTOMERS reps=$REPS"

psql >/dev/null <<SQL
-- Clean any prior load / built-in sanity rows, children first.
TRUNCATE finance.payout_lines, finance.payouts, finance.refunds,
         finance.payments, finance.payment_methods,
         support.sessions, support.escalations, support.ticket_comments,
         support.ticket_tags, support.tickets, support.queues,
         sales.invoices, sales.order_items, sales.orders,
         sales.accounts, sales.products, sales.customers,
         hr.org_events, hr.assignments, hr.roles, hr.employees, hr.departments
    RESTART IDENTITY CASCADE;

-- hr ----------------------------------------------------------------------
INSERT INTO hr.departments (id, name) VALUES (1, 'Sales');

-- Alice is the root manager.
INSERT INTO hr.employees (id, name, email, department_id, manager_id)
VALUES (1, 'Alice Rivera', 'alice@co', 1, NULL);

-- REPS reps report directly to Alice (ids 2 .. REPS+1).
INSERT INTO hr.employees (id, name, email, department_id, manager_id)
SELECT g, 'Rep ' || g, 'rep' || g || '@co', 1, 1
FROM generate_series(2, ${REPS} + 1) g;

-- sales -------------------------------------------------------------------
INSERT INTO sales.customers (id, name, tier)
SELECT g, 'Customer ' || g, 'pro'
FROM generate_series(1, ${CUSTOMERS}) g;

-- One account per customer; rep round-robins over Alice's reports.
INSERT INTO sales.accounts (id, customer_id, rep_id, opened_at, annual_value)
SELECT g, g, 2 + (g % ${REPS}), DATE '2025-01-01', 10000
FROM generate_series(1, ${CUSTOMERS}) g;

-- One order per customer's account.
INSERT INTO sales.orders (id, account_id, placed_at, status, total)
SELECT g, g, NOW() - INTERVAL '10 days', 'placed', 100.00
FROM generate_series(1, ${CUSTOMERS}) g;

-- support -----------------------------------------------------------------
INSERT INTO support.queues (id, name) VALUES (1, 'General');

-- One ticket per customer, opened in the last 30 days (within window).
INSERT INTO support.tickets (id, customer_id, queue_id, opened_at, status, severity, subject)
SELECT g, g, 1, NOW() - INTERVAL '5 days', 'open', 3, 'help'
FROM generate_series(1, ${CUSTOMERS}) g;

-- finance -----------------------------------------------------------------
-- One captured payment per order.
INSERT INTO finance.payments (id, order_id, amount, processed_at, status)
SELECT g, g, 100.00, NOW() - INTERVAL '9 days', 'captured'
FROM generate_series(1, ${CUSTOMERS}) g;

-- A refund on every 5th payment.
INSERT INTO finance.refunds (id, payment_id, amount, issued_at, reason)
SELECT g, g, 25.00, NOW() - INTERVAL '2 days', 'goodwill'
FROM generate_series(1, ${CUSTOMERS}) g
WHERE g % 5 = 0;

ANALYZE;
SQL

# Report what landed, as a sanity check echoed into the bench log.
psql -tA <<SQL
SELECT '  loaded: '
     || (SELECT count(*) FROM sales.customers) || ' customers, '
     || (SELECT count(*) FROM hr.employees)    || ' employees, '
     || (SELECT count(*) FROM support.tickets) || ' tickets, '
     || (SELECT count(*) FROM finance.refunds) || ' refunds';
SQL
