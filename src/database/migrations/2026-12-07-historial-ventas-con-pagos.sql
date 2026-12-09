-- =============================================================================
-- Migración C: pagos desplegables en "Historial de ventas" del cliente
--              (EMB-ANY-021)
-- Fecha: 2026-12-07
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front. Independiente de las demás migraciones.
--
-- QUÉ HACE
--   /retrieveCustomerSalesHistoryV3 es la V2 más un arreglo 'payments' por venta
--   con los pagos que NO son en efectivo (depósito, cheque, ...):
--
--     paymentDate   fecha del pago (payment_date, o la de registro si no hay)
--     amount
--     referenceNo
--     bank
--     paymentType   { id, identifier }
--     target        'ORDER' (pedido) o 'DELIVERY' (envío)
--     isSalePayment true = pagado al vender; false = abono posterior
--
--   Ordenado por fecha del pago y luego por id. Una venta sin pagos fuera de
--   efectivo trae []. Los pagos en efectivo NO se listan (pedido de la mejora).
--
-- FILTRO POR FECHAS
--   El front manda { "ss": { "establishment_id", "customer_id",
--   "creation_date$gte", "creation_date$lte" } }: el mismo mecanismo genérico que
--   usa el listado de ventas (/listShopSaleV3). La V3 conserva el alias `ss`, la
--   tabla shop_sale en el FROM y NO lleva WHERE ni GROUP BY de primer nivel, así
--   que el backend puede concatenar el WHERE igual que en la V2. El agregado va
--   como subconsulta escalar por la misma razón.
--   NO se pudo probar el filtro de fechas contra la V2 desde el repositorio: ver
--   la verificación (c).
--
-- ENFOQUE 100% ADITIVO: la V2 queda intacta. La V3 se deriva con replace() de la
-- fila VIVA de la V2. El ancla "'creditPaidAmount', COALESCE((" tiene que aparecer
-- EXACTAMENTE una vez; si no, la migración se detiene y no inserta nada.
--
-- Versiones que nacen acá:
--   /retrieveCustomerSalesHistoryV2 -> /retrieveCustomerSalesHistoryV3
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a La V2 existe y trae el ancla una vez (debe salir veces_ancla = 1).
SELECT "path",
       (length(consulta_sql) - length(replace(consulta_sql, '''creditPaidAmount'', COALESCE((', '')))
         / length('''creditPaidAmount'', COALESCE((') AS veces_ancla,
       consulta_sql LIKE '%payments%' AS ya_trae_payments
  FROM public.sql_queries
 WHERE "path" = '/retrieveCustomerSalesHistoryV2';

-- 0.b Tipos de pago: el que se excluye se llama exactamente 'Efectivo'.
SELECT id, "name" FROM payment_type ORDER BY id;

-- 0.c Cuántos pagos fuera de efectivo hay (referencia de volumen).
SELECT pt."name", count(*) AS pagos
  FROM shop_sale_payment ssp JOIN payment_type pt ON pt.id = ssp.payment_type_id
 GROUP BY pt."name" ORDER BY pt."name";

-- 0.d La V3 no debe existir todavía (0 filas la primera vez).
SELECT "path" FROM public.sql_queries WHERE "path" = '/retrieveCustomerSalesHistoryV3';


BEGIN;

DO $do$
DECLARE
    _anchor text := '''creditPaidAmount'', COALESCE((';
    _src text;
    _n int;
    _payments text := '''payments'', COALESCE((
            SELECT json_agg(
                json_build_object(
                    ''id'', pp.id,
                    ''paymentDate'', COALESCE(pp.payment_date, pp."date"),
                    ''amount'', pp.amount,
                    ''referenceNo'', pp.reference_no,
                    ''bank'', pp.bank,
                    ''paymentType'', json_build_object(
                        ''id'', ppt.id,
                        ''identifier'', ppt."name"
                    ),
                    ''target'', pp.payment_target,
                    ''isSalePayment'', pp.is_sale_payment
                ) ORDER BY COALESCE(pp.payment_date, pp."date"), pp.id
            )
            FROM shop_sale_payment pp
            JOIN payment_type ppt ON ppt.id = pp.payment_type_id
            WHERE pp.shop_sale_id = ss.id
              AND ppt."name" <> ''Efectivo''
        ), ''[]''::json),
        ';
BEGIN
    IF EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retrieveCustomerSalesHistoryV3') THEN
        RAISE NOTICE '/retrieveCustomerSalesHistoryV3 ya existe: no se hace nada';
        RETURN;
    END IF;

    SELECT consulta_sql INTO _src FROM public.sql_queries WHERE "path" = '/retrieveCustomerSalesHistoryV2';
    IF _src IS NULL THEN
        RAISE EXCEPTION 'No existe /retrieveCustomerSalesHistoryV2: no hay de dónde derivar la V3';
    END IF;

    _n := (length(_src) - length(replace(_src, _anchor, ''))) / length(_anchor);
    IF _n <> 1 THEN
        RAISE EXCEPTION 'El ancla % aparece % veces en /retrieveCustomerSalesHistoryV2 (se esperaba 1). Revisar a mano.', _anchor, _n;
    END IF;

    INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
    SELECT 'retrieveCustomerSalesHistoryV3', '/retrieveCustomerSalesHistoryV3',
           replace(consulta_sql, _anchor, _payments || _anchor),
           principal_table, "type"
      FROM public.sql_queries
     WHERE "path" = '/retrieveCustomerSalesHistoryV2';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (a) La V3 existe una sola vez y trae payments
-- SELECT "path", COUNT(*) AS veces, bool_and(consulta_sql LIKE '%''payments'', COALESCE((%') AS trae_pagos
--   FROM public.sql_queries WHERE "path" = '/retrieveCustomerSalesHistoryV3' GROUP BY "path";
--
-- (b) Probar la consulta tal cual la arma el backend (copiar consulta_sql y agregar al final)
--       WHERE ss.establishment_id = '<uuid tienda>' AND ss.customer_id = '<uuid cliente>'
--       AND ss.creation_date >= '2026-11-07' AND ss.creation_date <= '2026-12-07 23:59:59'
--     Una venta con un depósito debe traer 1 elemento en payments; una toda en efectivo, [].
--
-- (c) Si el filtro "creation_date$gte" NO funcionara con esta consulta (el backend
--     devuelve todo el historial sin filtrar), avisar: el front sigue funcionando
--     pero muestra más ventas de las que dice el calendario.
--
-- #############################################################################
-- ROLLBACK
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" = '/retrieveCustomerSalesHistoryV3';
-- #############################################################################
