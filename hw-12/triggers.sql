-- HW12. PostgreSQL 17: поддержка витрины продаж триггерами.
-- Запуск: psql -X -v ON_ERROR_STOP=1 -U student -d hw12db -f triggers.sql
-- ВНИМАНИЕ: этот учебный скрипт пересоздает схему pract_functions.

DROP SCHEMA IF EXISTS pract_functions CASCADE;
CREATE SCHEMA pract_functions;
SET search_path = pract_functions, public;

-- 1. Исходные таблицы товаров и продаж из задания.
CREATE TABLE goods (
    goods_id integer PRIMARY KEY,
    good_name varchar(63) NOT NULL,
    good_price numeric(12,2) NOT NULL CHECK (good_price > 0)
);

INSERT INTO goods (goods_id, good_name, good_price) VALUES
    (1, 'Спички хозяйственные', 0.50),
    (2, 'Автомобиль Ferrari FXX K', 185000000.01);

CREATE TABLE sales (
    sales_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    good_id integer REFERENCES goods(goods_id),
    sales_time timestamptz DEFAULT now(),
    sales_qty integer CHECK (sales_qty > 0),
    -- Расширение задания для сохранения исторической цены:
    sale_unit_price numeric(12,2) CHECK (sale_unit_price > 0)
);

-- 2. Витрина: одна строка на название товара (достаточно для двух
-- тестовых товаров; в реальной системе лучше использовать goods_id).
CREATE TABLE good_sum_mart (
    good_name varchar(63) NOT NULL,
    sum_sale numeric(16,2) NOT NULL,
    CONSTRAINT good_sum_mart_name_unique UNIQUE (good_name)
);

-- 3. BEFORE INSERT/UPDATE: фиксировать цену нового товара при продаже.
-- При изменении количества цену продажи не переписываем.
CREATE OR REPLACE FUNCTION set_sale_price()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        SELECT g.good_price INTO NEW.sale_unit_price
        FROM goods AS g WHERE g.goods_id = NEW.good_id;
    ELSIF NEW.good_id IS DISTINCT FROM OLD.good_id THEN
        SELECT g.good_price INTO NEW.sale_unit_price
        FROM goods AS g WHERE g.goods_id = NEW.good_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_set_sale_price
BEFORE INSERT OR UPDATE ON sales
FOR EACH ROW
EXECUTE FUNCTION set_sale_price();

-- 4. AFTER INSERT/UPDATE/DELETE: пересчитывать затронутый товар.
-- При смене good_id обновлять как новый, так и старый товар.
-- Используется сохраненная sale_unit_price, а не текущая goods.good_price.
CREATE OR REPLACE FUNCTION refresh_good_sum_mart()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_good_id integer;
BEGIN
    v_good_id := CASE
        WHEN TG_OP = 'DELETE' THEN OLD.good_id
        ELSE NEW.good_id
    END;

    INSERT INTO good_sum_mart (good_name, sum_sale)
    SELECT g.good_name,
           COALESCE(SUM(s.sale_unit_price * s.sales_qty), 0)
    FROM goods AS g
    LEFT JOIN sales AS s ON s.good_id = g.goods_id
    WHERE g.goods_id = v_good_id
    GROUP BY g.goods_id, g.good_name
    ON CONFLICT (good_name)
    DO UPDATE SET sum_sale = EXCLUDED.sum_sale;

    IF TG_OP = 'UPDATE'
       AND OLD.good_id IS DISTINCT FROM NEW.good_id THEN
        INSERT INTO good_sum_mart (good_name, sum_sale)
        SELECT g.good_name,
               COALESCE(SUM(s.sale_unit_price * s.sales_qty), 0)
        FROM goods AS g
        LEFT JOIN sales AS s ON s.good_id = g.goods_id
        WHERE g.goods_id = OLD.good_id
        GROUP BY g.goods_id, g.good_name
        ON CONFLICT (good_name)
        DO UPDATE SET sum_sale = EXCLUDED.sum_sale;
    END IF;

    RETURN NULL; -- AFTER ROW: возвращаемое значение не используется.
END;
$$;

CREATE TRIGGER trg_refresh_good_sum_mart
AFTER INSERT OR UPDATE OR DELETE ON sales
FOR EACH ROW
EXECUTE FUNCTION refresh_good_sum_mart();

-- 5. INSERT: стартовые данные и ожидаемая витрина:
-- Спички: (10+1+120)*0.50 = 65.50; Ferrari: 1*185000000.01.
INSERT INTO sales (good_id, sales_qty) VALUES
    (1, 10), (1, 1), (1, 120), (2, 1);

SELECT sales_id, good_id, sales_qty, sale_unit_price
FROM sales ORDER BY sales_id;
SELECT good_name, sum_sale FROM good_sum_mart ORDER BY good_name;

-- 6. UPDATE/DELETE/смена товара. Проверки внутри транзакции:
-- 70.50 -> 70.00 -> 60.00 для спичек;
-- при переносе 20 единиц к Ferrari ее итог: 3885000000.21.
BEGIN;
UPDATE sales SET sales_qty = 20 WHERE sales_id = 1;
SELECT good_name, sum_sale FROM good_sum_mart ORDER BY good_name;

DELETE FROM sales WHERE sales_id = 2;
SELECT good_name, sum_sale FROM good_sum_mart ORDER BY good_name;

UPDATE sales SET good_id = 2 WHERE sales_id = 1;
SELECT good_name, sum_sale FROM good_sum_mart ORDER BY good_name;
ROLLBACK;

-- 7. Звездочка: текущая цена может меняться, но прошлые продажи
-- рассчитываются по зафиксированной sale_unit_price.
BEGIN;
UPDATE goods SET good_price = 1.00 WHERE goods_id = 1;
SELECT good_name, good_price FROM goods WHERE goods_id = 1;
SELECT good_name, sum_sale FROM good_sum_mart
WHERE good_name = 'Спички хозяйственные';
ROLLBACK;

-- 8. Финальная проверка после отмены тестовых изменений.
SELECT good_name, sum_sale FROM good_sum_mart ORDER BY good_name;
SELECT count(*) AS sales_count FROM sales;
