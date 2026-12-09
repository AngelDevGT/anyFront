-- =============================================================================
-- Migración: modificar tienda, banco y No. de referencia de los pagos
--            (EMB-ANY-015)
-- Fecha: 2026-11-23
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el front.
--
-- REQUISITO: 2026-11-16-cliente-en-snapshot-pagos-credito.sql
--   (register_cash_closing_v8, de la que se deriva la v9).
--
-- QUÉ SE PUEDE EDITAR (lo valida la pantalla y lo vuelve a validar la procedure)
--   * Banco y No. de referencia: en cualquier pago de shop_sale_payment, tanto
--     abonos como el depósito / cheque registrado al vender.
--   * Tienda: SOLO en los abonos (is_sale_payment = false). En el pago hecho al
--     vender la tienda es siempre la de la venta: el cierre de caja descuenta ese
--     depósito desde la venta misma ("Ventas en transferencia / con cheque"), así
--     que moverlo de tienda descuadraría los dos cierres. Ver la decisión en
--     EMB-ANY-015.
--   * No se bloquea la edición aunque el abono ya haya entrado en un cierre.
--
-- TIENDA DEL PAGO
--   Columna nueva shop_sale_payment.establishment_id, NULLABLE.
--   NULL = la tienda de la venta (todos los pagos existentes y los nuevos).
--   Si se elige la misma tienda de la venta se guarda NULL, para que la columna
--   solo tenga valor cuando el abono de verdad se hizo en otra tienda.
--
-- CIERRE DE CAJA
--   Hoy un abono entra al cierre de la tienda de la VENTA. Desde esta migración
--   entra al de COALESCE(tienda del pago, tienda de la venta):
--     * register_cash_closing_v9 -> se deriva de la v8 cambiando SOLO el filtro
--       de tienda del snapshot credit_payments.
--     * /getNewStoreCashClosingV9 -> vista previa, mismo cambio sobre la V8.
--   Lo que NO cambia:
--     * Cierres ya guardados: su snapshot congelado queda igual. Si se mueve un
--       abono que ya entró en un cierre de la tienda A, A lo conserva y puede
--       volver a aparecer en el siguiente cierre de la tienda B (decisión: no
--       bloquear).
--     * Cierres anteriores al 2026-09-22 (sin snapshot, se leen en vivo con
--       /retrieveStoreCashClosingV8 y /getStoreCashClosingV8): siguen asignando
--       por la tienda de la venta, para no mover cifras de cierres firmados.
--
-- PERMISO
--   Capacidad nueva payments.edit. Sistema la tiene siempre (AccountService.can).
--   El PASO 6 se la da al rol Administrador. paths viaja en el JWT: aplica al
--   volver a iniciar sesión.
--
-- ENFOQUE 100% ADITIVO: columnas nuevas NULLABLE, procedure y endpoints nuevos;
-- v8 / V7 / V8 intactos.
--
-- Versiones que nacen acá:
--   update_shop_sale_payment_detail          -> nueva
--   /updateShopSalePaymentDetail             -> nuevo
--   /getShopSalePaymentsV7                   -> V8
--   register_cash_closing_v8                 -> register_cash_closing_v9
--   /addStoreCashClosingV8                   -> V9
--   /getNewStoreCashClosingV8                -> V9
-- =============================================================================

BEGIN;

-- #############################################################################
-- PASO 1 — Columnas nuevas
-- #############################################################################

ALTER TABLE public.shop_sale_payment
    ADD COLUMN IF NOT EXISTS establishment_id uuid NULL,
    ADD COLUMN IF NOT EXISTS updated_date timestamp NULL,
    ADD COLUMN IF NOT EXISTS updated_user_id uuid NULL;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'shop_sale_payment_fk_establishment_id') THEN
        ALTER TABLE public.shop_sale_payment
            ADD CONSTRAINT shop_sale_payment_fk_establishment_id
            FOREIGN KEY (establishment_id) REFERENCES public.establishment(id);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'shop_sale_payment_fk_updated_user_id') THEN
        ALTER TABLE public.shop_sale_payment
            ADD CONSTRAINT shop_sale_payment_fk_updated_user_id
            FOREIGN KEY (updated_user_id) REFERENCES public."user"(id);
    END IF;
END $$;

COMMENT ON COLUMN public.shop_sale_payment.establishment_id IS
    'Tienda donde se hizo el abono cuando no es la de la venta. NULL = la tienda de la venta. Solo abonos (is_sale_payment = false). El cierre de caja usa COALESCE(establishment_id, shop_sale.establishment_id) desde register_cash_closing_v9.';
COMMENT ON COLUMN public.shop_sale_payment.updated_date IS
    'Última modificación de tienda / banco / referencia (update_shop_sale_payment_detail). UTC.';
COMMENT ON COLUMN public.shop_sale_payment.updated_user_id IS
    'Usuario que hizo la última modificación de tienda / banco / referencia.';


-- #############################################################################
-- PASO 2 — Procedure de edición
-- #############################################################################

CREATE OR REPLACE PROCEDURE public.update_shop_sale_payment_detail(
    IN _payment_id integer,
    IN _establishment_id uuid,
    IN _bank varchar,
    IN _reference_no varchar,
    IN _updated_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _is_sale_payment boolean;
    _sale_establishment_id uuid;
    _new_establishment_id uuid;
BEGIN
    SELECT ssp.is_sale_payment, ss.establishment_id
      INTO _is_sale_payment, _sale_establishment_id
      FROM shop_sale_payment ssp
      JOIN shop_sale ss ON ss.id = ssp.shop_sale_id
     WHERE ssp.id = _payment_id
       FOR UPDATE OF ssp;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró el pago %.', _payment_id;
    END IF;

    IF _establishment_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM establishment WHERE id = _establishment_id) THEN
        RAISE EXCEPTION 'La tienda seleccionada no existe.';
    END IF;

    -- La tienda solo se mueve en los abonos. Misma tienda que la venta = NULL.
    IF coalesce(_is_sale_payment, false) THEN
        _new_establishment_id := NULL;
    ELSIF _establishment_id IS NULL OR _establishment_id = _sale_establishment_id THEN
        _new_establishment_id := NULL;
    ELSE
        _new_establishment_id := _establishment_id;
    END IF;

    UPDATE shop_sale_payment
       SET establishment_id = _new_establishment_id,
           bank             = left(NULLIF(btrim(_bank), ''), 50),
           reference_no     = left(NULLIF(btrim(_reference_no), ''), 50),
           updated_date     = timezone('UTC'::text, CURRENT_TIMESTAMP),
           updated_user_id  = _updated_user_id
     WHERE id = _payment_id;
END;
$procedure$
;


-- #############################################################################
-- PASO 3 — Endpoint de escritura
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/updateShopSalePaymentDetail';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('updateShopSalePaymentDetail','/updateShopSalePaymentDetail','call update_shop_sale_payment_detail($1::int, nullif($2::text,'''')::uuid, nullif($3::text,''''), nullif($4::text,''''), $5::uuid)','shop_sale_payment','PATCH');


-- #############################################################################
-- PASO 4 — Pagos de una venta: /getShopSalePaymentsV7 -> V8
--
-- Agrega la tienda del pago (la propia o, si no tiene, la de la venta) y si fue
-- movida. Se deriva de la V7 VIVA anclando en "'comment', ssp."comment",", la
-- misma ancla que usaron la V6 y la V7. Subconsultas en el SELECT: no se toca
-- el FROM, al que el backend concatena el WHERE.
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/getShopSalePaymentsV8';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'getShopSalePaymentsV8','/getShopSalePaymentsV8',
       replace(consulta_sql,
           '''comment'', ssp."comment",',
           '''comment'', ssp."comment",
        ''establishment'', (SELECT json_build_object(''id'', e_pay.id, ''name'', e_pay."name")
                              FROM establishment e_pay
                             WHERE e_pay.id = COALESCE(ssp.establishment_id,
                                   (SELECT ss_pay.establishment_id FROM shop_sale ss_pay WHERE ss_pay.id = ssp.shop_sale_id))),
        ''establishmentChanged'', (ssp.establishment_id IS NOT NULL),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/getShopSalePaymentsV7'
  AND consulta_sql LIKE '%''comment'', ssp."comment",%';


-- #############################################################################
-- PASO 5 — Cierre de caja
-- #############################################################################

-- 5.a register_cash_closing_v9: se DERIVA de la v8 (pg_get_functiondef +
--     replace), igual que las versiones anteriores. Único cambio: el filtro de
--     tienda del snapshot de abonos. Guardia: el ancla aparece UNA sola vez.
DO $do$
DECLARE
    _src text;
    _n int;
BEGIN
    SELECT pg_get_functiondef(p.oid) INTO _src
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public' AND p.proname = 'register_cash_closing_v8';

    IF _src IS NULL THEN
        RAISE EXCEPTION 'No se encontró register_cash_closing_v8; correr antes 2026-11-16-cliente-en-snapshot-pagos-credito.sql';
    END IF;

    SELECT count(*) INTO _n FROM regexp_matches(_src, 'ss6\.establishment_id\s*=\s*_establishment_id', 'g');
    IF _n <> 1 THEN
        RAISE EXCEPTION 'register_cash_closing_v8: se esperaba 1 filtro "ss6.establishment_id = _establishment_id" y hay %', _n;
    END IF;

    _src := replace(_src, 'register_cash_closing_v8', 'register_cash_closing_v9');
    _src := regexp_replace(_src,
        'ss6\.establishment_id\s*=\s*_establishment_id',
        'COALESCE(ssp.establishment_id, ss6.establishment_id) = _establishment_id');

    EXECUTE _src;
    RAISE NOTICE 'register_cash_closing_v9 creada';
END
$do$;

-- 5.b /addStoreCashClosingV9 -> register_cash_closing_v9. Misma firma que la V8.
DELETE FROM public.sql_queries WHERE "path" = '/addStoreCashClosingV9';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('addStoreCashClosingV9','/addStoreCashClosingV9','call register_cash_closing_v9($1, $2::uuid, $3::uuid, $4::numeric)','cash_closing','PATCH');

-- 5.c /getNewStoreCashClosingV9: vista previa. Se deriva de la V8 VIVA cambiando
--     el primer "ss.establishment_id = e.id" que aparece DENTRO del bloque
--     creditPayments (antes de lastInventory). Guardia: quedó exactamente uno.
DELETE FROM public.sql_queries WHERE "path" = '/getNewStoreCashClosingV9';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'getNewStoreCashClosingV9','/getNewStoreCashClosingV9',
       regexp_replace(consulta_sql,
           $re$('creditPayments', \((?:(?!'lastInventory').)*?)ss\.establishment_id\s*=\s*e\.id$re$,
           '\1COALESCE(ssp.establishment_id, ss.establishment_id) = e.id'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/getNewStoreCashClosingV8';

DO $do$
DECLARE
    _sql text;
    _n int;
BEGIN
    SELECT count(*) INTO _n FROM public.sql_queries
     WHERE "path" IN ('/updateShopSalePaymentDetail', '/getShopSalePaymentsV8',
                      '/addStoreCashClosingV9', '/getNewStoreCashClosingV9');
    IF _n <> 4 THEN
        RAISE EXCEPTION 'Se esperaban 4 endpoints nuevos y hay %. Revisar que existan /getShopSalePaymentsV7 y /getNewStoreCashClosingV8', _n;
    END IF;

    SELECT consulta_sql INTO _sql FROM public.sql_queries WHERE "path" = '/getShopSalePaymentsV8';
    IF position('''establishmentChanged''' in _sql) = 0 THEN
        RAISE EXCEPTION '/getShopSalePaymentsV8 no recibió la tienda del pago: la V7 no tiene el ancla ''comment'', ssp."comment",';
    END IF;

    SELECT consulta_sql INTO _sql FROM public.sql_queries WHERE "path" = '/getNewStoreCashClosingV9';
    SELECT count(*) INTO _n FROM regexp_matches(_sql, 'COALESCE\(ssp\.establishment_id, ss\.establishment_id\) = e\.id', 'g');
    IF _n <> 1 THEN
        RAISE EXCEPTION '/getNewStoreCashClosingV9: se esperaba 1 filtro por tienda del pago y hay %. Revisar el bloque creditPayments de la V8', _n;
    END IF;
    IF position('COALESCE(ssp.establishment_id, ss.establishment_id) = e.id' in _sql)
       > position('''lastInventory''' in _sql) THEN
        RAISE EXCEPTION '/getNewStoreCashClosingV9: el filtro quedó fuera del bloque creditPayments';
    END IF;
END
$do$;


-- #############################################################################
-- PASO 6 — Capacidad payments.edit para el rol Administrador
--
-- Sistema no la necesita. Se asigna por NOMBRE de rol; revisar el PASO 0 de la
-- VERIFICACIÓN si en producción el rol se llama distinto y cambiar el WHERE.
-- Idempotente: correrla dos veces deja una sola entrada.
-- #############################################################################

UPDATE "role" r
SET paths = (
    COALESCE(r.paths::jsonb, '[]'::jsonb) || (
        SELECT COALESCE(jsonb_agg(nueva.entrada), '[]'::jsonb)
        FROM (VALUES ('payments.edit')) AS caps(cap)
        CROSS JOIN LATERAL (
            SELECT jsonb_build_object(
                'name',         'perm:' || caps.cap,
                'route',        'perm:' || caps.cap,
                'matchPattern', '^perm:' || replace(caps.cap, '.', '\.') || '$'
            ) AS entrada
        ) AS nueva
        WHERE NOT COALESCE(r.paths::jsonb, '[]'::jsonb) @> jsonb_build_array(
            jsonb_build_object('matchPattern', nueva.entrada->>'matchPattern')
        )
    )
)::text
WHERE lower(btrim(r."name")) = 'administrador';

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (0) Roles, para confirmar que el PASO 6 encontró al Administrador
-- SELECT r.id, r."name", p->>'name' AS capacidad
--   FROM "role" r, jsonb_array_elements(COALESCE(r.paths::jsonb, '[]'::jsonb)) p
--  WHERE p->>'matchPattern' = '^perm:payments\.edit$';
--   -> una fila con el rol Administrador. Si no aparece, el rol tiene otro
--      nombre: repetir el UPDATE del PASO 6 con WHERE r.id = <id>.
--
-- (a) Columnas
-- SELECT column_name, is_nullable FROM information_schema.columns
--  WHERE table_name = 'shop_sale_payment'
--    AND column_name IN ('establishment_id','updated_date','updated_user_id');
--
-- (b) Probar la lectura de pagos de una venta
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/getShopSalePaymentsV8';
--   -> copiarla y agregar al final WHERE ssp.shop_sale_id = '<uuid venta>'
--
-- (c) Vista previa del cierre de una tienda con la V9 (comparar contra la V8:
--     sin abonos movidos deben dar lo mismo)
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/getNewStoreCashClosingV9';
--   -> agregar al final WHERE e.id = '<uuid tienda>'
--
-- (d) Abonos movidos de tienda
-- SELECT ssp.id, ssp.amount, ss.establishment_id AS tienda_venta, ssp.establishment_id AS tienda_pago,
--        ssp.bank, ssp.reference_no, ssp.updated_date
--   FROM shop_sale_payment ssp JOIN shop_sale ss ON ss.id = ssp.shop_sale_id
--  WHERE ssp.establishment_id IS NOT NULL OR ssp.updated_date IS NOT NULL
--  ORDER BY ssp.updated_date DESC NULLS LAST LIMIT 20;
--
-- #############################################################################
-- ROLLBACK (no toca nada de lo anterior)
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" IN ('/updateShopSalePaymentDetail','/getShopSalePaymentsV8',
--                                                 '/addStoreCashClosingV9','/getNewStoreCashClosingV9');
-- DROP PROCEDURE IF EXISTS public.update_shop_sale_payment_detail(integer, uuid, varchar, varchar, uuid);
-- DROP PROCEDURE IF EXISTS public.register_cash_closing_v9(text, uuid, uuid, numeric);
-- Las columnas pueden quedarse: son NULLABLE y nada anterior las lee.
-- #############################################################################
