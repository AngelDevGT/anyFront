-- =============================================================================
-- Migración B: cliente registrado en el listado de ventas de tienda
--              (EMB-ANY-016)
-- Fecha: 2026-12-07
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front. Independiente de las demás migraciones.
--
-- QUÉ HACE
--   /listShopSaleV3 resuelve el nombre del cliente con shop_sale_client_name(ss.*)
--   pero no dice si la venta es de un cliente REGISTRADO o escrito a mano. La
--   cápsula azul del listado necesita saberlo. /listShopSaleV4 es la V3 más la
--   clave 'customerId' (ss.customer_id, null en ventas con cliente manual).
--
--   "Registrado" = la venta tiene customer_id. Si el cliente se desactiva después,
--   la venta sigue siendo de un cliente registrado.
--
-- ENFOQUE 100% ADITIVO: la V3 queda intacta. La V4 se deriva con replace() de la
-- fila VIVA de la V3 (hereda lo que migraciones anteriores le hayan agregado).
-- El ancla "'saleNumber', ss.sale_number," tiene que aparecer EXACTAMENTE una vez;
-- si no, la migración se detiene con un mensaje y no inserta nada.
--
-- Versiones que nacen acá:
--   /listShopSaleV3 -> /listShopSaleV4
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a La V3 existe y trae el ancla una vez (debe salir veces_ancla = 1).
SELECT "path",
       (length(consulta_sql) - length(replace(consulta_sql, '''saleNumber'', ss.sale_number,', '')))
         / length('''saleNumber'', ss.sale_number,') AS veces_ancla,
       consulta_sql LIKE '%customerId%' AS ya_trae_customer_id
  FROM public.sql_queries
 WHERE "path" = '/listShopSaleV3';

-- 0.b Colores del estado "Verificado" (los copia el front en
--     REGISTERED_CUSTOMER_CHIP_COLOR de helpers/sale-type-color.ts).
SELECT id, "name", "type", bg_color, color
  FROM status
 WHERE "name" ILIKE 'verificado%'
 ORDER BY id;

-- 0.c La V4 no debe existir todavía (0 filas la primera vez).
SELECT "path" FROM public.sql_queries WHERE "path" = '/listShopSaleV4';


BEGIN;

DO $do$
DECLARE
    _anchor text := '''saleNumber'', ss.sale_number,';
    _src text;
    _n int;
BEGIN
    IF EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/listShopSaleV4') THEN
        RAISE NOTICE '/listShopSaleV4 ya existe: no se hace nada';
        RETURN;
    END IF;

    SELECT consulta_sql INTO _src FROM public.sql_queries WHERE "path" = '/listShopSaleV3';
    IF _src IS NULL THEN
        RAISE EXCEPTION 'No existe /listShopSaleV3: no hay de dónde derivar la V4';
    END IF;

    _n := (length(_src) - length(replace(_src, _anchor, ''))) / length(_anchor);
    IF _n <> 1 THEN
        RAISE EXCEPTION 'El ancla % aparece % veces en /listShopSaleV3 (se esperaba 1). Revisar a mano.', _anchor, _n;
    END IF;

    INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
    SELECT 'listShopSaleV4', '/listShopSaleV4',
           replace(consulta_sql, _anchor, _anchor || '
    ''customerId'', ss.customer_id,'),
           principal_table, "type"
      FROM public.sql_queries
     WHERE "path" = '/listShopSaleV3';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- La V4 existe una sola vez y trae customerId
-- SELECT "path", COUNT(*) AS veces, bool_and(consulta_sql LIKE '%''customerId'', ss.customer_id,%') AS trae_cliente
--   FROM public.sql_queries WHERE "path" = '/listShopSaleV4' GROUP BY "path";
--
-- -- Ventas con cliente registrado vs. manual
-- SELECT (customer_id IS NOT NULL) AS registrado, COUNT(*) FROM shop_sale GROUP BY 1;
--
-- #############################################################################
-- ROLLBACK
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" = '/listShopSaleV4';
-- #############################################################################
