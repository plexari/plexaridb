-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- PlexariDB demo schema "company": a cross-schema CRM/ERP database
--
-- Four schemas hold 23 tables and one view, joined by 33 foreign keys,
-- several of which cross schemas.  The shape is the kind of database an
-- mapped graph is registered over: tables in several schemas, composite
-- primary keys, self-referencing keys and a view.  This test creates the
-- schema and fills it with a few rows; it registers no graph.
--
-- Schema layout:
--   sales.*    — customers, accounts, products, orders, invoices, rep mapping
--   support.*  — tickets, agents, sessions, escalations, ticket tags
--   hr.*       — employees, departments, managers, roles, assignments
--   finance.*  — payments, refunds, payouts, expense categories, revenue views
--
-- Foreign keys (FKs) that join the schemas, among others:
--   support.tickets.customer_id   -> sales.customers(id)
--   support.tickets.agent_id      -> hr.employees(id)     [cross-schema]
--   sales.accounts.rep_id         -> hr.employees(id)     [cross-schema]
--   finance.payments.order_id     -> sales.orders(id)     [cross-schema]
--   finance.payments.processed_by -> hr.employees(id)     [cross-schema]
--   hr.assignments.employee_id    -> hr.employees(id)     [same schema]
--
-- Tables with a composite primary key (PK):
--   sales.order_items (order_id, line_no) composite PK
--   hr.assignments   (employee_id, role_id, assigned_at) composite PK
--   finance.payout_lines (payout_id, seq) composite PK
--
-- bench/demo_schema_load.sh fills the same schema at a chosen number of
-- customers.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS sales;
CREATE SCHEMA IF NOT EXISTS support;
CREATE SCHEMA IF NOT EXISTS hr;
CREATE SCHEMA IF NOT EXISTS finance;

-- ----------------------------------------------------------------------------
-- hr schema (load first; others depend on hr.employees)
-- ----------------------------------------------------------------------------
CREATE TABLE hr.departments (
    id          INTEGER PRIMARY KEY,
    name        TEXT NOT NULL,
    budget      NUMERIC(12,2),
    parent_id   INTEGER REFERENCES hr.departments(id)   -- self-referential
);

CREATE TABLE hr.employees (
    id              INTEGER PRIMARY KEY,
    name            TEXT NOT NULL,
    email           TEXT UNIQUE,
    department_id   INTEGER REFERENCES hr.departments(id),
    manager_id      INTEGER REFERENCES hr.employees(id),  -- self-referential
    hire_date       DATE,
    salary          NUMERIC(10,2)
);

CREATE TABLE hr.roles (
    id          INTEGER PRIMARY KEY,
    title       TEXT NOT NULL,
    level       INTEGER                                  -- IC1, IC2, M1, M2 ...
);

-- A composite PK whose columns are also FKs
CREATE TABLE hr.assignments (
    employee_id   INTEGER NOT NULL REFERENCES hr.employees(id),
    role_id       INTEGER NOT NULL REFERENCES hr.roles(id),
    assigned_at   DATE    NOT NULL,
    is_primary    BOOLEAN DEFAULT false,
    PRIMARY KEY (employee_id, role_id, assigned_at)
);

CREATE TABLE hr.org_events (
    id          BIGSERIAL PRIMARY KEY,
    employee_id INTEGER REFERENCES hr.employees(id),
    event_type  TEXT NOT NULL,
    payload     JSONB,
    occurred_at TIMESTAMPTZ DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- sales schema
-- ----------------------------------------------------------------------------
CREATE TABLE sales.customers (
    id             INTEGER PRIMARY KEY,
    name           TEXT NOT NULL,
    industry       TEXT,
    signup_date    DATE,
    tier           TEXT CHECK (tier IN ('free','starter','pro','enterprise'))
);

CREATE TABLE sales.accounts (
    id             INTEGER PRIMARY KEY,
    customer_id    INTEGER NOT NULL REFERENCES sales.customers(id),
    rep_id         INTEGER REFERENCES hr.employees(id),   -- cross-schema FK
    opened_at      DATE,
    annual_value   NUMERIC(12,2)
);

CREATE TABLE sales.products (
    id             INTEGER PRIMARY KEY,
    sku            TEXT UNIQUE NOT NULL,
    name           TEXT,
    price          NUMERIC(10,2),
    category       TEXT
);

CREATE TABLE sales.orders (
    id             INTEGER PRIMARY KEY,
    account_id     INTEGER NOT NULL REFERENCES sales.accounts(id),
    placed_at      TIMESTAMPTZ DEFAULT NOW(),
    status         TEXT,
    total          NUMERIC(12,2)
);

-- A composite PK
CREATE TABLE sales.order_items (
    order_id       INTEGER NOT NULL REFERENCES sales.orders(id),
    line_no        INTEGER NOT NULL,
    product_id     INTEGER NOT NULL REFERENCES sales.products(id),
    qty            INTEGER NOT NULL,
    unit_price     NUMERIC(10,2),
    PRIMARY KEY (order_id, line_no)
);

CREATE TABLE sales.invoices (
    id             INTEGER PRIMARY KEY,
    order_id       INTEGER UNIQUE NOT NULL REFERENCES sales.orders(id),
    issued_at      DATE,
    due_date       DATE,
    amount_due     NUMERIC(12,2)
);

-- ----------------------------------------------------------------------------
-- support schema
-- ----------------------------------------------------------------------------
CREATE TABLE support.queues (
    id          INTEGER PRIMARY KEY,
    name        TEXT NOT NULL,
    priority    INTEGER DEFAULT 0
);

CREATE TABLE support.tickets (
    id             BIGINT PRIMARY KEY,
    customer_id    INTEGER NOT NULL REFERENCES sales.customers(id),  -- cross-schema
    agent_id       INTEGER REFERENCES hr.employees(id),              -- cross-schema
    queue_id       INTEGER REFERENCES support.queues(id),
    opened_at      TIMESTAMPTZ DEFAULT NOW(),
    closed_at      TIMESTAMPTZ,
    status         TEXT,
    severity       INTEGER,
    subject        TEXT
);

CREATE TABLE support.ticket_tags (
    ticket_id      BIGINT NOT NULL REFERENCES support.tickets(id),
    tag            TEXT NOT NULL,
    PRIMARY KEY (ticket_id, tag)
);

CREATE TABLE support.ticket_comments (
    id             BIGSERIAL PRIMARY KEY,
    ticket_id      BIGINT NOT NULL REFERENCES support.tickets(id),
    author_id      INTEGER REFERENCES hr.employees(id),              -- cross-schema
    posted_at      TIMESTAMPTZ DEFAULT NOW(),
    body           TEXT
);

CREATE TABLE support.escalations (
    id             BIGSERIAL PRIMARY KEY,
    ticket_id      BIGINT NOT NULL REFERENCES support.tickets(id),
    from_agent     INTEGER REFERENCES hr.employees(id),
    to_agent       INTEGER REFERENCES hr.employees(id),
    escalated_at   TIMESTAMPTZ DEFAULT NOW(),
    reason         TEXT
);

CREATE TABLE support.sessions (
    id             BIGSERIAL PRIMARY KEY,
    ticket_id      BIGINT REFERENCES support.tickets(id),
    customer_id    INTEGER NOT NULL REFERENCES sales.customers(id),  -- cross-schema
    started_at     TIMESTAMPTZ DEFAULT NOW(),
    ended_at       TIMESTAMPTZ,
    channel        TEXT
);

-- ----------------------------------------------------------------------------
-- finance schema
-- ----------------------------------------------------------------------------
CREATE TABLE finance.payment_methods (
    id              INTEGER PRIMARY KEY,
    customer_id     INTEGER NOT NULL REFERENCES sales.customers(id),  -- cross-schema
    kind            TEXT,
    last4           TEXT
);

CREATE TABLE finance.payments (
    id              BIGINT PRIMARY KEY,
    order_id        INTEGER NOT NULL REFERENCES sales.orders(id),     -- cross-schema
    method_id       INTEGER REFERENCES finance.payment_methods(id),
    processed_by    INTEGER REFERENCES hr.employees(id),              -- cross-schema
    amount          NUMERIC(12,2),
    processed_at    TIMESTAMPTZ DEFAULT NOW(),
    status          TEXT
);

CREATE TABLE finance.refunds (
    id              BIGINT PRIMARY KEY,
    payment_id      BIGINT NOT NULL REFERENCES finance.payments(id),
    issued_by       INTEGER REFERENCES hr.employees(id),              -- cross-schema
    amount          NUMERIC(12,2),
    issued_at       TIMESTAMPTZ DEFAULT NOW(),
    reason          TEXT
);

CREATE TABLE finance.expense_categories (
    id              INTEGER PRIMARY KEY,
    name            TEXT NOT NULL,
    parent_id       INTEGER REFERENCES finance.expense_categories(id)  -- self-ref
);

CREATE TABLE finance.payouts (
    id              BIGINT PRIMARY KEY,
    employee_id     INTEGER NOT NULL REFERENCES hr.employees(id),     -- cross-schema
    pay_period_end  DATE,
    gross_amount    NUMERIC(12,2),
    net_amount      NUMERIC(12,2)
);

-- A composite PK
CREATE TABLE finance.payout_lines (
    payout_id       BIGINT NOT NULL REFERENCES finance.payouts(id),
    seq             INTEGER NOT NULL,
    category_id     INTEGER NOT NULL REFERENCES finance.expense_categories(id),
    amount          NUMERIC(12,2),
    PRIMARY KEY (payout_id, seq)
);

-- A view, which a graph can read like a table
CREATE OR REPLACE VIEW finance.customer_revenue AS
SELECT c.id AS customer_id,
       sum(p.amount) AS total_revenue
FROM sales.customers c
JOIN sales.accounts a ON a.customer_id = c.id
JOIN sales.orders o ON o.account_id = a.id
JOIN finance.payments p ON p.order_id = o.id
WHERE p.status = 'captured'
GROUP BY c.id;

-- ----------------------------------------------------------------------------
-- A few rows: 3 departments, 5 employees, 3 customers and their accounts,
-- 2 orders and 2 tickets (bench/demo_schema_load.sh loads more)
-- ----------------------------------------------------------------------------
INSERT INTO hr.departments (id, name) VALUES
    (1, 'Engineering'),
    (2, 'Sales'),
    (3, 'Support');

INSERT INTO hr.employees (id, name, email, department_id, manager_id) VALUES
    (1, 'Alice Rivera',    'alice@co',   2, NULL),
    (2, 'Ben Okafor',      'ben@co',     2, 1),
    (3, 'Carmen Silva',    'carmen@co',  3, NULL),
    (4, 'Dan Lee',         'dan@co',     3, 3),
    (5, 'Evelyn Park',     'evelyn@co',  1, NULL);

INSERT INTO sales.customers (id, name, tier) VALUES
    (101, 'Acme Corp',     'enterprise'),
    (102, 'BetaSoft',      'pro'),
    (103, 'Gamma Inc',     'starter');

INSERT INTO sales.accounts (id, customer_id, rep_id, annual_value) VALUES
    (1001, 101, 1, 250000),    -- Acme -> Alice
    (1002, 102, 2, 40000),     -- BetaSoft -> Ben
    (1003, 103, 2, 5000);      -- Gamma -> Ben

INSERT INTO sales.orders (id, account_id, total) VALUES
    (5001, 1001, 100000),
    (5002, 1002, 10000);

INSERT INTO support.queues (id, name) VALUES (1, 'P1'), (2, 'P2');

INSERT INTO support.tickets (id, customer_id, agent_id, queue_id, status, severity, subject) VALUES
    (9001, 101, 3, 1, 'closed', 1, 'Production outage'),
    (9002, 102, 4, 2, 'open',   3, 'Feature request');

-- ============================================================================
-- What the schema is shaped to exercise (this test checks none of it)
-- ============================================================================
--
--   pdb_mapped_graph_auto_register('company', ARRAY['sales','support','hr','finance'])
--   reading every table and FK of the four schemas in one call.
--
--   The composite PKs on hr.assignments, sales.order_items and
--   finance.payout_lines registering as node keys.
--
--   finance.customer_revenue, a view, registering as a read-only node
--   source.
--
--   The self-referencing FKs (hr.employees.manager_id,
--   hr.departments.parent_id, finance.expense_categories.parent_id)
--   giving an edge type whose two ends are the same table.
--
--   A query that crosses all four schemas in five hops: "For customers
--   whose sales rep's manager is Alice, show every support ticket in the
--   last 30 days and the total refunded amount per ticket."
-- ============================================================================
