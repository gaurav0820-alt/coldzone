/* =====================================================================
   COLD ZONE SHOP - BILLING, INVENTORY & SALES ANALYTICS (Oracle PL/SQL)
   Author : Gaurav Bharate
   Needs  : Oracle 12c or later (identity columns). Tested design for
            Oracle XE / SQL Developer / Oracle Live SQL.

   Menu   : Sodas, Mocktails, Mojitos, Fruit Juices, Sandwiches,
            Fries, Momos

   NOTE   : All prices, customers and orders below are SAMPLE data
            generated for this project. They are not real shop sales.

   FEATURES DEMONSTRATED
     - Relational design with constraints and foreign keys
     - Object type + nested table passed into a stored procedure
     - Package (spec + body): procedures, functions, constants
     - Custom error handling with RAISE_APPLICATION_ERROR
     - Autonomous-transaction error logging
     - Row-level triggers (stock audit, low-stock alerts, line totals)
     - Explicit transaction control (COMMIT / ROLLBACK, FOR UPDATE)
     - BULK COLLECT + FORALL (auto restock)
     - REF CURSOR report function, DBMS_OUTPUT daily report
     - Analytic SQL: RANK, moving average, RATIO_TO_REPORT

   HOW TO RUN
     1. Connect to your Oracle schema (SQL Developer / SQL*Plus).
     2. Run this whole script (F5 in SQL Developer).
     3. Check the output of SECTION 9 (demo) and SECTION 10 (reports).
   ===================================================================== */

SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE OFF

/* ---------------------------------------------------------------------
   SECTION 0 : CLEAN-UP (safe to re-run the script)
   --------------------------------------------------------------------- */
BEGIN
  FOR r IN (SELECT column_value AS stmt FROM TABLE(sys.odcivarchar2list(
      'DROP PACKAGE cz_pkg',
      'DROP VIEW v_stock_status',
      'DROP TABLE order_items CASCADE CONSTRAINTS PURGE',
      'DROP TABLE orders CASCADE CONSTRAINTS PURGE',
      'DROP TABLE low_stock_alerts CASCADE CONSTRAINTS PURGE',
      'DROP TABLE stock_audit CASCADE CONSTRAINTS PURGE',
      'DROP TABLE products CASCADE CONSTRAINTS PURGE',
      'DROP TABLE categories CASCADE CONSTRAINTS PURGE',
      'DROP TABLE customers CASCADE CONSTRAINTS PURGE',
      'DROP TABLE error_log CASCADE CONSTRAINTS PURGE',
      'DROP TYPE order_line_tab',
      'DROP TYPE order_line_t'))) LOOP
    BEGIN
      EXECUTE IMMEDIATE r.stmt;
    EXCEPTION
      WHEN OTHERS THEN NULL;   -- object did not exist yet
    END;
  END LOOP;
END;
/

/* ---------------------------------------------------------------------
   SECTION 1 : TABLES
   --------------------------------------------------------------------- */
CREATE TABLE categories (
  category_id    NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  category_name  VARCHAR2(40) NOT NULL UNIQUE
);

CREATE TABLE products (
  product_id     NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  product_name   VARCHAR2(60) NOT NULL UNIQUE,
  category_id    NUMBER NOT NULL REFERENCES categories(category_id),
  unit_price     NUMBER(8,2) NOT NULL CHECK (unit_price > 0),
  cost_price     NUMBER(8,2) NOT NULL CHECK (cost_price >= 0),
  stock_qty      NUMBER(6)   DEFAULT 0 NOT NULL CHECK (stock_qty >= 0),
  reorder_level  NUMBER(6)   DEFAULT 20 NOT NULL,
  is_active      CHAR(1)     DEFAULT 'Y' NOT NULL CHECK (is_active IN ('Y','N'))
);

CREATE TABLE customers (
  customer_id    NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  full_name      VARCHAR2(80) NOT NULL,
  phone          VARCHAR2(15) UNIQUE,
  loyalty_points NUMBER(8) DEFAULT 0 NOT NULL CHECK (loyalty_points >= 0),
  created_on     DATE DEFAULT SYSDATE NOT NULL
);

CREATE TABLE orders (
  order_id       NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  customer_id    NUMBER REFERENCES customers(customer_id),  -- NULL = walk-in
  order_date     DATE DEFAULT SYSDATE NOT NULL,
  status         VARCHAR2(12) DEFAULT 'COMPLETED' NOT NULL
                 CHECK (status IN ('COMPLETED','CANCELLED')),
  payment_mode   VARCHAR2(6) NOT NULL CHECK (payment_mode IN ('CASH','UPI','CARD')),
  subtotal       NUMBER(10,2) DEFAULT 0 NOT NULL,
  discount       NUMBER(10,2) DEFAULT 0 NOT NULL,
  gst_amount     NUMBER(10,2) DEFAULT 0 NOT NULL,
  total_amount   NUMBER(10,2) DEFAULT 0 NOT NULL
);

CREATE TABLE order_items (
  item_id        NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  order_id       NUMBER NOT NULL REFERENCES orders(order_id),
  product_id     NUMBER NOT NULL REFERENCES products(product_id),
  qty            NUMBER(4) NOT NULL CHECK (qty > 0),
  unit_price     NUMBER(8,2) NOT NULL,
  line_total     NUMBER(10,2)
);

CREATE TABLE stock_audit (
  audit_id       NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  product_id     NUMBER NOT NULL,
  old_qty        NUMBER(6),
  new_qty        NUMBER(6),
  change_type    VARCHAR2(10),            -- STOCK_OUT / STOCK_IN
  changed_on     TIMESTAMP DEFAULT SYSTIMESTAMP,
  changed_by     VARCHAR2(60) DEFAULT USER
);

CREATE TABLE low_stock_alerts (
  alert_id       NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  product_id     NUMBER NOT NULL REFERENCES products(product_id),
  stock_qty      NUMBER(6),
  alert_time     TIMESTAMP DEFAULT SYSTIMESTAMP,
  resolved       CHAR(1) DEFAULT 'N' NOT NULL CHECK (resolved IN ('Y','N'))
);

CREATE TABLE error_log (
  log_id         NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  logged_on      TIMESTAMP DEFAULT SYSTIMESTAMP,
  module_name    VARCHAR2(60),
  error_code     NUMBER,
  error_msg      VARCHAR2(4000),
  error_trace    VARCHAR2(4000)
);

/* ---------------------------------------------------------------------
   SECTION 2 : OBJECT TYPES (used to pass a whole cart into PL/SQL)
   --------------------------------------------------------------------- */
CREATE OR REPLACE TYPE order_line_t AS OBJECT (
  product_id NUMBER,
  qty        NUMBER
);
/
CREATE OR REPLACE TYPE order_line_tab AS TABLE OF order_line_t;
/

/* ---------------------------------------------------------------------
   SECTION 3 : TRIGGERS
   --------------------------------------------------------------------- */
-- 3a. Calculate the line total automatically
CREATE OR REPLACE TRIGGER trg_order_items_bi
BEFORE INSERT ON order_items
FOR EACH ROW
BEGIN
  :NEW.line_total := :NEW.qty * :NEW.unit_price;
END;
/

-- 3b. Audit every stock change and raise a low-stock alert
CREATE OR REPLACE TRIGGER trg_products_stock
AFTER UPDATE OF stock_qty ON products
FOR EACH ROW
BEGIN
  INSERT INTO stock_audit (product_id, old_qty, new_qty, change_type)
  VALUES (:NEW.product_id, :OLD.stock_qty, :NEW.stock_qty,
          CASE WHEN :NEW.stock_qty < :OLD.stock_qty THEN 'STOCK_OUT' ELSE 'STOCK_IN' END);

  IF :NEW.stock_qty <= :NEW.reorder_level THEN
    INSERT INTO low_stock_alerts (product_id, stock_qty)
    SELECT :NEW.product_id, :NEW.stock_qty
      FROM dual
     WHERE NOT EXISTS (SELECT 1 FROM low_stock_alerts
                        WHERE product_id = :NEW.product_id
                          AND resolved = 'N');
  END IF;
END;
/

/* ---------------------------------------------------------------------
   SECTION 4 : VIEW
   --------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_stock_status AS
SELECT p.product_id,
       p.product_name,
       c.category_name,
       p.stock_qty,
       p.reorder_level,
       CASE WHEN p.stock_qty = 0                  THEN 'OUT OF STOCK'
            WHEN p.stock_qty <= p.reorder_level   THEN 'REORDER NOW'
            ELSE 'OK' END AS stock_status
  FROM products p
  JOIN categories c ON c.category_id = p.category_id;

/* ---------------------------------------------------------------------
   SECTION 5 : PACKAGE SPECIFICATION
   --------------------------------------------------------------------- */
CREATE OR REPLACE PACKAGE cz_pkg AS
  c_gst_rate CONSTANT NUMBER := 0.05;          -- 5% GST

  -- Loyalty discount: 500+ points = 10%, 200+ points = 5%, else 0%
  FUNCTION get_discount_pct (p_customer_id IN NUMBER) RETURN NUMBER;

  -- Create a bill, deduct stock, apply discount + GST, add loyalty points
  PROCEDURE place_order (
    p_customer_id  IN  NUMBER,                 -- NULL for walk-in customer
    p_lines        IN  order_line_tab,
    p_payment_mode IN  VARCHAR2,
    p_order_id     OUT NUMBER
  );

  -- Cancel a completed order, return stock, reverse loyalty points
  PROCEDURE cancel_order (p_order_id IN NUMBER);

  -- Restock every product that has an unresolved low-stock alert
  PROCEDURE auto_restock (p_qty IN NUMBER DEFAULT 100);

  -- Top products by revenue for the last N days (returns a REF CURSOR)
  FUNCTION top_products (p_days IN NUMBER DEFAULT 30) RETURN SYS_REFCURSOR;

  -- Printable end-of-day summary
  PROCEDURE daily_sales_report (p_date IN DATE DEFAULT TRUNC(SYSDATE));
END cz_pkg;
/

/* ---------------------------------------------------------------------
   SECTION 6 : PACKAGE BODY
   --------------------------------------------------------------------- */
CREATE OR REPLACE PACKAGE BODY cz_pkg AS

  -- Private: write errors to error_log without disturbing the main
  -- transaction (autonomous transaction)
  PROCEDURE log_error (p_module IN VARCHAR2, p_code IN NUMBER,
                       p_msg IN VARCHAR2, p_trace IN VARCHAR2) IS
    PRAGMA AUTONOMOUS_TRANSACTION;
  BEGIN
    INSERT INTO error_log (module_name, error_code, error_msg, error_trace)
    VALUES (p_module, p_code, SUBSTR(p_msg, 1, 4000), SUBSTR(p_trace, 1, 4000));
    COMMIT;
  END log_error;

  ------------------------------------------------------------------
  FUNCTION get_discount_pct (p_customer_id IN NUMBER) RETURN NUMBER IS
    v_points customers.loyalty_points%TYPE;
  BEGIN
    IF p_customer_id IS NULL THEN
      RETURN 0;
    END IF;

    SELECT loyalty_points INTO v_points
      FROM customers
     WHERE customer_id = p_customer_id;

    RETURN CASE WHEN v_points >= 500 THEN 10
                WHEN v_points >= 200 THEN 5
                ELSE 0 END;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RETURN 0;
  END get_discount_pct;

  ------------------------------------------------------------------
  PROCEDURE place_order (
    p_customer_id  IN  NUMBER,
    p_lines        IN  order_line_tab,
    p_payment_mode IN  VARCHAR2,
    p_order_id     OUT NUMBER
  ) IS
    v_name      products.product_name%TYPE;
    v_price     products.unit_price%TYPE;
    v_stock     products.stock_qty%TYPE;
    v_cnt       PLS_INTEGER;
    v_subtotal  NUMBER(10,2) := 0;
    v_disc_pct  NUMBER;
    v_discount  NUMBER(10,2);
    v_gst       NUMBER(10,2);
    v_total     NUMBER(10,2);
    v_err_code  NUMBER;
    v_err_msg   VARCHAR2(4000);
    v_err_trace VARCHAR2(4000);
  BEGIN
    -- Validate input
    IF p_lines IS NULL OR p_lines.COUNT = 0 THEN
      RAISE_APPLICATION_ERROR(-20001, 'An order must contain at least one item.');
    END IF;

    IF p_customer_id IS NOT NULL THEN
      SELECT COUNT(*) INTO v_cnt FROM customers WHERE customer_id = p_customer_id;
      IF v_cnt = 0 THEN
        RAISE_APPLICATION_ERROR(-20004, 'Customer not found: ' || p_customer_id);
      END IF;
    END IF;

    -- Create the order header
    INSERT INTO orders (customer_id, payment_mode)
    VALUES (p_customer_id, p_payment_mode)
    RETURNING order_id INTO p_order_id;

    -- Process each cart line
    FOR i IN 1 .. p_lines.COUNT LOOP
      IF p_lines(i).qty IS NULL OR p_lines(i).qty <= 0 THEN
        RAISE_APPLICATION_ERROR(-20005, 'Invalid quantity for product ' || p_lines(i).product_id);
      END IF;

      BEGIN
        SELECT product_name, unit_price, stock_qty
          INTO v_name, v_price, v_stock
          FROM products
         WHERE product_id = p_lines(i).product_id
           AND is_active = 'Y'
           FOR UPDATE;                          -- lock row while billing
      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          RAISE_APPLICATION_ERROR(-20002,
            'Product not found or inactive: ' || p_lines(i).product_id);
      END;

      IF v_stock < p_lines(i).qty THEN
        RAISE_APPLICATION_ERROR(-20003,
          'Insufficient stock for ' || v_name ||
          ' (available ' || v_stock || ', requested ' || p_lines(i).qty || ')');
      END IF;

      INSERT INTO order_items (order_id, product_id, qty, unit_price)
      VALUES (p_order_id, p_lines(i).product_id, p_lines(i).qty, v_price);

      UPDATE products
         SET stock_qty = stock_qty - p_lines(i).qty
       WHERE product_id = p_lines(i).product_id;

      v_subtotal := v_subtotal + (p_lines(i).qty * v_price);
    END LOOP;

    -- Bill calculation
    v_disc_pct := get_discount_pct(p_customer_id);
    v_discount := ROUND(v_subtotal * v_disc_pct / 100, 2);
    v_gst      := ROUND((v_subtotal - v_discount) * c_gst_rate, 2);
    v_total    := v_subtotal - v_discount + v_gst;

    UPDATE orders
       SET subtotal = v_subtotal,
           discount = v_discount,
           gst_amount = v_gst,
           total_amount = v_total
     WHERE order_id = p_order_id;

    -- 1 loyalty point for every Rs 10 spent
    IF p_customer_id IS NOT NULL THEN
      UPDATE customers
         SET loyalty_points = loyalty_points + FLOOR(v_total / 10)
       WHERE customer_id = p_customer_id;
    END IF;

    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      v_err_code  := SQLCODE;
      v_err_msg   := SQLERRM;
      v_err_trace := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
      ROLLBACK;
      log_error('cz_pkg.place_order', v_err_code, v_err_msg, v_err_trace);
      p_order_id := NULL;
      RAISE;
  END place_order;

  ------------------------------------------------------------------
  PROCEDURE cancel_order (p_order_id IN NUMBER) IS
    v_status   orders.status%TYPE;
    v_cust     orders.customer_id%TYPE;
    v_total    orders.total_amount%TYPE;
    v_err_code  NUMBER;
    v_err_msg   VARCHAR2(4000);
    v_err_trace VARCHAR2(4000);
  BEGIN
    BEGIN
      SELECT status, customer_id, total_amount
        INTO v_status, v_cust, v_total
        FROM orders
       WHERE order_id = p_order_id
         FOR UPDATE;
    EXCEPTION
      WHEN NO_DATA_FOUND THEN
        RAISE_APPLICATION_ERROR(-20006, 'Order not found: ' || p_order_id);
    END;

    IF v_status <> 'COMPLETED' THEN
      RAISE_APPLICATION_ERROR(-20007, 'Only completed orders can be cancelled.');
    END IF;

    -- Return items to stock
    FOR r IN (SELECT product_id, qty FROM order_items WHERE order_id = p_order_id) LOOP
      UPDATE products
         SET stock_qty = stock_qty + r.qty
       WHERE product_id = r.product_id;
    END LOOP;

    UPDATE orders SET status = 'CANCELLED' WHERE order_id = p_order_id;

    IF v_cust IS NOT NULL THEN
      UPDATE customers
         SET loyalty_points = GREATEST(0, loyalty_points - FLOOR(v_total / 10))
       WHERE customer_id = v_cust;
    END IF;

    COMMIT;
  EXCEPTION
    WHEN OTHERS THEN
      v_err_code  := SQLCODE;
      v_err_msg   := SQLERRM;
      v_err_trace := DBMS_UTILITY.FORMAT_ERROR_BACKTRACE;
      ROLLBACK;
      log_error('cz_pkg.cancel_order', v_err_code, v_err_msg, v_err_trace);
      RAISE;
  END cancel_order;

  ------------------------------------------------------------------
  -- p_qty should be greater than the reorder level of the products
  PROCEDURE auto_restock (p_qty IN NUMBER DEFAULT 100) IS
    TYPE t_ids IS TABLE OF NUMBER;
    v_ids t_ids;
  BEGIN
    SELECT DISTINCT product_id
      BULK COLLECT INTO v_ids
      FROM low_stock_alerts
     WHERE resolved = 'N';

    IF v_ids.COUNT = 0 THEN
      DBMS_OUTPUT.PUT_LINE('Auto restock: nothing to restock.');
      RETURN;
    END IF;

    FORALL i IN 1 .. v_ids.COUNT
      UPDATE products
         SET stock_qty = stock_qty + p_qty
       WHERE product_id = v_ids(i);

    FORALL i IN 1 .. v_ids.COUNT
      UPDATE low_stock_alerts
         SET resolved = 'Y'
       WHERE product_id = v_ids(i)
         AND resolved = 'N';

    COMMIT;
    DBMS_OUTPUT.PUT_LINE('Auto restock: ' || v_ids.COUNT || ' product(s) restocked by ' || p_qty || ' units.');
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      log_error('cz_pkg.auto_restock', SQLCODE, SQLERRM, DBMS_UTILITY.FORMAT_ERROR_BACKTRACE);
      RAISE;
  END auto_restock;

  ------------------------------------------------------------------
  FUNCTION top_products (p_days IN NUMBER DEFAULT 30) RETURN SYS_REFCURSOR IS
    v_rc SYS_REFCURSOR;
  BEGIN
    OPEN v_rc FOR
      SELECT p.product_name,
             c.category_name,
             SUM(oi.qty)        AS units_sold,
             SUM(oi.line_total) AS revenue,
             RANK() OVER (ORDER BY SUM(oi.line_total) DESC) AS revenue_rank
        FROM order_items oi
        JOIN orders     o ON o.order_id    = oi.order_id
        JOIN products   p ON p.product_id  = oi.product_id
        JOIN categories c ON c.category_id = p.category_id
       WHERE o.status = 'COMPLETED'
         AND o.order_date >= TRUNC(SYSDATE) - p_days
       GROUP BY p.product_name, c.category_name
       ORDER BY revenue_rank;
    RETURN v_rc;
  END top_products;

  ------------------------------------------------------------------
  PROCEDURE daily_sales_report (p_date IN DATE DEFAULT TRUNC(SYSDATE)) IS
    v_orders  NUMBER;
    v_revenue NUMBER;
    v_avg     NUMBER;
  BEGIN
    SELECT COUNT(*), NVL(SUM(total_amount), 0), NVL(AVG(total_amount), 0)
      INTO v_orders, v_revenue, v_avg
      FROM orders
     WHERE status = 'COMPLETED'
       AND order_date >= TRUNC(p_date)
       AND order_date <  TRUNC(p_date) + 1;

    DBMS_OUTPUT.PUT_LINE('=== COLD ZONE DAILY SALES REPORT : ' || TO_CHAR(p_date, 'DD-Mon-YYYY') || ' ===');
    DBMS_OUTPUT.PUT_LINE('Orders         : ' || v_orders);
    DBMS_OUTPUT.PUT_LINE('Revenue (Rs)   : ' || TO_CHAR(v_revenue, 'FM999,999,990.00'));
    DBMS_OUTPUT.PUT_LINE('Avg bill (Rs)  : ' || TO_CHAR(v_avg, 'FM999,999,990.00'));
    DBMS_OUTPUT.PUT_LINE('Top 3 items by units sold:');

    FOR r IN (SELECT * FROM (
                SELECT p.product_name, SUM(oi.qty) AS units
                  FROM order_items oi
                  JOIN orders   o ON o.order_id   = oi.order_id
                  JOIN products p ON p.product_id = oi.product_id
                 WHERE o.status = 'COMPLETED'
                   AND o.order_date >= TRUNC(p_date)
                   AND o.order_date <  TRUNC(p_date) + 1
                 GROUP BY p.product_name
                 ORDER BY SUM(oi.qty) DESC)
               WHERE ROWNUM <= 3) LOOP
      DBMS_OUTPUT.PUT_LINE('   - ' || RPAD(r.product_name, 28) || r.units || ' units');
    END LOOP;
  END daily_sales_report;

END cz_pkg;
/

/* ---------------------------------------------------------------------
   SECTION 7 : MASTER DATA (SAMPLE)
   --------------------------------------------------------------------- */
INSERT INTO categories (category_name) VALUES ('Sodas');
INSERT INTO categories (category_name) VALUES ('Mocktails');
INSERT INTO categories (category_name) VALUES ('Mojitos');
INSERT INTO categories (category_name) VALUES ('Fruit Juices');
INSERT INTO categories (category_name) VALUES ('Sandwiches');
INSERT INTO categories (category_name) VALUES ('Fries');
INSERT INTO categories (category_name) VALUES ('Momos');

DECLARE
  PROCEDURE add_p (p_cat VARCHAR2, p_name VARCHAR2, p_price NUMBER, p_cost NUMBER) IS
  BEGIN
    INSERT INTO products (product_name, category_id, unit_price, cost_price, stock_qty, reorder_level)
    SELECT p_name, category_id, p_price, p_cost, 100, 20
      FROM categories
     WHERE category_name = p_cat;
  END add_p;
BEGIN
  add_p('Sodas',        'Lemon Soda',              40,  12);
  add_p('Sodas',        'Masala Soda',             45,  14);
  add_p('Sodas',        'Blue Curacao Soda',       70,  25);
  add_p('Mocktails',    'Virgin Pina Colada',     120,  45);
  add_p('Mocktails',    'Blue Lagoon',            110,  40);
  add_p('Mocktails',    'Fruit Punch',            100,  38);
  add_p('Mojitos',      'Virgin Mojito',           90,  30);
  add_p('Mojitos',      'Strawberry Mojito',      110,  38);
  add_p('Mojitos',      'Watermelon Mojito',      110,  38);
  add_p('Fruit Juices', 'Orange Juice',            70,  28);
  add_p('Fruit Juices', 'Watermelon Juice',        60,  20);
  add_p('Fruit Juices', 'Pineapple Juice',         70,  26);
  add_p('Sandwiches',   'Veg Grilled Sandwich',    80,  30);
  add_p('Sandwiches',   'Cheese Corn Sandwich',   100,  38);
  add_p('Sandwiches',   'Paneer Tikka Sandwich',  120,  45);
  add_p('Fries',        'Salted Fries',            70,  22);
  add_p('Fries',        'Peri Peri Fries',         90,  28);
  add_p('Fries',        'Cheese Fries',           110,  38);
  add_p('Momos',        'Veg Steamed Momos',       70,  25);
  add_p('Momos',        'Fried Momos',             90,  32);
  add_p('Momos',        'Paneer Momos',           100,  36);
END;
/

INSERT INTO customers (full_name, phone) VALUES ('Rahul Patil',     '9000000001');
INSERT INTO customers (full_name, phone) VALUES ('Sneha Kulkarni',  '9000000002');
INSERT INTO customers (full_name, phone) VALUES ('Amit Deshmukh',   '9000000003');
INSERT INTO customers (full_name, phone) VALUES ('Priya Joshi',     '9000000004');
INSERT INTO customers (full_name, phone) VALUES ('Rohan Shinde',    '9000000005');
INSERT INTO customers (full_name, phone) VALUES ('Neha More',       '9000000006');
INSERT INTO customers (full_name, phone) VALUES ('Vikram Jadhav',   '9000000007');
INSERT INTO customers (full_name, phone) VALUES ('Pooja Pawar',     '9000000008');
INSERT INTO customers (full_name, phone) VALUES ('Aditya Kale',     '9000000009');
INSERT INTO customers (full_name, phone) VALUES ('Kavita Bhosale',  '9000000010');
COMMIT;

/* ---------------------------------------------------------------------
   SECTION 8 : GENERATE 30 DAYS OF SAMPLE ORDERS
   Uses the real place_order procedure, then back-dates each order.
   --------------------------------------------------------------------- */
DECLARE
  TYPE t_num IS TABLE OF NUMBER;
  v_prod_ids  t_num;
  v_cust_ids  t_num;
  v_lines     order_line_tab;
  v_oid       NUMBER;
  v_cust      NUMBER;
  v_mode      VARCHAR2(6);
  v_count     PLS_INTEGER := 0;
BEGIN
  DBMS_RANDOM.SEED(42);                        -- same data every run

  SELECT product_id  BULK COLLECT INTO v_prod_ids FROM products  ORDER BY product_id;
  SELECT customer_id BULK COLLECT INTO v_cust_ids FROM customers ORDER BY customer_id;

  FOR d IN REVERSE 0 .. 29 LOOP
    FOR o IN 1 .. TRUNC(DBMS_RANDOM.VALUE(8, 16)) LOOP
      -- build a cart of 1 to 3 items
      v_lines := order_line_tab();
      FOR l IN 1 .. TRUNC(DBMS_RANDOM.VALUE(1, 4)) LOOP
        v_lines.EXTEND;
        v_lines(v_lines.LAST) := order_line_t(
          v_prod_ids(TRUNC(DBMS_RANDOM.VALUE(1, v_prod_ids.COUNT + 1))),
          TRUNC(DBMS_RANDOM.VALUE(1, 4)));
      END LOOP;

      -- 40% walk-in customers, 60% registered
      IF DBMS_RANDOM.VALUE < 0.4 THEN
        v_cust := NULL;
      ELSE
        v_cust := v_cust_ids(TRUNC(DBMS_RANDOM.VALUE(1, v_cust_ids.COUNT + 1)));
      END IF;

      v_mode := CASE TRUNC(DBMS_RANDOM.VALUE(1, 4))
                  WHEN 1 THEN 'CASH' WHEN 2 THEN 'UPI' ELSE 'CARD' END;

      BEGIN
        cz_pkg.place_order(v_cust, v_lines, v_mode, v_oid);

        UPDATE orders
           SET order_date = TRUNC(SYSDATE) - d
                          + TRUNC(DBMS_RANDOM.VALUE(10, 22)) / 24
                          + TRUNC(DBMS_RANDOM.VALUE(0, 60)) / 1440
         WHERE order_id = v_oid;
        COMMIT;
        v_count := v_count + 1;
      EXCEPTION
        WHEN OTHERS THEN NULL;                  -- skip an order if stock ran out
      END;

      IF MOD(v_count, 5) = 0 THEN
        cz_pkg.auto_restock(100);               -- keep shelves stocked
      END IF;
    END LOOP;
  END LOOP;

  DBMS_OUTPUT.PUT_LINE('Sample orders created: ' || v_count);
END;
/

/* ---------------------------------------------------------------------
   SECTION 9 : DEMO - TEST THE BUSINESS RULES
   --------------------------------------------------------------------- */
DECLARE
  v_lines   order_line_tab;
  v_oid     NUMBER;
  v_mojito  NUMBER;
  v_momos   NUMBER;
  v_fries   NUMBER;
  v_total   NUMBER;
BEGIN
  SELECT product_id INTO v_mojito FROM products WHERE product_name = 'Virgin Mojito';
  SELECT product_id INTO v_momos  FROM products WHERE product_name = 'Fried Momos';
  SELECT product_id INTO v_fries  FROM products WHERE product_name = 'Peri Peri Fries';

  -- Test 1: a normal order for customer 1
  v_lines := order_line_tab(order_line_t(v_mojito, 2),
                            order_line_t(v_momos, 1),
                            order_line_t(v_fries, 1));
  cz_pkg.place_order(1, v_lines, 'UPI', v_oid);
  SELECT total_amount INTO v_total FROM orders WHERE order_id = v_oid;
  DBMS_OUTPUT.PUT_LINE('Test 1: order ' || v_oid || ' placed, total Rs ' || v_total);

  -- Test 2: cancel it (stock and loyalty points are reversed)
  cz_pkg.cancel_order(v_oid);
  DBMS_OUTPUT.PUT_LINE('Test 2: order ' || v_oid || ' cancelled, stock restored.');

  -- Test 3: ordering more than available stock must fail and roll back
  BEGIN
    v_lines := order_line_tab(order_line_t(v_mojito, 100000));
    cz_pkg.place_order(NULL, v_lines, 'CASH', v_oid);
  EXCEPTION
    WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('Test 3 (expected error): ' || SQLERRM);
  END;

  -- Test 4: unknown product must fail
  BEGIN
    v_lines := order_line_tab(order_line_t(99999, 1));
    cz_pkg.place_order(NULL, v_lines, 'CASH', v_oid);
  EXCEPTION
    WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('Test 4 (expected error): ' || SQLERRM);
  END;
END;
/

-- Errors captured by the autonomous logger
SELECT module_name, error_code, SUBSTR(error_msg, 1, 90) AS error_msg FROM error_log ORDER BY log_id;

/* ---------------------------------------------------------------------
   SECTION 10 : REPORTS
   --------------------------------------------------------------------- */
-- 10a. End-of-day report (today)
EXEC cz_pkg.daily_sales_report;

-- 10b. Top products via REF CURSOR (last 30 days)
VARIABLE rc REFCURSOR
EXEC :rc := cz_pkg.top_products(30);
PRINT rc

-- 10c. Revenue, profit and margin by category (profit is before discount)
SELECT c.category_name,
       SUM(oi.qty)        AS units_sold,
       SUM(oi.line_total) AS revenue,
       SUM(oi.qty * (oi.unit_price - p.cost_price)) AS profit,
       ROUND(100 * SUM(oi.qty * (oi.unit_price - p.cost_price)) / SUM(oi.line_total), 1) AS margin_pct
  FROM order_items oi
  JOIN orders     o ON o.order_id    = oi.order_id
  JOIN products   p ON p.product_id  = oi.product_id
  JOIN categories c ON c.category_id = p.category_id
 WHERE o.status = 'COMPLETED'
 GROUP BY c.category_name
 ORDER BY profit DESC;

-- 10d. Daily revenue with a 7-day moving average
SELECT TRUNC(order_date) AS sale_day,
       COUNT(*)          AS orders,
       SUM(total_amount) AS revenue,
       ROUND(AVG(SUM(total_amount)) OVER (ORDER BY TRUNC(order_date)
             ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 2) AS moving_avg_7d
  FROM orders
 WHERE status = 'COMPLETED'
 GROUP BY TRUNC(order_date)
 ORDER BY sale_day;

-- 10e. Peak hours of the day
SELECT TO_CHAR(order_date, 'HH24') || ':00' AS hour_of_day,
       COUNT(*)                              AS orders,
       SUM(total_amount)                     AS revenue
  FROM orders
 WHERE status = 'COMPLETED'
 GROUP BY TO_CHAR(order_date, 'HH24')
 ORDER BY orders DESC;

-- 10f. Best seller in each category
SELECT category_name, product_name, units_sold
  FROM (SELECT c.category_name, p.product_name, SUM(oi.qty) AS units_sold,
               RANK() OVER (PARTITION BY c.category_name ORDER BY SUM(oi.qty) DESC) AS rnk
          FROM order_items oi
          JOIN orders     o ON o.order_id    = oi.order_id
          JOIN products   p ON p.product_id  = oi.product_id
          JOIN categories c ON c.category_id = p.category_id
         WHERE o.status = 'COMPLETED'
         GROUP BY c.category_name, p.product_name)
 WHERE rnk = 1
 ORDER BY category_name;

-- 10g. Payment mode split
SELECT payment_mode,
       COUNT(*)          AS orders,
       SUM(total_amount) AS revenue,
       ROUND(100 * RATIO_TO_REPORT(SUM(total_amount)) OVER (), 1) AS revenue_pct
  FROM orders
 WHERE status = 'COMPLETED'
 GROUP BY payment_mode;

-- 10h. Top customers by spend
SELECT * FROM (
  SELECT cu.full_name, COUNT(*) AS orders, SUM(o.total_amount) AS total_spent,
         cu.loyalty_points, cz_pkg.get_discount_pct(cu.customer_id) AS discount_pct
    FROM orders o
    JOIN customers cu ON cu.customer_id = o.customer_id
   WHERE o.status = 'COMPLETED'
   GROUP BY cu.customer_id, cu.full_name, cu.loyalty_points
   ORDER BY total_spent DESC)
 WHERE ROWNUM <= 5;

-- 10i. Current stock status and open alerts
SELECT * FROM v_stock_status ORDER BY stock_qty;
SELECT * FROM low_stock_alerts WHERE resolved = 'N';

/* ---------------------------------------------------------------------
   OPTIONAL : run auto restock every night at 11 PM (needs the
   CREATE JOB privilege). Remove the comment markers to use it.
   ---------------------------------------------------------------------
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'CZ_NIGHTLY_RESTOCK',
    job_type        => 'PLSQL_BLOCK',
    job_action      => 'BEGIN cz_pkg.auto_restock(100); END;',
    start_date      => SYSTIMESTAMP,
    repeat_interval => 'FREQ=DAILY; BYHOUR=23; BYMINUTE=0; BYSECOND=0',
    enabled         => TRUE);
END;
/
*/
