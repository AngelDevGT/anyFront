-- =============================================================================
-- Migración D: fase 3 del historial de inventario
--              (EMB-ANY-017, 005, 008, 009 y 014 pendientes)
-- Fecha: 2026-12-07
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front y DESPUÉS de la migración A
--            (2026-12-07-bloqueo-por-cierre-y-pagos.sql), que crea
--            inventory_element_action.pfs_store_order_id.
--
-- REQUISITOS: 2026-12-07-bloqueo-por-cierre-y-pagos.sql (columna del pedido, 009)
--             2026-11-23-* (V4 / V2 de los historiales y del detalle)
--             2026-11-05-fecha-de-accion-inventario.sql (action_date)
--
-- Todas tocan los mismos historiales, así que se crea UNA versión nueva de cada
-- lectura con todos los campos:
--
--   Lectura actual                                 Nueva   Agrega
--   /retriveRawMaterialInventoryActionsV3          V4      resultingQuantity
--   /retrivePackagingMaterialInventoryActionsV3    V4      resultingQuantity
--   /retriveFinishedProductInventoryActionsV4      V5      resultingQuantity, consumptionStore (014),
--                                                          actionTypeId
--   /retriveProductForSaleInventoryActionsV2       V3      resultingQuantity, actionDate (005),
--                                                          storeOrder (009), actionTypeId
--   /retrieveInventoryProductRegistrationsV2       V3      store y actionTypeId en DEV (008)
--   /retrieveStoreInventoryOrdersV2                V3      pedido del CAN (009), AGR por
--                                                          fecha de acción (005)
--
-- -----------------------------------------------------------------------------
-- 017 — EXISTENCIA RESULTANTE
-- -----------------------------------------------------------------------------
-- Columna inventory_element_action.resulting_quantity numeric(12,5) NULL y un
-- trigger BEFORE INSERT que la llena con inventory_element.quantity del elemento
-- origen de la acción. Funciona porque add_inventory_element y
-- remove_inventory_element hacen el UPDATE de inventory_element (fila bloqueada)
-- ANTES del INSERT de la acción, en la misma transacción: el trigger lee la
-- existencia ya actualizada. En una devolución hay dos acciones, una por
-- inventario, y cada una toma la de su propio elemento.
--   * Se guarda en la medida del elemento de inventario (la misma de quantity de
--     la acción): resultante - cantidad = existencia anterior.
--   * inventory_element.quantity es numeric(12,2): la existencia queda redondeada
--     a 2 decimales aunque la cantidad de la acción tenga 5.
--   * La función NO lanza errores: si algo falla, la acción se registra igual sin
--     el dato (EXCEPTION WHEN OTHERS THEN RETURN NEW).
--   * Las acciones anteriores quedan en NULL; no se reconstruyen.
--   * No se tocan los procedures de inventario (hay más de 15). Se quita con
--     DROP TRIGGER.
--
-- -----------------------------------------------------------------------------
-- 014 — TIENDA EN LOS CONSUMOS DE BODEGA (solo consulta)
-- -----------------------------------------------------------------------------
-- A cada acción 8 se le busca su pedido por fecha EXACTA, porque los procedures
-- usan CURRENT_TIMESTAMP en la misma transacción que escribe el pedido:
--   pase a "Listo"                    pedido.ready_date    = acción.creation_date
--   consumo por edición del pedido    pedido.updated_date  = acción.creation_date
--   consumo directo (confirmar y rec.) pedido.received_date = acción.creation_date
-- y el pedido contiene el producto terminado de la acción. Si no hay coincidencia
-- o hay más de un pedido distinto, consumptionStore queda en null (el front
-- muestra "--"): no se adivina.
--
-- -----------------------------------------------------------------------------
-- 008 — PRODUCTOR EN REG Y TIENDA EN DEV
-- -----------------------------------------------------------------------------
-- La V2 de "Ver registros" ya devolvía 'producer' por entrada (subconsulta sobre
-- producer_customer_id), así que REG no necesita cambios en la consulta: el front
-- solo lo muestra. La V3 agrega a cada entrada:
--   store         tienda de la devolución: 18 = tienda que devolvió (id seguido,
--                 igual que el historial V4); 15 = tienda del pedido devuelto
--                 estando "En camino" (pedido cuyo updated_date = fecha de la
--                 acción y contiene el producto)
--   actionTypeId  15 o 18 (5 y 6 en REG y AGR), para que el front diferencie
--                 "En tránsito" de "desde tienda"
--
-- -----------------------------------------------------------------------------
-- 009 — CAN ASOCIADO AL PEDIDO
-- -----------------------------------------------------------------------------
-- Las lecturas solo leen inventory_element_action.pfs_store_order_id, sin
-- calcular nada. Las cancelaciones HISTÓRICAS quedan sin pedido (el front muestra
-- "CAN · Sin pedido"); solo las hechas con /cancelShopHistoryV2 lo guardan.
--
-- -----------------------------------------------------------------------------
-- 005 — FECHA DE ACCIÓN EN TIENDA
-- -----------------------------------------------------------------------------
-- (lecturas: actionDate en la V3 de la tienda; AGR de "Ver pedidos" ordenado por
-- fecha de acción)
-- Ingresar y Retirar en tienda pasan a /addRemoveInventoryElementV2 y
-- /multiAddRemoveInventoryElementV2 (ya existen, reciben actionDate): no requiere
-- migración. Devolver sí: return_pfs_to_warehouse_v3 y
-- multi_return_pfs_to_warehouse_v3 (clones de la v2) ponen action_date en LAS DOS
-- acciones de la devolución (la salida de tienda y la entrada a bodega).
--   /returnPFSToWarehouseV2       -> V3   ($8 = actionDate, 'YYYY-MM-DD' o vacío)
--   /multiReturnPFSToWarehouseV2  -> V3   (cada elemento trae "actionDate")
--
-- ENFOQUE 100% ADITIVO: lecturas y procedures nuevos (las versiones anteriores
-- intactas), una columna NULL y un trigger. Cada clon parte de la fila VIVA y
-- verifica que cada ancla aparezca EXACTAMENTE una vez; si no, la migración se
-- detiene sin insertar nada.
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a Requisito de la migración A: la columna del pedido debe existir (1 fila).
SELECT column_name FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'inventory_element_action'
   AND column_name IN ('pfs_store_order_id', 'action_date', 'producer_customer_id');
-- Deben salir las 3. Si falta pfs_store_order_id, correr primero la migración A.

-- 0.b Las 6 lecturas de origen existen y traen el ancla "'id', iea.id," una vez
--     (las 4 de historial). Las otras 2 se validan en el clon.
SELECT "path",
       (length(consulta_sql) - length(replace(consulta_sql, '''id'', iea.id,', ''))) / length('''id'', iea.id,') AS veces_ancla_id
  FROM public.sql_queries
 WHERE "path" IN ('/retriveRawMaterialInventoryActionsV3', '/retrivePackagingMaterialInventoryActionsV3',
                  '/retriveFinishedProductInventoryActionsV4', '/retriveProductForSaleInventoryActionsV2',
                  '/retrieveInventoryProductRegistrationsV2', '/retrieveStoreInventoryOrdersV2')
 ORDER BY "path";

-- 0.c 014: consumos de bodega (acción 8) y cuántos pedidos distintos coinciden
--     por fecha exacta. 0 pedidos = se mostrará "--"; mas de 1 = ambiguo ("--").
--     Si hay muchos de esos, avisar: habría que guardar el pedido en la acción
--     (mismo esquema que la 009).
SELECT n_pedidos, count(*) AS consumos
  FROM (
    SELECT iea.id,
           (SELECT count(DISTINCT so.id)
              FROM product_for_sale_store_order so
              JOIN product_for_sale_store_order_element soe ON soe.pfsso_id = so.id
              JOIN product_for_sale pfs ON pfs.id = soe.product_for_sale_id
             WHERE pfs.finished_product_id = ie.element_fk
               AND (so.ready_date = iea.creation_date
                    OR so.updated_date = iea.creation_date
                    OR so.received_date = iea.creation_date)) AS n_pedidos
      FROM inventory_element_action iea
      JOIN inventory_element ie ON ie.id = iea.source_inventory_element_id
     WHERE iea.action_type_id = 8
  ) t
 GROUP BY n_pedidos ORDER BY n_pedidos;

-- 0.d 008: devoluciones en tránsito (acción 15): cuántas se empatan con un pedido.
SELECT n_pedidos, count(*) AS devoluciones
  FROM (
    SELECT iea.id,
           (SELECT count(DISTINCT so.id)
              FROM product_for_sale_store_order so
              JOIN product_for_sale_store_order_element soe ON soe.pfsso_id = so.id
              JOIN product_for_sale pfs ON pfs.id = soe.product_for_sale_id
             WHERE pfs.finished_product_id = ie.element_fk
               AND so.updated_date = iea.creation_date) AS n_pedidos
      FROM inventory_element_action iea
      JOIN inventory_element ie ON ie.id = iea.source_inventory_element_id
     WHERE iea.action_type_id = 15
  ) t
 GROUP BY n_pedidos ORDER BY n_pedidos;

-- 0.e Nada de esto debe existir todavía (0 filas la primera vez).
SELECT 'columna' AS tipo, column_name AS nombre FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'inventory_element_action' AND column_name = 'resulting_quantity'
UNION ALL
SELECT 'trigger', tgname FROM pg_trigger WHERE tgname = 'trg_iea_resulting_quantity' AND NOT tgisinternal
UNION ALL
SELECT 'endpoint', "path" FROM public.sql_queries
 WHERE "path" IN ('/retriveRawMaterialInventoryActionsV4', '/retrivePackagingMaterialInventoryActionsV4',
                  '/retriveFinishedProductInventoryActionsV5', '/retriveProductForSaleInventoryActionsV3',
                  '/retrieveInventoryProductRegistrationsV3', '/retrieveStoreInventoryOrdersV3');


BEGIN;

-- Requisito: la migración A
DO $do$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'public' AND table_name = 'inventory_element_action'
                      AND column_name = 'pfs_store_order_id') THEN
        RAISE EXCEPTION 'Falta inventory_element_action.pfs_store_order_id: correr primero 2026-12-07-bloqueo-por-cierre-y-pagos.sql';
    END IF;
END
$do$;


-- #############################################################################
-- PASO 1 — 017: columna y trigger de la existencia resultante
-- #############################################################################

ALTER TABLE public.inventory_element_action
    ADD COLUMN IF NOT EXISTS resulting_quantity numeric(12, 5) NULL;

COMMENT ON COLUMN public.inventory_element_action.resulting_quantity IS
    'Existencia del elemento origen DESPUES de la acción, en la medida del elemento (la misma de quantity). La llena el trigger trg_iea_resulting_quantity. NULL en las acciones anteriores a 2026-12-07.';

CREATE OR REPLACE FUNCTION public.set_iea_resulting_quantity()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
    IF NEW.resulting_quantity IS NULL THEN
        SELECT ie.quantity
          INTO NEW.resulting_quantity
          FROM public.inventory_element ie
         WHERE ie.id = NEW.source_inventory_element_id;
    END IF;
    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        -- Nunca bloquear un movimiento de inventario por este dato
        RETURN NEW;
END;
$function$
;

DO $do$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_trigger
                    WHERE tgname = 'trg_iea_resulting_quantity'
                      AND tgrelid = 'public.inventory_element_action'::regclass
                      AND NOT tgisinternal) THEN
        CREATE TRIGGER trg_iea_resulting_quantity
            BEFORE INSERT ON public.inventory_element_action
            FOR EACH ROW
            EXECUTE FUNCTION public.set_iea_resulting_quantity();
    END IF;
END
$do$;


-- #############################################################################
-- PASO 2 — Función auxiliar de clonado (temporal, vive solo en esta sesión)
--
-- clone_query(origen, destino, patrones, reemplazos, es_regex)
--   * Si el destino ya existe, no hace nada (idempotente).
--   * Cada patrón tiene que aparecer EXACTAMENTE una vez en el origen; si no,
--     lanza una excepción y no inserta nada.
--   * es_regex = true usa regexp_replace (para tolerar espacios y saltos de línea
--     que no se pueden ver desde el repositorio); false usa replace literal.
-- #############################################################################

CREATE OR REPLACE FUNCTION pg_temp.clone_query(
    _from text, _to text, _pats text[], _news text[], _is_regex boolean[])
RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE
    _src text;
    _n int;
    i int;
BEGIN
    IF EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = _to) THEN
        RAISE NOTICE '% ya existe: no se hace nada', _to;
        RETURN;
    END IF;

    SELECT consulta_sql INTO _src FROM public.sql_queries WHERE "path" = _from;
    IF _src IS NULL THEN
        RAISE EXCEPTION 'No existe % : no hay de dónde derivar %', _from, _to;
    END IF;

    FOR i IN 1 .. array_length(_pats, 1) LOOP
        IF _is_regex[i] THEN
            SELECT count(*) INTO _n FROM regexp_matches(_src, _pats[i], 'g');
        ELSE
            _n := (length(_src) - length(replace(_src, _pats[i], ''))) / length(_pats[i]);
        END IF;
        IF _n <> 1 THEN
            RAISE EXCEPTION 'El ancla % aparece % veces en % (se esperaba 1). Revisar a mano.', _pats[i], _n, _from;
        END IF;
        IF _is_regex[i] THEN
            _src := regexp_replace(_src, _pats[i], _news[i]);
        ELSE
            _src := replace(_src, _pats[i], _news[i]);
        END IF;
    END LOOP;

    INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
    SELECT ltrim(_to, '/'), _to, _src, principal_table, "type"
      FROM public.sql_queries
     WHERE "path" = _from;
END
$fn$;


-- #############################################################################
-- PASO 3 — Historiales de materia prima y material de empaque (017)
-- #############################################################################

SELECT pg_temp.clone_query('/retriveRawMaterialInventoryActionsV3', '/retriveRawMaterialInventoryActionsV4',
    ARRAY[$q$'id', iea.id,$q$],
    ARRAY[$q$'id', iea.id,
    	'resultingQuantity', iea.resulting_quantity,$q$],
    ARRAY[false]);

SELECT pg_temp.clone_query('/retrivePackagingMaterialInventoryActionsV3', '/retrivePackagingMaterialInventoryActionsV4',
    ARRAY[$q$'id', iea.id,$q$],
    ARRAY[$q$'id', iea.id,
    	'resultingQuantity', iea.resulting_quantity,$q$],
    ARRAY[false]);


-- #############################################################################
-- PASO 4 — Historial de producto terminado y abarrotes (017 + 014)
--
-- consumptionStore: solo para la acción 8; { name, orderNumber } del único pedido
-- que coincide por fecha exacta. Subconsulta correlacionada: no toca el FROM.
-- #############################################################################

SELECT pg_temp.clone_query('/retriveFinishedProductInventoryActionsV4', '/retriveFinishedProductInventoryActionsV5',
    ARRAY[$q$'id', iea.id,$q$],
    ARRAY[$q$'id', iea.id,
    	'actionTypeId', iea.action_type_id,
    	'resultingQuantity', iea.resulting_quantity,
    	'consumptionStore', CASE WHEN iea.action_type_id = 8 THEN (
    	    SELECT CASE WHEN count(DISTINCT so14.id) = 1
    	                THEN json_build_object('name', min(e14."name"), 'orderNumber', min(so14.order_number))
    	           END
    	      FROM product_for_sale_store_order so14
    	      JOIN product_for_sale_store_order_element soe14 ON soe14.pfsso_id = so14.id
    	      JOIN product_for_sale pfs14 ON pfs14.id = soe14.product_for_sale_id
    	      JOIN establishment e14 ON e14.id = so14.establishment_id
    	     WHERE pfs14.finished_product_id = ie.element_fk
    	       AND (so14.ready_date = iea.creation_date
    	            OR so14.updated_date = iea.creation_date
    	            OR so14.received_date = iea.creation_date)
    	) END,$q$],
    ARRAY[false]);


-- #############################################################################
-- PASO 5 — Historial de tienda (017 + 005 + 009)
--
-- actionDate como texto 'YYYY-MM-DD' (es un día, no un instante), igual que en
-- los otros historiales. storeOrder: el pedido guardado por cancel_shop_sale_v2
-- (null en cancelaciones históricas y en todo lo que no sea CAN).
-- #############################################################################

SELECT pg_temp.clone_query('/retriveProductForSaleInventoryActionsV2', '/retriveProductForSaleInventoryActionsV3',
    ARRAY[$q$'id', iea.id,$q$],
    ARRAY[$q$'id', iea.id,
    	'actionTypeId', iea.action_type_id,
    	'resultingQuantity', iea.resulting_quantity,
    	'actionDate', to_char(iea.action_date, 'YYYY-MM-DD'),
    	'storeOrder', CASE WHEN iea.pfs_store_order_id IS NULL THEN NULL ELSE (
    	    SELECT json_build_object(
    	               'id', so9.id,
    	               'orderNumber', so9.order_number,
    	               'date', to_char((coalesce(so9.received_date, so9.updated_date, so9.creation_date)
    	                                AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::date, 'YYYY-MM-DD'))
    	      FROM product_for_sale_store_order so9
    	     WHERE so9.id = iea.pfs_store_order_id
    	) END,$q$],
    ARRAY[false]);


-- #############################################################################
-- PASO 6 — "Ver registros" del producto terminado (008)
--
-- Dos cambios sobre la V2, ambos dentro del SELECT más interno y de la clave
-- 'producer' (no se toca ningún FROM de primer nivel):
--   * el SELECT interno suma store_name y action_type_id
--   * cada entrada trae 'store' y 'actionTypeId'
-- #############################################################################

SELECT pg_temp.clone_query('/retrieveInventoryProductRegistrationsV2', '/retrieveInventoryProductRegistrationsV3',
    ARRAY[
        $q$'producer', (SELECT pc."name" FROM customer pc WHERE pc.id = e.producer_customer_id)$q$,
        $q$SELECT a.id, a.quantity, a.creation_date, a."comment", a.producer_customer_id,$q$
    ],
    ARRAY[
        $q$'producer', (SELECT pc."name" FROM customer pc WHERE pc.id = e.producer_customer_id),
                       'store', e.store_name,
                       'actionTypeId', e.action_type_id$q$,
        $q$SELECT a.id, a.quantity, a.creation_date, a."comment", a.producer_customer_id,
                              a.action_type_id,
                              CASE a.action_type_id
                                  WHEN 18 THEN (SELECT se18."name"
                                                  FROM inventory_element rie
                                                  JOIN inventory ri ON ri.id = rie.inventory_id
                                                  JOIN establishment se18 ON se18.id::text = ri.unit_name
                                                 WHERE rie.id = coalesce(a.target_inventory_element_id,
                                                       (SELECT p.source_inventory_element_id
                                                          FROM inventory_element_action p
                                                         WHERE p.id = a.id - 1
                                                           AND p.action_type_id = 17
                                                           AND p.creation_date = a.creation_date
                                                           AND p.creator_user_id = a.creator_user_id)))
                                  WHEN 15 THEN (SELECT CASE WHEN count(DISTINCT so15.id) = 1 THEN min(se15."name") END
                                                  FROM product_for_sale_store_order so15
                                                  JOIN product_for_sale_store_order_element soe15 ON soe15.pfsso_id = so15.id
                                                  JOIN product_for_sale pfs15 ON pfs15.id = soe15.product_for_sale_id
                                                  JOIN establishment se15 ON se15.id = so15.establishment_id
                                                 WHERE pfs15.finished_product_id = ie.element_fk
                                                   AND so15.updated_date = a.creation_date)
                              END AS store_name,$q$
    ],
    ARRAY[false, false]);


-- #############################################################################
-- PASO 7 — "Ver pedidos" del inventario de tienda (009 + 005)
--
-- Sobre la rama de ingresos manuales y reingresos de la V2:
--     SELECT CASE a.action_type_id WHEN 12 THEN 'AGR' ELSE 'CAN' END,
--            NULL::text,          -> order_id    = pedido guardado en la acción
--            NULL::bigint,        -> order_number
--            a.creation_date,     -> ts: en AGR con fecha de acción, ese día con
--                                    la hora de registro (hora de Guatemala)
-- Se usa regexp con \s* porque no se ve desde el repositorio la separación exacta
-- entre líneas de la fila viva.
-- #############################################################################

SELECT pg_temp.clone_query('/retrieveStoreInventoryOrdersV2', '/retrieveStoreInventoryOrdersV3',
    ARRAY[$q$NULL::text,\s*NULL::bigint,\s*a\.creation_date,$q$],
    ARRAY[$q$a.pfs_store_order_id::text,
                              (SELECT so9.order_number::bigint FROM product_for_sale_store_order so9 WHERE so9.id = a.pfs_store_order_id),
                              CASE WHEN a.action_type_id = 12 AND a.action_date IS NOT NULL
                                   THEN ((a.action_date::timestamp
                                          + (a.creation_date AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::time)
                                         AT TIME ZONE 'America/Guatemala') AT TIME ZONE 'UTC'
                                   ELSE a.creation_date
                              END,$q$],
    ARRAY[true]);


-- #############################################################################
-- PASO 8 — 005: devolución de tienda a bodega con fecha de acción
--
-- Clon de return_pfs_to_warehouse_v2 con _action_date. Las dos acciones (17 salida
-- de tienda, 18 entrada a bodega) llevan la misma fecha. Sin bloque EXCEPTION,
-- igual que la v2: un fallo revierte la tanda completa.
-- #############################################################################

CREATE OR REPLACE PROCEDURE public.return_pfs_to_warehouse_v3(
    IN _inventory_type text,
    IN _unit_name text,
    IN _element_fk uuid,
    IN _measure_id integer,
    IN _quantity numeric,
    IN _creator_user_id uuid,
    IN _comment text,
    IN _action_date date
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _finished_product_id UUID;
    _store_action_id INT;
    _warehouse_action_id INT;
    _store_element_id INT;
    _warehouse_element_id INT;
BEGIN
    -- 1. Quitar del inventario de tienda, acción remove_pfs_by_devolution (17)
    CALL remove_inventory_element(
        _inventory_type,
        _unit_name,
        _element_fk,
        _measure_id,
        _quantity,
        _creator_user_id,
        _comment,
        17
    );
    _store_action_id := currval(pg_get_serial_sequence('public.inventory_element_action', 'id'));

    -- 2. Producto terminado del producto para venta
    SELECT finished_product_id
    INTO _finished_product_id
    FROM product_for_sale
    WHERE id = _element_fk;

    IF _finished_product_id IS NULL THEN
        RAISE EXCEPTION 'No se encontró el producto terminado asociado al producto para venta con ID %.', _element_fk;
    END IF;

    -- 3. Agregar al inventario de bodega, acción add_fp_by_devolution_from_store (18)
    CALL add_inventory_element(
        'finished_product',
        'bodega',
        _finished_product_id,
        _measure_id,
        _quantity,
        _creator_user_id,
        _comment,
        18
    );
    _warehouse_action_id := currval(pg_get_serial_sequence('public.inventory_element_action', 'id'));

    -- 4. Ligar los dos movimientos: cada uno apunta al inventario contrario
    SELECT source_inventory_element_id INTO _store_element_id
      FROM inventory_element_action WHERE id = _store_action_id;
    SELECT source_inventory_element_id INTO _warehouse_element_id
      FROM inventory_element_action WHERE id = _warehouse_action_id;

    UPDATE inventory_element_action
       SET target_inventory_element_id = _warehouse_element_id,
           action_date = coalesce(_action_date, action_date)
     WHERE id = _store_action_id;
    UPDATE inventory_element_action
       SET target_inventory_element_id = _store_element_id,
           action_date = coalesce(_action_date, action_date)
     WHERE id = _warehouse_action_id;
END;
$procedure$
;

CREATE OR REPLACE PROCEDURE public.multi_return_pfs_to_warehouse_v3(IN _data jsonb)
 LANGUAGE plpgsql
AS $procedure$
DECLARE
    item jsonb;
BEGIN
    FOR item IN SELECT * FROM jsonb_array_elements(_data)
    LOOP
        CALL public.return_pfs_to_warehouse_v3(
            item ->> 'inventoryType',
            item ->> 'unitName',
            (item ->> 'elementId')::uuid,
            (item ->> 'measureId')::integer,
            (item ->> 'quantity')::numeric,
            (item ->> 'creatorUserId')::uuid,
            item ->> 'comment',
            nullif(item ->> 'actionDate', '')::date
        );
    END LOOP;
END;
$procedure$
;

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'returnPFSToWarehouseV3','/returnPFSToWarehouseV3',
       'call return_pfs_to_warehouse_v3($1, $2, $3::uuid, $4, $5, $6::uuid, $7, nullif($8, '''')::date)','inventory_element','PATCH'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/returnPFSToWarehouseV3');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'multiReturnPFSToWarehouseV3','/multiReturnPFSToWarehouseV3',
       'call multi_return_pfs_to_warehouse_v3($1)','inventory_element','PATCH'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/multiReturnPFSToWarehouseV3');


-- #############################################################################
-- PASO 9 — GUARDIA: las 8 lecturas y escrituras nuevas existen una sola vez
-- #############################################################################

DO $do$
DECLARE
    _n int;
BEGIN
    SELECT count(*) INTO _n FROM public.sql_queries
     WHERE "path" IN ('/retriveRawMaterialInventoryActionsV4', '/retrivePackagingMaterialInventoryActionsV4',
                      '/retriveFinishedProductInventoryActionsV5', '/retriveProductForSaleInventoryActionsV3',
                      '/retrieveInventoryProductRegistrationsV3', '/retrieveStoreInventoryOrdersV3',
                      '/returnPFSToWarehouseV3', '/multiReturnPFSToWarehouseV3');
    IF _n <> 8 THEN
        RAISE EXCEPTION 'Se esperaban 8 endpoints nuevos y hay %', _n;
    END IF;
    RAISE NOTICE 'Migración D OK';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (a) Los 8 endpoints existen una sola vez (8 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/retriveRawMaterialInventoryActionsV4', '/retrivePackagingMaterialInventoryActionsV4',
--                   '/retriveFinishedProductInventoryActionsV5', '/retriveProductForSaleInventoryActionsV3',
--                   '/retrieveInventoryProductRegistrationsV3', '/retrieveStoreInventoryOrdersV3',
--                   '/returnPFSToWarehouseV3', '/multiReturnPFSToWarehouseV3')
--  GROUP BY "path" ORDER BY "path";
--
-- (b) PRUEBA REAL del trigger: hacer un ingreso y una salida de prueba y mirar
--     que resulting_quantity = existencia del elemento (y que inventory_element
--     tiene esa misma cantidad)
-- SELECT iea.id, iea.action_type_id, iea.quantity, iea.resulting_quantity, ie.quantity AS existencia_actual
--   FROM inventory_element_action iea JOIN inventory_element ie ON ie.id = iea.source_inventory_element_id
--  ORDER BY iea.id DESC LIMIT 10;
--
-- (c) Una devolución de tienda a bodega crea 2 acciones, cada una con la
--     existencia de SU inventario (17 = tienda, 18 = bodega)
-- SELECT id, action_type_id, source_inventory_element_id, quantity, resulting_quantity
--   FROM inventory_element_action WHERE action_type_id IN (17, 18) ORDER BY id DESC LIMIT 4;
--
-- (d) Las acciones anteriores quedan en NULL
-- SELECT count(*) FROM inventory_element_action WHERE resulting_quantity IS NULL;
--
-- (e) Cada lectura corre sin error con un filtro real (copiar consulta_sql y
--     agregar al final el WHERE que arma el backend, p. ej. los de la 2026-11-23)
--
-- (f) Los consumos con tienda: el historial V5 de un producto con pedidos entregados
--     debe mostrar consumptionStore en las acciones 8 recientes.
--
-- #############################################################################
-- ROLLBACK
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" IN ('/retriveRawMaterialInventoryActionsV4',
--     '/retrivePackagingMaterialInventoryActionsV4', '/retriveFinishedProductInventoryActionsV5',
--     '/retriveProductForSaleInventoryActionsV3', '/retrieveInventoryProductRegistrationsV3',
--     '/retrieveStoreInventoryOrdersV3');
-- DROP TRIGGER IF EXISTS trg_iea_resulting_quantity ON public.inventory_element_action;
-- DROP FUNCTION IF EXISTS public.set_iea_resulting_quantity();
-- DELETE FROM public.sql_queries WHERE "path" IN ('/returnPFSToWarehouseV3', '/multiReturnPFSToWarehouseV3');
-- DROP PROCEDURE IF EXISTS public.multi_return_pfs_to_warehouse_v3(jsonb);
-- DROP PROCEDURE IF EXISTS public.return_pfs_to_warehouse_v3(text, text, uuid, integer, numeric, uuid, text, date);
-- -- Las columnas resulting_quantity / pfs_store_order_id pueden quedarse (NULL).
-- #############################################################################
