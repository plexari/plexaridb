#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# ============================================================================
# Demo Schema Synthetic Loader
#
# Populates the 4-schema `company` demo with realistic data at the requested
# scale. The shape is:
#
#   hr.employees:       ~5% of customers, tree-structured managerial chain
#                       with Alice Rivera at the root
#   sales.customers:    N rows (scale parameter)
#   sales.accounts:     1 per customer (all customers have at least one)
#   sales.orders:       3 per customer average (Poisson-ish)
#   sales.order_items:  2-6 lines per order (composite key stress)
#   sales.products:     1000 (constant, catalogue-style)
#   support.tickets:    1 per customer in last 30 days (the "recent window")
#   support.ticket_comments: 3-5 per ticket
#   finance.payments:   1 per order (captured status)
#   finance.refunds:    5% of payments
#   finance.payouts:    1 per employee per month for last 6 months
#   hr.departments:     3 (constant; Eng/Sales/Support)
#
# Usage:
#   ./bench/demo_schema_load.sh <db> <customers>
#   e.g. ./bench/demo_schema_load.sh bench_vg 100000
# ============================================================================
set -e
DB="${1:?usage: demo_schema_load.sh <db> <customers>}"
CUSTOMERS="${2:?usage: demo_schema_load.sh <db> <customers>}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"

EMPLOYEES=$(( CUSTOMERS / 20 ))   # ~5%
if (( EMPLOYEES < 10 )); then EMPLOYEES=10; fi

echo "=== Loading demo schema @ customers=$CUSTOMERS, employees=$EMPLOYEES ==="

docker exec -i "$CONTAINER" psql -U postgres -d "$DB" -v ON_ERROR_STOP=1 <<SQL
-- Disable triggers during bulk load (speeds up 100M-row loads)
SET session_replication_role = replica;

-- Clear any prior data
TRUNCATE
    finance.payout_lines, finance.payouts, finance.refunds, finance.payments,
    finance.payment_methods, finance.expense_categories,
    support.ticket_comments, support.ticket_tags, support.sessions,
    support.escalations, support.tickets, support.queues,
    sales.invoices, sales.order_items, sales.orders,
    sales.accounts, sales.products, sales.customers,
    hr.org_events, hr.assignments, hr.roles,
    hr.employees, hr.departments
    RESTART IDENTITY CASCADE;

-- ============================================================================
-- hr.departments (3 fixed)
-- ============================================================================
INSERT INTO hr.departments (id, name, budget) VALUES
    (1, 'Engineering', 5000000),
    (2, 'Sales',       3000000),
    (3, 'Support',     2000000);

-- ============================================================================
-- hr.employees — tree with Alice Rivera at root
-- Every 5th employee becomes a manager for the next 5. Alice is id=1.
-- ============================================================================
WITH emp_nums AS (
    SELECT generate_series(1, $EMPLOYEES) AS id
)
INSERT INTO hr.employees (id, name, email, department_id, manager_id, hire_date, salary)
SELECT
    id,
    CASE WHEN id = 1 THEN 'Alice Rivera'
         ELSE 'Employee ' || id END,
    'e' || id || '@co.com',
    ((id - 1) % 3) + 1,                -- distribute across 3 departments
    CASE WHEN id = 1 THEN NULL         -- Alice has no manager
         WHEN id <= 5 THEN 1            -- first 5 report to Alice
         ELSE ((id / 5) + 1)            -- everyone else under their bucket lead
    END,
    DATE '2020-01-01' + (id % 1000) * INTERVAL '1 day',
    80000 + (id % 50000)
FROM emp_nums;

-- ============================================================================
-- hr.roles + hr.assignments (composite key stress)
-- ============================================================================
INSERT INTO hr.roles (id, title, level) VALUES
    (1, 'IC1', 1), (2, 'IC2', 2), (3, 'IC3', 3),
    (4, 'M1', 4),  (5, 'M2', 5),  (6, 'VP', 6);

INSERT INTO hr.assignments (employee_id, role_id, assigned_at, is_primary)
SELECT
    id,
    1 + (id % 6),
    DATE '2023-01-01' + (id % 365) * INTERVAL '1 day',
    true
FROM hr.employees;

-- ============================================================================
-- sales.customers
-- ============================================================================
WITH cust AS (SELECT generate_series(1, $CUSTOMERS) AS id)
INSERT INTO sales.customers (id, name, industry, signup_date, tier)
SELECT
    id,
    'Customer ' || id,
    (ARRAY['tech','finance','retail','health','gov'])[1 + (id % 5)],
    DATE '2022-01-01' + (id % 900) * INTERVAL '1 day',
    (ARRAY['free','starter','pro','enterprise'])[1 + (id % 4)]
FROM cust;

-- ============================================================================
-- sales.accounts — 1 per customer, rep_id cycles over employees
-- ============================================================================
INSERT INTO sales.accounts (id, customer_id, rep_id, opened_at, annual_value)
SELECT
    id,
    id,
    1 + ((id - 1) % $EMPLOYEES),        -- rep rotates through all employees
    DATE '2022-06-01' + (id % 500) * INTERVAL '1 day',
    CASE (id % 4)
        WHEN 0 THEN 5000
        WHEN 1 THEN 25000
        WHEN 2 THEN 100000
        ELSE 250000
    END
FROM sales.customers;

-- ============================================================================
-- sales.products (1000 fixed catalogue)
-- ============================================================================
INSERT INTO sales.products (id, sku, name, price, category)
SELECT
    id,
    'SKU-' || lpad(id::text, 6, '0'),
    'Product ' || id,
    (id % 500 + 10)::numeric(10,2),
    (ARRAY['software','hardware','service','bundle'])[1 + (id % 4)]
FROM generate_series(1, 1000) AS id;

-- ============================================================================
-- sales.orders — 3 per customer on average
-- ============================================================================
WITH order_cnt AS (
    SELECT id AS account_id, 1 + (id % 5) AS n FROM sales.accounts
)
INSERT INTO sales.orders (id, account_id, placed_at, status, total)
SELECT
    row_number() OVER () AS id,
    oc.account_id,
    NOW() - (random() * INTERVAL '180 days'),
    (ARRAY['placed','fulfilled','cancelled'])[1 + (i % 3)],
    (100 + (i % 5000))::numeric(12,2)
FROM order_cnt oc, generate_series(1, oc.n) AS i;

-- ============================================================================
-- sales.order_items — 2-6 lines per order (composite key)
-- ============================================================================
INSERT INTO sales.order_items (order_id, line_no, product_id, qty, unit_price)
SELECT
    o.id AS order_id,
    line_no,
    1 + ((o.id + line_no) % 1000) AS product_id,
    1 + (line_no % 5) AS qty,
    (o.total / (6 - (o.id % 4)))::numeric(10,2) AS unit_price
FROM sales.orders o,
     generate_series(1, 2 + (o.id % 5)) AS line_no;

-- ============================================================================
-- support.queues (2 fixed)
-- ============================================================================
INSERT INTO support.queues (id, name, priority) VALUES
    (1, 'P1', 10), (2, 'P2', 5);

-- ============================================================================
-- support.tickets — 1 per customer in last 30 days
-- ============================================================================
INSERT INTO support.tickets (id, customer_id, agent_id, queue_id, opened_at,
                             closed_at, status, severity, subject)
SELECT
    id,
    id,
    1 + ((id - 1) % $EMPLOYEES),
    1 + (id % 2),
    NOW() - (random() * INTERVAL '30 days'),
    CASE WHEN id % 3 = 0 THEN NOW() - (random() * INTERVAL '25 days') ELSE NULL END,
    CASE WHEN id % 3 = 0 THEN 'closed' ELSE 'open' END,
    1 + (id % 3),
    'Subject ' || id
FROM sales.customers;

-- ============================================================================
-- finance.payment_methods — 1 per customer
-- ============================================================================
INSERT INTO finance.payment_methods (id, customer_id, kind, last4)
SELECT id, id,
    (ARRAY['card','ach','wire'])[1 + (id % 3)],
    lpad((id % 10000)::text, 4, '0')
FROM sales.customers;

-- ============================================================================
-- finance.payments — 1 per order, mostly captured
-- ============================================================================
INSERT INTO finance.payments (id, order_id, method_id, processed_by, amount,
                              processed_at, status)
SELECT
    o.id, o.id,
    a.customer_id,
    1 + ((o.id - 1) % $EMPLOYEES),
    o.total,
    o.placed_at + INTERVAL '1 hour',
    CASE WHEN o.status = 'cancelled' THEN 'voided'
         WHEN o.id % 20 = 0 THEN 'failed'
         ELSE 'captured' END
FROM sales.orders o
JOIN sales.accounts a ON a.id = o.account_id;

-- ============================================================================
-- finance.refunds — 5% of captured payments
-- ============================================================================
INSERT INTO finance.refunds (id, payment_id, issued_by, amount, issued_at, reason)
SELECT
    p.id, p.id,
    1 + ((p.id - 1) % $EMPLOYEES),
    p.amount * 0.5,
    p.processed_at + INTERVAL '3 days',
    'Customer request'
FROM finance.payments p
WHERE p.status = 'captured' AND p.id % 20 = 0;

-- ============================================================================
-- finance.expense_categories (5 fixed with parent chain)
-- ============================================================================
INSERT INTO finance.expense_categories (id, name, parent_id) VALUES
    (1, 'Operations',  NULL),
    (2, 'Payroll',     1),
    (3, 'Engineering', 1),
    (4, 'Marketing',   1),
    (5, 'Sales',       1);

-- ============================================================================
-- finance.payouts — 1 per employee per month for 6 months
-- ============================================================================
INSERT INTO finance.payouts (id, employee_id, pay_period_end, gross_amount, net_amount)
SELECT
    row_number() OVER () AS id,
    e.id,
    (DATE '2026-04-01' - (month_offset * INTERVAL '1 month'))::date,
    e.salary / 12,
    (e.salary / 12) * 0.72
FROM hr.employees e, generate_series(0, 5) AS month_offset;

-- ============================================================================
-- finance.payout_lines — 2-3 lines per payout (composite key)
-- ============================================================================
INSERT INTO finance.payout_lines (payout_id, seq, category_id, amount)
SELECT
    po.id AS payout_id,
    seq,
    1 + (seq % 5) AS category_id,
    po.net_amount / (3.0 - (seq::float * 0.3))
FROM finance.payouts po,
     generate_series(1, 2 + (po.id % 2)) AS seq;

-- Re-enable triggers
SET session_replication_role = DEFAULT;

-- Summary
\echo === Row counts ===
SELECT 'hr.employees'   AS tbl, count(*) FROM hr.employees
UNION ALL SELECT 'sales.customers', count(*) FROM sales.customers
UNION ALL SELECT 'sales.accounts',  count(*) FROM sales.accounts
UNION ALL SELECT 'sales.orders',    count(*) FROM sales.orders
UNION ALL SELECT 'sales.order_items', count(*) FROM sales.order_items
UNION ALL SELECT 'support.tickets', count(*) FROM support.tickets
UNION ALL SELECT 'finance.payments', count(*) FROM finance.payments
UNION ALL SELECT 'finance.refunds', count(*) FROM finance.refunds
UNION ALL SELECT 'finance.payouts', count(*) FROM finance.payouts;

ANALYZE;
SQL
