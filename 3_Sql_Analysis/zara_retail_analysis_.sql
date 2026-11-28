-- =================================================================================================
-- ZARA RETAIL ANALYTICS - SQL SOLUTIONS (MySQL 8.0+, database: zara_retail)
-- =================================================================================================
-- PURPOSE
--   Clean the raw Zara tables, build one analysis-ready fact table (fact_sales) and answer 12 business
--   questions on data quality, margin, markdowns, sale phases, trends, product mix and returns.
--
-- IMPORTANT NOTE ON "INSIGHTS"
--   The database itself was not available when this file was annotated, so no query could be executed.
--   Insights below come from (a) reading what each query does and where it can mislead, and (b) cross-checks
--   against the figures printed on the Power BI dashboard (Zara_Capstone). Lines tagged "CROSS-CHECK" give a
--   dashboard number the query output should match. Lines tagged "READ THE OUTPUT" tell the reader what to
--   look for. Paste the real result grids back in to replace these with confirmed numbers.
--   NO SQL STATEMENT HAS BEEN CHANGED - only comment lines (starting with "-- ") were added.
--
-- DATA MODEL (raw tables -> objects built in this file)
--   transactions  (invoice lines: sale or return, with discount, currency, store, employee, customer)
--   products / customers / stores / employees / discounts (calendar of markdown events)
--   exchange_rates ........ static currency -> USD rates (USD 1.00, EUR 1.08, GBP 1.27, CNY 0.14)
--   sub_cost_median ....... median production cost per sub-category (used to repair bad costs)
--   v_products ............ products + cleaned cost in EUR (cost_eur_clean)
--   v_stores .............. stores + English country name (country_en)
--   fact_sales ............ one row per invoice line with net_usd, cost_usd, signed_qty (core table)
--   phase_pairs ........... discount calendar expanded to season / phase / country (used by Q6)
--
-- RUN ORDER
--   1) set-up and cleaning  2) views  3) fact_sales  4) phase_pairs  5) Q1 ... Q12
--
-- KEY CONVENTIONS USED BY EVERY QUERY
--   net_usd  = Line_Total x rate_to_usd. Returns carry a NEGATIVE Line_Total, so SUM(net_usd) is already NET of returns.
--   signed_qty = +quantity for sales, -quantity for returns, so SUM(signed_qty) is net units.
--   cost_usd = signed_qty x cleaned EUR cost x 1.08 (EUR->USD). Returned goods therefore REDUCE cost (assumed restocked).
--   Gross margin = net_usd - cost_usd. Markdown line = discount > 0.
-- -------------------------------------------------------------------------------------------------
CREATE TABLE exchange_rates (currency CHAR(3) PRIMARY KEY, rate_to_usd DOUBLE);

-- >>> Seed rates (first version)
--     Four fixed rates, one per transaction currency. A single static rate is applied to the whole period (2023-2025),
--     so FX movements are ignored. The table is dropped and rebuilt later with a DECIMAL type (see below).
INSERT INTO exchange_rates VALUES ('USD',1.00),('EUR',1.08),('GBP',1.27),('CNY',0.14);

-- =================================================================================================
-- STEP 1 - CLEAN PRODUCT COSTS: MEDIAN COST PER SUB-CATEGORY
-- =================================================================================================
-- WHY: some Production_Cost values look wrong (likely entered x100, e.g. cents instead of euros).
-- MySQL has no MEDIAN(), so the median is built with ROW_NUMBER() and COUNT() windows per sub-category:
--   rn = rank of the product by cost, n = number of products. The middle row(s) are FLOOR((n+1)/2) and
--   CEIL((n+1)/2); AVG() of those gives the median (one row if n is odd, two rows averaged if n is even).
-- The median is used instead of the mean because the faulty values would drag an average upwards.
-- -------------------------------------------------------------------------------------------------
CREATE TABLE sub_cost_median AS
SELECT Sub_Category, AVG(Production_Cost) AS median_cost FROM (
  SELECT Sub_Category, Production_Cost,
         ROW_NUMBER() OVER(PARTITION BY Sub_Category ORDER BY Production_Cost)AS rn,
         COUNT(*)     OVER (PARTITION BY Sub_Category) AS n
  FROM products) x
WHERE rn IN (FLOOR((n+1)/2), CEIL((n+1)/2))
GROUP BY Sub_Category;

-- >>> v_products (first draft)
--     Rule: if a product costs more than 8x its sub-category median, treat it as a x100 error and divide by 100.
--     cost_eur_clean is the repaired cost. This view is REPLACED further down by a fuller version.
CREATE OR REPLACE VIEW v_products AS
SELECT p.*, 
CASE WHEN p.Production_Cost > 8*m.median_cost THEN p.Production_Cost/100 ELSE p.Production_Cost END AS cost_eur_clean
FROM products p 
JOIN sub_cost_median m 
ON m.Sub_Category = p.Sub_Category;

-- =================================================================================================
-- STEP 2 - FIX COLUMN TYPES AND ADD KEYS / INDEXES
-- =================================================================================================
-- The tables were imported as text, so every column is converted to its proper type.
-- sql_mode: STRICT_TRANS_TABLES is switched off for this session so ALTER ... MODIFY does not fail on dirty values.
-- RISK: in non-strict mode a value that cannot be converted becomes 0 or NULL with only a warning.
--   -> run SHOW WARNINGS after the ALTERs and compare row counts / null counts before and after.
-- -------------------------------------------------------------------------------------------------
SET SESSION sql_mode = REPLACE(@@sql_mode,'STRICT_TRANS_TABLES','');

-- >>> transactions
--     Types set for IDs, prices, quantities and totals; `Date` renamed to txn_date (DATETIME, avoids the reserved word).
--     Indexes on date, store, product, customer, employee and invoice speed up the joins and GROUP BYs used later.
--     No primary key is added: (Invoice_ID, Line) would be the natural key but uniqueness has not been proven.
ALTER TABLE transactions
  MODIFY Invoice_ID VARCHAR(30),
  MODIFY Line INT,
  MODIFY Customer_ID INT,
  MODIFY Product_ID INT,
  MODIFY Size VARCHAR(12),
  MODIFY Color VARCHAR(30),
  MODIFY Unit_Price DOUBLE,
  MODIFY Quantity INT,
  CHANGE COLUMN `Date` txn_date DATETIME,
  MODIFY Discount DOUBLE,
  MODIFY Line_Total DOUBLE,
  MODIFY Store_ID INT,
  MODIFY Employee_ID INT,
  MODIFY Currency CHAR(3),
  MODIFY Transaction_Type VARCHAR(10),
  MODIFY Payment_Method VARCHAR(20),
  MODIFY Invoice_Total DOUBLE,
  ADD INDEX ix_tx_date (txn_date),
  ADD INDEX ix_tx_store (Store_ID),
  ADD INDEX ix_tx_prod (Product_ID),
  ADD INDEX ix_tx_cust (Customer_ID),
  ADD INDEX ix_tx_emp (Employee_ID),
  ADD INDEX ix_tx_inv (Invoice_ID);

-- >>> Check
--     Confirms the new data types and indexes were applied. READ THE OUTPUT: txn_date should be DATETIME, money columns DOUBLE.
DESCRIBE transactions;

-- >>> discounts (calendar of markdown events)
--     `Start`/`End` renamed to start_date/end_date and `Discont` (typo in the source file) to discount_rate.
--     Country is NULL for events that apply everywhere (see phase_pairs).
ALTER TABLE discounts
  CHANGE COLUMN `Start` start_date DATE,
  CHANGE COLUMN `End` end_date DATE,
  CHANGE COLUMN `Discont` discount_rate DOUBLE,
  MODIFY Category VARCHAR(20),
  MODIFY Sub_Category VARCHAR(60),
  MODIFY Country VARCHAR(80);
  
-- >>> products
--     Product_ID becomes the primary key; index on Sub_Category supports the median join. Launch_Date typed as DATE.
  ALTER TABLE products
  MODIFY Product_ID INT,
  MODIFY Category VARCHAR(20),
  MODIFY Sub_Category VARCHAR(60),
  MODIFY Production_Cost DOUBLE,
  MODIFY Launch_Date DATE,
  ADD PRIMARY KEY (Product_ID),
  ADD INDEX ix_p_sub (Sub_Category);

-- >>> customers
--     Customer_ID primary key (fails if duplicates exist - a useful uniqueness test) and Date_Of_Birth typed as DATE.
ALTER TABLE customers
  MODIFY Customer_ID INT,
  MODIFY Date_Of_Birth DATE,
  ADD PRIMARY KEY (Customer_ID);
  
-- >>> stores
--     Store_ID primary key; coordinates typed as DOUBLE (used by the dashboard map).
  ALTER TABLE stores
  MODIFY Store_ID INT,
  MODIFY Country VARCHAR(40),
  MODIFY Number_of_Employees INT,
  MODIFY Latitude DOUBLE,
  MODIFY Longitude DOUBLE,
  ADD PRIMARY KEY (Store_ID);
  
-- >>> employees
--     Employee_ID primary key; Store_ID indexed. Used in Q1 to find staff selling outside their home store.
  ALTER TABLE employees
  MODIFY Employee_ID INT,
  MODIFY Store_ID INT,
  MODIFY Position VARCHAR(40),
  ADD PRIMARY KEY (Employee_ID),
  ADD INDEX ix_e_store (Store_ID);

-- =================================================================================================
-- STEP 3 - REBUILD EXCHANGE RATES, ADD ENGLISH COUNTRY NAMES AND FINAL PRODUCT VIEW
-- =================================================================================================
-- exchange_rates is recreated with DECIMAL(6,4) instead of DOUBLE so currency maths is exact (no floating-point drift).
-- Same four rates as before: USD 1.00, EUR 1.08, GBP 1.27, CNY 0.14.
-- -------------------------------------------------------------------------------------------------
DROP TABLE IF EXISTS exchange_rates;

CREATE TABLE exchange_rates (
    currency CHAR(3) PRIMARY KEY,
    rate_to_usd DECIMAL(6,4)
);

INSERT INTO exchange_rates
VALUES
('USD',1.00),
('EUR',1.08),
('GBP',1.27),
('CNY',0.14);

-- >>> v_stores
--     The stores table mixes languages (Deutschland, España, Chinese name for China). country_en maps them to English
--     so Germany/Spain/China group correctly with the dashboard and with the discounts calendar.
--     INSIGHT: this is a data-quality fix - without it these markets would split into two groups in every country report.
CREATE OR REPLACE VIEW v_stores AS
SELECT
    s.*,
    CASE s.country
        WHEN 'Deutschland' THEN 'Germany'
        WHEN 'España' THEN 'Spain'
        WHEN '中国' THEN 'China'
        ELSE s.country
    END AS country_en
FROM stores s;

-- >>> v_products (final version - replaces the draft above)
--     Adds median_cost and the flag cost_was_fixed (1 = cost divided by 100) so every correction is auditable.
--     The 8x-median threshold is a judgement call: it catches x100 errors but would not catch a smaller error (e.g. x10).
CREATE OR REPLACE VIEW v_products AS
SELECT
    p.*,
    m.median_cost,
    (p.production_cost > 8*m.median_cost) AS cost_was_fixed,
    CASE
        WHEN p.production_cost > 8*m.median_cost
        THEN p.production_cost/100
        ELSE p.production_cost
    END AS cost_eur_clean
FROM products p
JOIN sub_cost_median m
USING (sub_category);

-- >>> Audit of the cost repair
--     Counts products whose cost was auto-corrected. READ THE OUTPUT: a small number is expected; a large number
--     would mean the 8x rule is too aggressive or the median itself is distorted.
SELECT COUNT(*) AS corrected_products
FROM v_products
WHERE cost_was_fixed = 1;

-- =================================================================================================
-- STEP 4 - BUILD fact_sales (ONE ROW PER INVOICE LINE, IN USD)
-- =================================================================================================
-- Joins transactions to exchange_rates, v_stores and v_products and adds the derived measures:
--   net_usd    = Line_Total x rate_to_usd (negative for returns)
--   signed_qty = -quantity for returns, +quantity for sales
--   cost_usd   = signed_qty x cleaned EUR cost x 1.08 (the EUR->USD rate is hard-coded here, same as exchange_rates)
--   txn_day    = DATE(txn_date), store_country = English country of the store
-- CAUTION: all joins are INNER joins. A transaction with an unknown currency, store or product silently disappears.
--   -> compare the row count below with SELECT COUNT(*) FROM transactions.
-- -------------------------------------------------------------------------------------------------
DROP TABLE IF EXISTS fact_sales;

CREATE TABLE fact_sales AS
SELECT
    t.invoice_id,
    t.line,
    t.customer_id,
    t.product_id,
    t.size,
    t.color,
    t.unit_price,
    t.quantity,
    t.txn_date,
    DATE(t.txn_date) AS txn_day,
    t.discount,
    t.line_total,
    t.store_id,
    t.employee_id,
    t.transaction_type,
    t.payment_method,
    t.invoice_total,
    s.country_en AS store_country,
    p.category,
    p.sub_category,
    t.line_total * r.rate_to_usd AS net_usd,
    CASE
        WHEN t.transaction_type = 'Return' THEN -t.quantity
        ELSE t.quantity
    END AS signed_qty,
    (CASE
        WHEN t.transaction_type = 'Return' THEN -t.quantity
        ELSE t.quantity
    END) * p.cost_eur_clean * 1.08 AS cost_usd
FROM transactions t
JOIN exchange_rates r
    ON r.currency = t.currency
JOIN v_stores s
    ON s.store_id = t.store_id
JOIN v_products p
    ON p.product_id = t.product_id;

-- >>> Row-count check
--     Should equal the number of rows in transactions. A lower number means lines were dropped by the joins.
SELECT COUNT(*) AS total_rows
FROM fact_sales;

-- >>> Headline totals
--     CROSS-CHECK: total_net_usd should be close to the dashboard Net Sales of $126.58M. If it differs, suspect FX:
--       this file uses one fixed rate per currency while the Power BI model has its own FX table.
--     READ THE OUTPUT: gross_margin_usd / total_net_usd is the overall margin; compare with the yearly figures in Q2.
SELECT
    COUNT(*) AS total_rows,
    ROUND(SUM(net_usd), 2) AS total_net_usd,
    ROUND(SUM(cost_usd), 2) AS total_cost_usd,
    ROUND(SUM(net_usd) - SUM(cost_usd), 2) AS gross_margin_usd
FROM fact_sales;

-- =================================================================================================
-- STEP 5 - phase_pairs: THE SALE CALENDAR BY SEASON, PHASE AND COUNTRY
-- =================================================================================================
-- The discounts table describes each markdown event in free text. This step turns it into a clean lookup:
--   season  = REGEXP_SUBSTR of the description (e.g. "Winter Sale ...", "Summer Sale ...", "Black Friday 2024")
--   phase   = the digit after "phase" (1, 2, 3 ...), or "BF" for Black Friday which has no phases
--   scope   = the country the event applies to, or "ALL" when Country is NULL
-- The join to stores expands an "ALL" event to every store country, and matches country-specific events with LIKE
-- so a single discount row listing several countries (e.g. US and UK) still matches each of them.
-- CAVEAT: the LIKE compares the discount country with the RAW store country (e.g. Deutschland). That works for
--   US/UK events (English in both tables) but would miss an event written as "Germany" for a German store.
-- -------------------------------------------------------------------------------------------------
DROP TABLE IF EXISTS phase_pairs;
CREATE TABLE phase_pairs AS
SELECT d.season, d.phase, d.start_date, d.end_date, d.category, d.sub_category, d.scope, v.country_en AS store_country
FROM (SELECT DISTINCT REGEXP_SUBSTR(description,'(Winter Sale [0-9-]+|Summer Sale [0-9]+|Black Friday 2024)') AS season,
             COALESCE(RIGHT(REGEXP_SUBSTR(description,'phase [0-9]'),1),'BF') AS phase,
             start_date, end_date, category, sub_category, COALESCE(country,'ALL') AS scope, country
      FROM discounts) d
JOIN (SELECT DISTINCT country AS raw_country, country_en FROM v_stores) v
  ON d.country IS NULL OR d.country LIKE CONCAT('%', v.raw_country, '%');

-- =================================================================================================
-- Q1 - TRUST THE NUMBERS (DATA QUALITY AUDIT)
-- =================================================================================================
-- Five checks run before any analysis. Each one is followed by what to do about it.
-- -------------------------------------------------------------------------------------------------
#1. Trust the numbers. Find invoices whose Invoice Total does not equal the sum of their line totals, lines with no size or colour, 
#products whose production cost cannot be right, sales served by an employee from another store, 
#and products that were never sold. Record what you would do about each.

-- >>> 1a. Invoice total vs sum of its lines
--     Lists EVERY invoice with its stated Invoice_Total beside SUM(Line_Total). The query does not filter, so the reader
--     must compare the two columns. To list only mismatches, add: HAVING ABS(MAX(Invoice_Total) - SUM(Line_Total)) > 0.01
--     (suggestion only - not applied).
--     READ THE OUTPUT: any gap points to a missing line, a rounding/currency issue, or returns mixed into an invoice.
--     ACTION: trust Line_Total (it drives net_usd); investigate large gaps with finance and exclude them from the margin
--       analysis only if they cannot be explained.
SELECT Invoice_ID,
       MAX(Invoice_Total) AS invoice_total,
       SUM(Line_Total)    AS sum_of_lines,
       COUNT(*)           AS line_count
FROM transactions
GROUP BY Invoice_ID;

-- >>> 1b. Lines with no size / colour (NULL test only)
--     Counts NULLs. After the type conversion above, blanks may be stored as empty text instead of NULL, so this can
--     under-count. The next query is the safer version.
SELECT SUM(size IS NULL) AS lines_no_size, 
       SUM(color IS NULL) AS lines_no_colour
FROM transactions;

-- >>> 1c. Missing size / colour (NULL or blank)
--     Same check but also counts empty strings. READ THE OUTPUT: use this result, not 1b.
--     ACTION: keep these lines in sales totals (they are real revenue) but exclude them from size-level return analysis
--       (Q11 already filters size IS NOT NULL). Ask the data owner whether some product types (e.g. accessories) have no size.
SELECT SUM(Size  IS NULL OR TRIM(Size)  = '') AS missing_size,
       SUM(Color IS NULL OR TRIM(Color) = '') AS missing_color
FROM transactions;

-- >>> 1d. Production-cost sanity check by sub-category
--     Shows min / average / max cost and the number of zero or missing costs per sub-category.
--     READ THE OUTPUT: a max far above the average (e.g. >8x the typical cost) is a x100 entry error - exactly what the
--       median repair in v_products fixes. Zero or missing costs would make margin look 100% and must be fixed at source.
--     ACTION: use cost_eur_clean (already done), and send the list of corrected products (corrected_products query) to the owner.
SELECT Category, Sub_Category,
       COUNT(*)              AS products,
       MIN(Production_Cost)  AS min_cost,
       ROUND(AVG(Production_Cost), 2) AS avg_cost,
       MAX(Production_Cost)  AS max_cost,
       SUM(Production_Cost IS NULL OR Production_Cost <= 0) AS zero_or_missing
FROM products
GROUP BY Category, Sub_Category
ORDER BY Category, Sub_Category;

-- >>> 1e. Sales served by an employee from another store
--     Counts transaction lines where the employee belongs to a different store than the sale, and how many employees are involved.
--     READ THE OUTPUT: a few employees could be staff covering other stores; a large count suggests wrong Store_ID or Employee_ID.
--     ACTION: do not delete - keep the sale but exclude these lines from any employee-performance analysis until verified.
SELECT COUNT(*) AS lines_other_store,
       COUNT(DISTINCT t.employee_id) AS employees_involved
FROM transactions t 
JOIN employees e 
ON e.employee_id = t.employee_id 
WHERE e.store_id <> t.store_id;

-- >>> 1f. Products that were never sold
--     Anti-join: products with no matching transaction. READ THE OUTPUT: these are dead catalogue items (or new launches).
--     ACTION: check Launch_Date - recent launches are fine; old ones are candidates for removal from dashboards and from the
--       Pareto denominator in Q10 (Q10 only counts products that sold, so the % there excludes them).
SELECT COUNT(*) AS never_sold
FROM products p
LEFT JOIN transactions t 
ON t.Product_ID = p.Product_ID
WHERE t.Product_ID IS NULL;


-- =================================================================================================
-- Q2 - YEARLY KPIs: GROSS SALES, RETURNS, NET SALES, GROSS MARGIN AND MARGIN %
-- =================================================================================================
-- HOW IT WORKS: gross_sales = sale lines only; returns = return lines (sign flipped to show a positive value);
--   net_sales = everything (already net of returns); gross_margin = net_usd - cost_usd; gm% = margin / net sales.
-- CROSS-CHECK (dashboard, approximate): net sales ~ $57-58M in 2023, ~ $58M in 2024 and ~ $11M for 2025 (data stops
--   on 18 Mar 2025, so 2025 is a partial year). The three years should add up to $126.58M.
-- HYPOTHESIS TO CONFIRM: the dashboard RFM "Monetary" total is $142.04M. If that is sales before returns, gross_sales
--   summed over all years should be about $142.0M and returns about $15.5M (roughly 11% of gross).
-- READ THE OUTPUT: compare gm% across years - a falling margin with stable sales points to heavier markdowns (see Q3/Q4).
-- NOTE: a year with no returns would show NULL for returns because SUM over zero rows is NULL.
-- -------------------------------------------------------------------------------------------------
#2. KPIs. By year: gross sales, returns, net sales, gross margin and gross margin %.
SELECT 
    YEAR(txn_day) AS yr,
    ROUND(SUM(CASE WHEN transaction_type = 'Sale' THEN net_usd END),2) AS gross_sales,
    ROUND(- SUM(CASE WHEN transaction_type = 'Return' THEN net_usd END),2) AS returns,
    ROUND(SUM(net_usd), 2) AS net_sales,
    ROUND(SUM(net_usd - cost_usd), 2) AS gross_margin,
    ROUND(100 * SUM(net_usd - cost_usd) / SUM(net_usd),2) AS gross_margin_percentage
FROM fact_sales
GROUP BY YEAR(txn_day)
ORDER BY yr;

-- =================================================================================================
-- Q3 - GROSS MARGIN % BY CATEGORY AND SUB-CATEGORY
-- =================================================================================================
-- HOW IT WORKS: per category/sub-category: net sales, gross margin, margin %, and the % of net sales that came from
--   marked-down lines (discount > 0). Sorted ascending, so the LOWEST-margin sub-categories are at the top.
-- CROSS-CHECK (dashboard): summing net_sales per category should give about Woman $72.63M, Man $45.71M, Kids $8.24M.
-- WHY ARE SOME SUB-CATEGORIES LOW? Read gm_pct together with pct_sales_on_markdown: a low margin with a high markdown
--   share means discounting is the cause; a low margin with little markdown means the product cost is too high for its price.
-- NOTE: a sub-category that is never discounted shows NULL (not 0) in pct_sales_on_markdown.
-- -------------------------------------------------------------------------------------------------
#3. Category margin. Gross margin % by category (Woman, Man, Kids) and sub-category. Which sub-categories earn least, and why? 
SELECT category, sub_category, ROUND(SUM(net_usd)) AS net_sales, ROUND(SUM(net_usd-cost_usd)) AS gross_margin,
       ROUND(100*SUM(net_usd-cost_usd)/SUM(net_usd),1) AS gm_pct,
       ROUND(100*SUM(CASE WHEN discount>0 THEN net_usd END)/SUM(net_usd),1) AS pct_sales_on_markdown
FROM fact_sales GROUP BY category, sub_category ORDER BY gm_pct;

-- =================================================================================================
-- Q4 - MARKDOWN DEPTH  (!! QUERY DOES NOT MATCH THE QUESTION !!)
-- =================================================================================================
-- THE QUESTION asks for discount bands (full price, 30%, 40-50%, 60-70%) with each band's share of lines, net sales
-- and margin %, and the depth at which sales become loss-making.
-- THE QUERY BELOW does something different: it recomputes the yearly KPIs of Q2 directly from transactions,
-- exchange_rates and v_products (it does not use fact_sales and has no discount bands).
-- HOW TO USE IT: as a RECONCILIATION CHECK. Its gross_sales, returns, net_sales and gross_margin must equal Q2 exactly;
--   any difference means the INNER joins in fact_sales dropped rows.
-- It also exposes cost_of_goods (shown here, but hidden inside gross_margin in Q2).
-- MISSING ANALYSIS: a banded query would group fact_sales sale lines with a CASE on the discount value (confirm first whether
--   discount is stored as 0.3 or 30), then show share of lines, share of net sales and gm% per band. The depth where gm% turns
--   negative is the answer to "when does Zara start losing money on a sale". This has NOT been added to the file.
-- -------------------------------------------------------------------------------------------------
#4. Markdown depth. Group sale lines into bands with CASE (full price, 30%, 40–50%, 60–70%). Show each band's share of lines, net sales and gross margin %. 
#At which depth does Zara start losing money on a sale? 
SELECT YEAR(t.txn_date) AS yr,
  ROUND(SUM(CASE WHEN t.Transaction_Type='Sale'   THEN t.Line_Total*r.rate_to_usd END)) AS gross_sales,
  ROUND(-SUM(CASE WHEN t.Transaction_Type='Return' THEN t.Line_Total*r.rate_to_usd END)) AS returns,
  ROUND(SUM(t.Line_Total*r.rate_to_usd)) AS net_sales,
  ROUND(SUM(CASE WHEN t.Transaction_Type='Return' THEN -t.Quantity ELSE t.Quantity END * p.cost_eur_clean*1.08)) AS cost_of_goods,
  ROUND(SUM(t.Line_Total*r.rate_to_usd)
      - SUM(CASE WHEN t.Transaction_Type='Return' THEN -t.Quantity ELSE t.Quantity END * p.cost_eur_clean*1.08)) AS gross_margin
FROM transactions t
JOIN exchange_rates r ON r.currency = t.Currency
JOIN v_products p ON p.Product_ID = t.Product_ID
GROUP BY YEAR(t.txn_date) ORDER BY yr;

-- =================================================================================================
-- Q5 - SHARE OF EACH SUB-CATEGORY'S UNITS SOLD ON MARKDOWN
-- =================================================================================================
-- HOW IT WORKS: units sold (returns excluded) per sub-category and the % of those units sold with discount > 0,
--   sorted from most to least marked-down.
-- READ THE OUTPUT: sub-categories at the top are "overbought" - too much stock that only clears through markdown.
--   Those with a low percentage are full-price winners; the NULL rows at the bottom are never discounted
--   (NULL rather than 0, and MySQL sorts NULLs last with DESC).
-- ACTION: reduce buys for the top group; protect availability (sizes/colours) for the never-discounted group.
-- -------------------------------------------------------------------------------------------------
#5. What ends up in the sale. What share of each sub-category's units is sold on markdown? Which collections are overbought, and which are never discounted? 
SELECT category, sub_category, 
       SUM(CASE WHEN transaction_type='Sale' THEN quantity END) AS units_sold,
       ROUND(100*SUM(CASE WHEN transaction_type='Sale' AND discount>0 THEN quantity END)/SUM(CASE WHEN transaction_type='Sale' THEN quantity END),1) AS percentage_units_markdown
FROM fact_sales 
GROUP BY category, sub_category
ORDER BY percentage_units_markdown DESC;



-- =================================================================================================
-- Q6 - ARE THE SALE PHASES WORTH THEIR MARGIN?
-- =================================================================================================
-- FOUR CTEs:
--   season_start : first start date of each season and scope (s0)
--   ph           : start (s) and end (e) of each season / phase / scope window
--   inph         : units, net sales and margin INSIDE each phase, matched on category, sub-category, store country and date range
--   base         : the same measures for the 14 days BEFORE the season started (s0-14 to s0-1), for the same product/country combos
-- FINAL SELECT: converts both to PER-DAY figures and divides: index = (phase per day) / (baseline per day).
--   units_index > 1 = sale lifted volume; sales_index > 1 = lifted revenue; margin_index > 1 = lifted gross margin $.
-- HOW TO DECIDE: a phase is worth its margin when margin_index >= 1 (extra volume pays for the lower margin %).
--   If units_index is high but margin_index < 1, the phase buys volume at a loss of profit.
-- CAVEATS: (1) the baseline is only 14 days and is shared by every phase of a season, so later phases are compared with
--   a pre-sale period that may be seasonally different (e.g. pre-Christmas weeks inflate the Winter baseline);
--   (2) Black Friday has no phase number (phase = "BF") and runs only in the US and UK;
--   (3) a phase's "days" uses its earliest start to latest end, while inph sums each row's own window.
-- -------------------------------------------------------------------------------------------------
#6. Sale phases. Join transactions to the discounts calendar on date range, category, sub-category and country. 
#For each sale season and phase, compare units, net sales and margin with the two weeks before the sale started. Which phases are worth their margin? 
WITH season_start AS 
                (SELECT season, scope, MIN(start_date) AS s0 
                FROM phase_pairs GROUP BY season, scope),
ph AS 
    (SELECT season, phase, scope, 
    MIN(start_date) AS s, 
    MAX(end_date) AS e 
    FROM phase_pairs 
    GROUP BY season, phase, scope),
                 
inph AS 
	  (SELECT p.season, p.phase, p.scope, 
      SUM(f.signed_qty) AS units, 
      SUM(f.net_usd) AS net, 
      SUM(f.net_usd-f.cost_usd) AS gm
FROM phase_pairs p 
JOIN fact_sales f 
ON f.category=p.category AND f.sub_category=p.sub_category AND f.store_country=p.store_country AND f.txn_day BETWEEN p.start_date AND p.end_date
GROUP BY p.season, p.phase, p.scope),

base AS 
     (SELECT p.season, p.scope, 
     SUM(f.signed_qty) AS units, 
     SUM(f.net_usd) AS net, 
     SUM(f.net_usd-f.cost_usd) AS gm
FROM (SELECT DISTINCT season, scope, category, sub_category, store_country FROM phase_pairs) p
         JOIN season_start ss ON ss.season=p.season AND ss.scope=p.scope
         JOIN fact_sales f ON f.category=p.category AND f.sub_category=p.sub_category AND f.store_country=p.store_country
                          AND f.txn_day BETWEEN DATE_SUB(ss.s0, INTERVAL 14 DAY) AND DATE_SUB(ss.s0, INTERVAL 1 DAY)
         GROUP BY p.season, p.scope)
SELECT ph.season, ph.phase, ph.scope, ph.s AS phase_start, DATEDIFF(ph.e, ph.s)+1 AS days,
       i.units, ROUND(i.net) AS net_sales, ROUND(i.gm) AS gross_margin, ROUND(100*i.gm/i.net,1) AS gm_pct,
       ROUND((i.units/(DATEDIFF(ph.e,ph.s)+1))/(b.units/14),2) AS units_index,
       ROUND((i.net  /(DATEDIFF(ph.e,ph.s)+1))/(b.net  /14),2) AS sales_index,
       ROUND((i.gm   /(DATEDIFF(ph.e,ph.s)+1))/(b.gm   /14),2) AS margin_index
FROM ph JOIN inph i USING (season, phase, scope) LEFT JOIN base b ON b.season=ph.season AND b.scope=ph.scope
ORDER BY ph.s, ph.scope;

-- =================================================================================================
-- Q7 - BLACK FRIDAY / EARLY SALE: ADDED SALES OR PULLED FORWARD?
-- =================================================================================================
-- DESIGN: the events ran only in the US and UK, so the "Other 5" countries act as a control group.
-- Query 7a compares 4-24 Dec (three weeks before Christmas, always 21 days = three of each weekday) in 2023 vs 2024,
--   split into full-price sales, markdown sales, total sales and gross margin.
-- HOW TO READ IT (compare US+UK against Other 5):
--   - total up, full-price flat           -> the events ADDED sales
--   - full-price DOWN, markdown UP, total ~flat -> customers were pulled forward and bought cheaper (cannibalisation)
--   - gross margin falls faster than sales -> the events cost margin
-- CROSS-CHECK: the dashboard shows Dec 2024 as the highest month overall ($7.39M, 5.84% of all net sales).
-- CAVEAT: "full price" means discount = 0, so lines with a NULL discount fall into neither bucket - confirm there are none.
-- -------------------------------------------------------------------------------------------------
#Q7Black Friday and the early sale. Black Friday 2024 and the early Winter Sale ran only in the US and UK. Compare full-price sales in the three weeks before Christmas 2024 with 2023, 
#for the US and UK and for the other countries. Did the events add sales or move them earlier at a lower price? 
#(Christmas sales comparison)
SELECT
    CASE
        WHEN store_country IN ('United States','United Kingdom')
        THEN 'US+UK'
        ELSE 'Other 5'
    END AS grp,
   YEAR(txn_day) AS yr,
    ROUND(SUM(CASE WHEN discount = 0 THEN net_usd ELSE 0 END)) AS full_price_sales,
    ROUND(SUM(CASE WHEN discount > 0 THEN net_usd ELSE 0 END)) AS markdown_sales,
    ROUND(SUM(net_usd)) AS total_sales,
    ROUND(SUM(net_usd - cost_usd)) AS gross_margin
FROM fact_sales
WHERE YEAR(txn_day) IN (2023, 2024)
AND MONTH(txn_day) = 12
AND DAY(txn_day) BETWEEN 4 AND 24
GROUP BY grp, yr
ORDER BY grp, yr;

-- >>> 7b. Daily sales around Black Friday 2024 (22 Nov - 8 Dec)
--     READ THE OUTPUT: look for a spike from Friday 29 Nov to Cyber Monday 2 Dec in US+UK, and whether sales dip afterwards
--     (pull-forward) or stay high (extra demand). The Other 5 line shows the normal pattern for comparison.
#(Black Friday daily sales)
SELECT
    txn_day,
    CASE
        WHEN store_country IN ('United States','United Kingdom')
        THEN 'US+UK'
        ELSE 'Other 5'
    END AS grp,
    ROUND(SUM(net_usd)) AS net_sales
FROM fact_sales
WHERE txn_day BETWEEN '2024-11-22' AND '2024-12-08'
GROUP BY txn_day, grp
ORDER BY txn_day, grp;



-- =================================================================================================
-- Q8 - MONTHLY TREND WITH MONTH-ON-MONTH AND YEAR-ON-YEAR CHANGE
-- =================================================================================================
-- HOW IT WORKS: a CTE aggregates net sales, margin and % of sales from markdown per month (YYYY-MM). LAG(net) gives the
--   previous month (MoM %) and LAG(net,12) the same month last year (YoY %).
-- CAVEATS: LAG relies on every month being present (true here) - the first month has no MoM and the first 12 months have no YoY (NULL).
--   March 2025 is a PARTIAL month (data ends 18 Mar), so its MoM and YoY look like a collapse that is not real.
-- CROSS-CHECK (dashboard): highest month Dec 2024 = $7,394,841.25; lowest month Mar 2025 = $2,903,256.27 (partial month).
-- READ THE OUTPUT: for each peak month (Dec, Jan, Mar, Sep-Nov are peaks on the dashboard heatmap) check
--   percentage_from_markdown - a peak with high markdown share is promotion-driven; a peak with low share is organic demand.
-- -------------------------------------------------------------------------------------------------
#Q8 Monthly trend. Net sales and margin by month with LAG() for month-on-month and year-on-year change. How much of each peak month came from marked-down lines?
WITH m AS 
        (SELECT DATE_FORMAT(txn_day,'%Y-%m') AS ym, 
        SUM(net_usd) AS net, 
		SUM(net_usd-cost_usd) AS gm,
		100*SUM(CASE WHEN discount>0 THEN net_usd END)/SUM(net_usd) AS percentage_markdown
FROM fact_sales GROUP BY ym)
SELECT ym, ROUND(net) AS net_sales, ROUND(gm) AS gross_margin, ROUND(100*gm/net,1) AS gm_percentage, ROUND(percentage_markdown,1) AS percentage_from_markdown,
       ROUND(100*(net/LAG(net) OVER (ORDER BY ym)-1),1) AS mom_percentage,
       ROUND(100*(net/LAG(net,12) OVER (ORDER BY ym)-1),1) AS yoy_percentage
FROM m ORDER BY ym;

-- =================================================================================================
-- Q9 - TOP 10 PRODUCTS BY NET SALES IN EACH CATEGORY
-- =================================================================================================
-- HOW IT WORKS: SUM(net_usd) per product, ranked within category with RANK() OVER (PARTITION BY category ...);
--   the outer query keeps rank <= 10 and joins products for the English description and colour.
-- NOTE: RANK() gives ties the same rank, so a category can return more than 10 rows. Net sales are net of returns, so
--   a heavily returned best-seller ranks lower than its gross sales suggest.
-- READ THE OUTPUT: compare the share of each category's sales that its top 10 products represent, and whether the same
--   colours or sub-categories keep appearing (a signal for buying).
-- -------------------------------------------------------------------------------------------------
#Q9 Top products. With ROW_NUMBER() or RANK() over each category, list the top 10 products by net sales in US dollars. 
WITH p AS 
         (SELECT category, product_id, 
				 SUM(net_usd) AS net, 
                 RANK() OVER (PARTITION BY category ORDER BY SUM(net_usd) DESC) AS rk
          FROM fact_sales 
          GROUP BY category, product_id)
SELECT p.category, p.rk, p.product_id, pr.description_en, pr.color, pr.sub_category, 
       ROUND(p.net) AS net_sales
FROM p 
JOIN products pr 
USING (product_id) 
WHERE p.rk <= 10 
ORDER BY p.category, p.rk;

-- =================================================================================================
-- Q10 - PARETO: HOW MANY PRODUCTS MAKE UP 80% OF NET SALES?
-- =================================================================================================
-- HOW IT WORKS: products sorted by net sales descending, a running SUM() OVER gives cumulative sales (cum), tot is total sales
--   and rn the product rank. The first rn where cum/tot >= 0.8 is the number of products that deliver 80% of sales.
-- OUTPUT: products_for_80pct, products_sold and pct_of_products. A small percentage means sales are highly concentrated.
-- CAVEATS: only products that sold are counted (never-sold products from Q1f are outside the denominator); the running
--   SUM uses the default RANGE frame, so products with identical sales are added together (slight rounding at the cut-off).
-- NOTE: this is concentration of PRODUCTS. The dashboard's 60.5% figure is concentration of CUSTOMERS (top 20% of customers).
-- -------------------------------------------------------------------------------------------------
#Q10 Pareto. Using a running SUM() OVER, find what share of products makes up 80% of net sales. 
WITH p AS 
      (SELECT product_id, 
              SUM(net_usd) AS net 
      FROM fact_sales 
      GROUP BY product_id),
r AS (SELECT product_id, net, 
             SUM(net) OVER (ORDER BY net DESC) AS cum, 
             ROW_NUMBER() OVER (ORDER BY net DESC) AS rn,
             SUM(net) OVER () AS tot, 
             COUNT(*) OVER () AS n FROM p)
SELECT MIN(rn) AS products_for_80pct, 
       MIN(n) AS products_sold, 
       ROUND(100*MIN(rn)/MIN(n),1) AS pct_of_products 
FROM r 
WHERE cum/tot >= 0.8;

-- =================================================================================================
-- Q11 - RETURN RATES (UNITS RETURNED / UNITS SOLD)
-- =================================================================================================
-- FIVE QUERIES, each a different cut of the same ratio:
--   11a by sub-category   11b by size   11c by country   11d full price vs markdown   11e outlier products
-- ASSUMPTION: return lines carry a positive Quantity and keep the discount of the original sale; if returns have discount = 0,
--   11d would understate the markdown return rate.
-- -------------------------------------------------------------------------------------------------
#Q11 Returns. Return rate (units returned ÷ units sold) by sub-category, size, country and full price vs markdown. 
#Then find individual products whose return rate is far above their sub-category's, and suggest what might be wrong with them. 
SELECT category, sub_category, 
	   ROUND(100*SUM(CASE WHEN transaction_type='Return' THEN quantity END)/SUM(CASE WHEN transaction_type='Sale' THEN quantity END),1) AS return_rate_pct
FROM fact_sales 
GROUP BY category, sub_category 
ORDER BY return_rate_pct DESC;

-- >>> 11b. Return rate by size
--     Only sizes with more than 20,000 units sold, so tiny sizes do not produce noisy rates. READ THE OUTPUT: a size with a
--     much higher rate than the rest signals a fit/sizing problem (e.g. runs small).
SELECT size, 
	   SUM(CASE WHEN transaction_type='Sale' THEN quantity END) AS units_sold,
       ROUND(100*SUM(CASE WHEN transaction_type='Return' THEN quantity END)/SUM(CASE WHEN transaction_type='Sale' THEN quantity END),1) AS return_rate_pct
FROM fact_sales 
WHERE size IS NOT NULL 
GROUP BY size 
HAVING units_sold > 20000 
ORDER BY return_rate_pct DESC;

-- >>> 11c. Return rate by country
--     READ THE OUTPUT: very different country rates can reflect local habits or policy rather than product quality.
SELECT store_country, 
	   ROUND(100*SUM(CASE WHEN transaction_type='Return' THEN quantity END)/SUM(CASE WHEN transaction_type='Sale' THEN quantity END),1) AS return_rate_pct
FROM fact_sales 
GROUP BY store_country 
ORDER BY return_rate_pct DESC;

-- >>> 11d. Full price vs markdown
--     READ THE OUTPUT: markdown buyers often return more (impulse buying). If rates are similar, discounting is not hurting through returns.
SELECT CASE WHEN discount=0 THEN 'Full price' ELSE 'Markdown' END AS price_type,
       ROUND(100*SUM(CASE WHEN transaction_type='Return' THEN quantity END)/SUM(CASE WHEN transaction_type='Sale' THEN quantity END),2) AS return_rate_pct
FROM fact_sales 
GROUP BY price_type;

-- >>> 11e. Products whose return rate is far above their sub-category
--     pr: units sold/returned per product (at least 100 sold). r: product return rate (rr) and the sub-category average (sub_avg).
--     Keeps products with rr > 1.5 x sub_avg and ranks them by excess_returns = returns - returns expected at the average rate.
--     CAVEAT: sub_avg is the simple average of product rates, not the pooled rate from 11a, so the two can differ slightly.
--     READ THE OUTPUT: x_average shows how many times worse than peers; excess_returns shows the volume at stake.
--     WHAT MIGHT BE WRONG: a single colour or size list (p.sizes) driving returns suggests fit, fabric quality or a product-photo
--       mismatch; check whether the problem products share a colour, size range or launch season before acting.
WITH pr AS 
          (SELECT product_id, sub_category, 
				  SUM(CASE WHEN transaction_type='Sale' THEN quantity END) AS sold,
		          SUM(CASE WHEN transaction_type='Return' THEN quantity END) AS ret
		   FROM fact_sales 
           GROUP BY product_id, sub_category 
           HAVING sold >= 100),
r AS 
    (SELECT *, 
         100*ret/sold AS rr, 
         AVG(100*ret/sold) OVER (PARTITION BY sub_category) AS sub_avg 
	 FROM pr)
SELECT r.product_id, p.description_en, p.color, p.sizes, r.sub_category, r.sold, r.ret, 
       ROUND(r.rr,1) AS return_rate, ROUND(r.sub_avg,1) AS sub_cat_avg,
       ROUND(r.rr/r.sub_avg,1) AS x_average, 
       ROUND(r.ret - r.sold*r.sub_avg/100) AS excess_returns
FROM r 
JOIN products p 
USING (product_id) 
WHERE r.rr > 1.5*r.sub_avg 
ORDER BY excess_returns 
DESC LIMIT 15;

-- =================================================================================================
-- Q12 - STORED PROCEDURE promo_report(start, end, country)
-- =================================================================================================
-- PURPOSE: a reusable report for any promotion window.
-- PARAMETERS: p_start, p_end (DATE) and p_country - an English country name as in store_country, or 'ALL' for every country.
-- HOW IT WORKS: the previous period is the same number of days immediately before p_start (v_days = days in the window).
--   cur and prev return net sales, units, gross margin, margin %, and % of sales from markdown for each period.
--   A third row, "% change", shows the % change for net sales, units and gross margin, and the difference in
--   PERCENTAGE POINTS for gm_pct and markdown share (the last two columns are not percentages of change).
-- SAFETY: NULLIF avoids division by zero when a period has no sales. Requires MySQL 8.0+ (CTE inside a procedure).
-- NOTE: it reads fact_sales, a static table - rebuild fact_sales after any change to transactions.
-- EXAMPLE (not executed): CALL promo_report('2024-11-22', '2024-12-08', 'United States');
-- The DELIMITER lines are MySQL client commands, not SQL.
-- -------------------------------------------------------------------------------------------------
#Q12 Reusable report. Create a stored procedure, promo_report, that takes a start and end date and a country, and returns sales, units and margin against the period before. 
USE zara_retail;

DROP PROCEDURE IF EXISTS promo_report;
DELIMITER $$
CREATE PROCEDURE promo_report(IN p_start DATE, IN p_end DATE, IN p_country VARCHAR(40))
BEGIN
  DECLARE v_days INT;
  DECLARE v_prev_start DATE;
  DECLARE v_prev_end DATE;
  SET v_days       = DATEDIFF(p_end, p_start) + 1;
  SET v_prev_end   = DATE_SUB(p_start, INTERVAL 1 DAY);
  SET v_prev_start = DATE_SUB(p_start, INTERVAL v_days DAY);

  -- Result set 1: current vs previous period and % change
  WITH cur AS (
			SELECT 'Current period' AS period, 
                    ROUND(SUM(net_usd)) AS net_sales, 
                    SUM(signed_qty) AS units, 
                    ROUND(SUM(net_usd - cost_usd)) AS gross_margin,
                    ROUND(100*SUM(net_usd - cost_usd)/NULLIF(SUM(net_usd),0),1) AS gm_pct,
                    ROUND(100*COALESCE(SUM(CASE WHEN discount>0 THEN net_usd END),0)/NULLIF(SUM(net_usd),0),1) AS pct_sales_markdown
    FROM fact_sales 
    WHERE txn_day BETWEEN p_start AND p_end AND (p_country='ALL' OR store_country = p_country)),
  
  prev AS (
		SELECT 'Previous period' AS period, 
        ROUND(SUM(net_usd)) AS net_sales, 
        SUM(signed_qty) AS units, 
        ROUND(SUM(net_usd - cost_usd)) AS gross_margin,
		ROUND(100*SUM(net_usd - cost_usd)/NULLIF(SUM(net_usd),0),1) AS gm_pct,
		ROUND(100*COALESCE(SUM(CASE WHEN discount>0 THEN net_usd END),0)/NULLIF(SUM(net_usd),0),1) AS pct_sales_markdown
    FROM fact_sales WHERE txn_day BETWEEN v_prev_start AND v_prev_end AND (p_country='ALL' OR store_country = p_country))
  
  SELECT * FROM cur
  UNION ALL SELECT * FROM prev
  UNION ALL SELECT '% change', 
			        ROUND(100*(cur.net_sales/NULLIF(prev.net_sales,0)-1),1), 
                    ROUND(100*(cur.units/NULLIF(prev.units,0)-1),1),
                    ROUND(100*(cur.gross_margin/NULLIF(prev.gross_margin,0)-1),1), 
                    ROUND(cur.gm_pct-prev.gm_pct,1), 
                    ROUND(cur.pct_sales_markdown-prev.pct_sales_markdown,1)
FROM cur, prev;
END$$
DELIMITER ;



