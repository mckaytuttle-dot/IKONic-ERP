# IKONic Mountain Operations ERP

Responsive ski retail, distribution, and light manufacturing class demo.

## First run

Open the Site and use the ERP immediately. The default class demo has no login or role restrictions. Changes are saved in the browser's local storage, so use the same browser to continue a demo session. In Settings, choose **Connect shared database** to switch to Supabase mode and sign in. Switch back to demo mode from Settings at any time.

## Demo data and workflows

The app includes 34 barcoded items, five BOM parents, three inventory locations, six suppliers, twelve fictional customers, and twelve months of seasonal sample sales history generated in the browser. It supports POS with receipt printing, scan-to-add and scan-to-receive, location adjustments and transfers, multi-item sales orders, fulfillment, returns/exchanges, BOM production, supplier POs and scorecards, MRP, finance, reports, and customer pickup. Inventory, sales orders, and purchase orders export as CSV files that open in Excel.

The included `sql/schema.sql` defines the Supabase tables, row-level security policies, and transaction functions. For an existing project, run `sql/migration_shared_transactions.sql` in the Supabase SQL Editor before using the updated shared sales, order lifecycle, PO creation, or partial-receipt workflows; it also adds indexes for the most frequent stock, order, and activity queries. Shared mode now batches realtime notifications into one refresh, avoids overlapping full refreshes, and keeps a one-read inventory cache. Sales, fulfillment, returns, PO receipts, and pickup reservations are committed by Supabase as transactions. A PO appears as inbound inventory when placed; on-hand stock increases only when quantities are received. The Inventory tab now shows both values separately. `sql/recent_activity_with_accounts.sql` is an optional activity query that includes the acting account email where available. In shared-database mode, users need an account whose `profiles.role` is `admin`, `manager`, or `staff` to write ERP records; new accounts default to `customer`. The `docs/` folder is the GitHub Pages version with relative asset paths and includes the current schema download. Upload both `docs/` and `dist/` when keeping both GitHub Pages and Sites copies current. `dist/` remains the Sites deployment folder. Product descriptions are AI-written and the product tiles use illustrative category icons.
