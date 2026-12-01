# IKONic Mountain Operations ERP

Responsive ski retail, distribution, and light manufacturing class demo.

## First run

Open the Site and use the ERP immediately. The default class demo has no login or role restrictions. Changes are saved in the browser's local storage, so use the same browser to continue a demo session. In Settings, choose **Connect shared database** to switch to Supabase mode and sign in. Switch back to demo mode from Settings at any time.

## Demo data and workflows

The app includes 34 barcoded items, five BOM parents, three inventory locations, six suppliers, twelve fictional customers, and twelve months of seasonal sample sales history generated in the browser. It supports POS with receipt printing, scan-to-add and scan-to-receive, location adjustments and transfers, multi-item sales orders, fulfillment, returns/exchanges, BOM production, supplier POs and scorecards, MRP, finance, reports, and customer pickup. Inventory, sales orders, and purchase orders export as CSV files that open in Excel.

The included `sql/schema.sql` defines the Supabase tables, row-level security policies, and transaction functions. For an existing project, run `sql/migration_shared_transactions.sql` in the Supabase SQL Editor before using the shared sales, order lifecycle, or partial-receipt workflows. Run `sql/migration_large_transactions.sql` to allow inventory to go negative and cap individual item quantities at 5,000 across POS sales, sales orders, pickup, and fulfillment. Realtime changes are debounced so bursts from multiple staff cause one refresh instead of overlapping full reloads. Third-party scripts no longer block the workspace from rendering. `sql/recent_activity_with_accounts.sql` is an optional activity query that includes the acting account email where available. In shared-database mode, users need an account whose `profiles.role` is `admin`, `manager`, or `staff` to write ERP records; new accounts default to `customer`. The `docs/` folder is the GitHub Pages version with relative asset paths and includes the current schema download. Upload both `docs/` and `dist/` when keeping both GitHub Pages and Sites copies current. `dist/` remains the Sites deployment folder. Product descriptions are AI-written and the product tiles use illustrative category icons.
