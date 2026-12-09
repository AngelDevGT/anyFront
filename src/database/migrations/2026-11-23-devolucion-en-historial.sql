-- =============================================================================
-- Migración: inventario que devuelve y que recibe en las devoluciones del
--            historial de acciones (EMB-ANY-014)
-- Fecha: 2026-11-23
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITO: 2026-11-05-productor-en-registro-producto-terminado.sql
--   (crea /retriveFinishedProductInventoryActionsV3, de la que se deriva la V4).
--
-- QUÉ ES UNA DEVOLUCIÓN
--   17 remove_pfs_by_devolution          sale del inventario de la TIENDA
--   18 add_fp_by_devolution_from_store   entra a BODEGA por esa misma devolución
--   15 add_fp_by_devolution              entra a BODEGA un pedido devuelto cuando
--                                        estaba "En camino" (sale de tránsito)
--
--   return_pfs_to_warehouse inserta la 17 y la 18 por separado y ninguna guarda
--   a la otra: inventory_element_action.target_inventory_element_id existe pero
--   nunca se llenó. Desde la bodega no se sabía qué tienda devolvió.
--
-- HACIA ADELANTE — procedures _v2
--   return_pfs_to_warehouse_v2 hace lo mismo que la v1 (misma validación, mismas
--   acciones 17 y 18) y además liga los dos movimientos:
--     17.target_inventory_element_id = elemento de BODEGA que recibió
--     18.target_inventory_element_id = elemento de la TIENDA que devolvió
--   Los ids salen de currval() de la secuencia, que es local a la sesión.
--   multi_return_pfs_to_warehouse_v2 es la v1 llamando a la _v2.
--
-- DEVOLUCIONES ANTERIORES — emparejamiento en la consulta (no se modifican datos)
--   La v1 inserta la 17 e inmediatamente la 18, en la misma transacción. Por eso
--   la 17 de una 18 es la fila con id = 18.id - 1, acción 17, misma fecha de
--   registro (timestamp de la transacción) y mismo usuario. Se usa solo cuando
--   la 18 no tiene target_inventory_element_id.
--
-- QUÉ DEVUELVE EL HISTORIAL (claves nuevas, null en lo que no es devolución)
--   returnFrom: 17 -> la tienda del propio movimiento
--               18 -> la tienda ligada o emparejada
--               15 -> 'En tránsito'
--   returnTo:   'Bodega' en las tres
--   Van como expresiones en el SELECT, no como JOIN: el backend concatena el
--   WHERE de los filtros al final del FROM.
--
-- ENFOQUE 100% ADITIVO: procedures y endpoints nuevos; v1 / V1 / V3 intactos.
--
-- Versiones que nacen acá:
--   return_pfs_to_warehouse            -> return_pfs_to_warehouse_v2
--   multi_return_pfs_to_warehouse      -> multi_return_pfs_to_warehouse_v2
--   /returnPFSToWarehouse              -> V2
--   /multiReturnPFSToWarehouse         -> V2
--   /retriveProductForSaleInventoryActions    -> V2
--   /retriveFinishedProductInventoryActionsV3 -> V4
-- =============================================================================


-- #############################################################################
-- PASO 1 — Procedures
-- #############################################################################

CREATE OR REPLACE PROCEDURE public.return_pfs_to_warehouse_v2(
    IN _inventory_type text,
    IN _unit_name text,
    IN _element_fk uuid,
    IN _measure_id integer,
    IN _quantity numeric,
    IN _creator_user_id uuid,
    IN _comment text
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
       SET target_inventory_element_id = _warehouse_element_id
     WHERE id = _store_action_id;
    UPDATE inventory_element_action
       SET target_inventory_element_id = _store_element_id
     WHERE id = _warehouse_action_id;
END;
$procedure$
;

-- Sin bloque EXCEPTION, igual que la v1: un fallo revierte la tanda completa.
CREATE OR REPLACE PROCEDURE public.multi_return_pfs_to_warehouse_v2(IN _data jsonb)
 LANGUAGE plpgsql
AS $procedure$
DECLARE
    item jsonb;
BEGIN
    FOR item IN SELECT * FROM jsonb_array_elements(_data)
    LOOP
        CALL public.return_pfs_to_warehouse_v2(
            item ->> 'inventoryType',
            item ->> 'unitName',
            (item ->> 'elementId')::uuid,
            (item ->> 'measureId')::integer,
            (item ->> 'quantity')::numeric,
            (item ->> 'creatorUserId')::uuid,
            item ->> 'comment'
        );
    END LOOP;
END;
$procedure$
;


-- #############################################################################
-- PASO 2 — Endpoints de escritura
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" IN ('/returnPFSToWarehouseV2', '/multiReturnPFSToWarehouseV2');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('returnPFSToWarehouseV2','/returnPFSToWarehouseV2','call return_pfs_to_warehouse_v2($1, $2, $3::uuid, $4, $5, $6::uuid, $7)','inventory_element','PATCH'),
	 ('multiReturnPFSToWarehouseV2','/multiReturnPFSToWarehouseV2','call multi_return_pfs_to_warehouse_v2($1)','inventory_element','PATCH');


-- #############################################################################
-- PASO 3 — Historiales
--
-- Se derivan con replace() de la fila VIVA, anclados en "'id', iea.id,", igual
-- que las versiones anteriores.
-- #############################################################################

-- 3.a Tienda: /retriveProductForSaleInventoryActions -> V2
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveProductForSaleInventoryActionsV2','/retriveProductForSaleInventoryActionsV2',
       replace(consulta_sql,
           '''id'', iea.id,',
           '''id'', iea.id,
    	''returnFrom'', CASE iea.action_type_id
    	    WHEN 15 THEN ''En tránsito''
    	    WHEN 17 THEN (SELECT e."name" FROM establishment e WHERE e.id::text = i.unit_name)
    	    WHEN 18 THEN (SELECT e."name"
    	                    FROM inventory_element rie
    	                    JOIN inventory ri ON ri.id = rie.inventory_id
    	                    JOIN establishment e ON e.id::text = ri.unit_name
    	                   WHERE rie.id = coalesce(iea.target_inventory_element_id,
    	                         (SELECT p.source_inventory_element_id
    	                            FROM inventory_element_action p
    	                           WHERE p.id = iea.id - 1
    	                             AND p.action_type_id = 17
    	                             AND p.creation_date = iea.creation_date
    	                             AND p.creator_user_id = iea.creator_user_id)))
    	END,
    	''returnTo'', CASE WHEN iea.action_type_id IN (15, 17, 18) THEN ''Bodega'' END,'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveProductForSaleInventoryActions'
  AND consulta_sql LIKE '%''id'', iea.id,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveProductForSaleInventoryActionsV2');

-- 3.b Producto terminado y abarrotes: /retriveFinishedProductInventoryActionsV3 -> V4
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveFinishedProductInventoryActionsV4','/retriveFinishedProductInventoryActionsV4',
       replace(consulta_sql,
           '''id'', iea.id,',
           '''id'', iea.id,
    	''returnFrom'', CASE iea.action_type_id
    	    WHEN 15 THEN ''En tránsito''
    	    WHEN 17 THEN (SELECT e."name" FROM establishment e WHERE e.id::text = i.unit_name)
    	    WHEN 18 THEN (SELECT e."name"
    	                    FROM inventory_element rie
    	                    JOIN inventory ri ON ri.id = rie.inventory_id
    	                    JOIN establishment e ON e.id::text = ri.unit_name
    	                   WHERE rie.id = coalesce(iea.target_inventory_element_id,
    	                         (SELECT p.source_inventory_element_id
    	                            FROM inventory_element_action p
    	                           WHERE p.id = iea.id - 1
    	                             AND p.action_type_id = 17
    	                             AND p.creation_date = iea.creation_date
    	                             AND p.creator_user_id = iea.creator_user_id)))
    	END,
    	''returnTo'', CASE WHEN iea.action_type_id IN (15, 17, 18) THEN ''Bodega'' END,'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveFinishedProductInventoryActionsV3'
  AND consulta_sql LIKE '%''id'', iea.id,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveFinishedProductInventoryActionsV4');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Procedures
-- SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
--  WHERE n.nspname = 'public'
--    AND p.proname IN ('return_pfs_to_warehouse_v2', 'multi_return_pfs_to_warehouse_v2');
--
-- -- Los 4 endpoints existen una sola vez (4 filas, veces = 1). Si falta un
-- -- historial, la versión de origen no existe o no tiene el ancla.
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/returnPFSToWarehouseV2', '/multiReturnPFSToWarehouseV2',
--                   '/retriveProductForSaleInventoryActionsV2',
--                   '/retriveFinishedProductInventoryActionsV4')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Emparejamiento de las devoluciones anteriores: cada 18 con su tienda.
-- -- "tienda" vacía = no se encontró la 17 (revisar esos casos a mano).
-- SELECT d.id, d.creation_date, d.quantity, e."name" AS tienda
--   FROM inventory_element_action d
--   LEFT JOIN inventory_element_action p
--          ON p.id = d.id - 1 AND p.action_type_id = 17
--         AND p.creation_date = d.creation_date AND p.creator_user_id = d.creator_user_id
--   LEFT JOIN inventory_element rie ON rie.id = coalesce(d.target_inventory_element_id, p.source_inventory_element_id)
--   LEFT JOIN inventory ri ON ri.id = rie.inventory_id
--   LEFT JOIN establishment e ON e.id::text = ri.unit_name
--  WHERE d.action_type_id = 18
--  ORDER BY d.id DESC LIMIT 50;
--
-- -- Después de una devolución con la V2: los dos movimientos quedan ligados
-- SELECT id, action_type_id, source_inventory_element_id, target_inventory_element_id
--   FROM inventory_element_action
--  WHERE action_type_id IN (17, 18)
--  ORDER BY id DESC LIMIT 4;
-- #############################################################################
