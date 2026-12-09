-- =============================================================================
-- Migración: detalle de movimientos en los listados de inventario
--            (agregados a EMB-ANY-007, EMB-ANY-008 y EMB-ANY-009)
-- Fecha: 2026-11-23
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITOS:
--   1. 2026-11-05-fecha-de-accion-inventario.sql   (columna action_date)
--   2. 2026-11-05-productor-en-registro-producto-terminado.sql
--                                                   (columna producer_customer_id)
--
-- Los tres botones del listado ("Ver ingresos", "Ver registros", "Ver pedidos")
-- muestran, debajo de cada producto, los movimientos más recientes hasta que su
-- suma iguale o supere la cantidad actual. Esta migración amplía QUÉ movimientos
-- entran y les pone una abreviatura (kind) para que el front la muestre.
--
-- -----------------------------------------------------------------------------
-- 1) /retrieveInventoryManualEntriesV2 — materia prima y material de empaque
--      ING = ingreso manual           (action_type 2, add_rm_manual)
--      REG = pedido verificado        (action_type 1, register_rm_by_order)
--    Orden: FECHA DE ACCIÓN. Los pedidos no tienen fecha de acción y usan la de
--    verificación (creation_date del movimiento: se inserta en la misma
--    transacción que verifica el pedido). Los ingresos manuales anteriores a la
--    columna action_date también usan su fecha de registro.
--    El movimiento del pedido no guarda a qué pedido pertenece: no hay número.
--
-- 2) /retrieveInventoryProductRegistrationsV2 — producto terminado y abarrotes
--      REG = registro (pantalla Registrar)   (action_type 5)
--      AGR = agregar (botón Agregar)         (action_type 6)
--      DEV = devolución                      (action_type 15: pedido devuelto
--                                             "En camino"; 18: devuelto desde
--                                             tienda)
--    Orden: FECHA DE ACCIÓN, y la de registro donde no hay (devoluciones y
--    movimientos anteriores a la columna). El productor viaja como antes.
--
-- 3) /retrieveStoreInventoryOrdersV2 — inventario de tienda
--      REG = pedido recibido               (product_for_sale_store_order, 22)
--      AGR = ingreso manual                (action_type 12, add_pfs_manual)
--      CAN = reingreso por venta cancelada (action_type 16)
--    Orden: fecha de recepción del pedido (received_date, y para los históricos
--    updated_date / creation_date, igual que la V1) o fecha de registro del
--    movimiento. En tienda no hay fecha de acción.
--    La cantidad del pedido se convierte a la medida del elemento; la de los
--    movimientos ya viene en esa medida (add_inventory_element la normaliza).
-- -----------------------------------------------------------------------------
--
-- FECHA QUE SE DEVUELVE ("date", 'YYYY-MM-DD')
--   Es la misma fecha por la que se ordena, como DÍA en hora de Guatemala.
--   creation_date es timestamp SIN zona y guarda hora UTC, por eso se convierte
--   con AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala' antes de ::date.
--
-- FILTRO
--   El front llama con {"x": {"inventory_type": ..., "unit_name": ...}}. El
--   backend concatena el WHERE al final: todo el cálculo vive en la subconsulta
--   "x" y la consulta exterior no tiene WHERE propio.
--
-- ENFOQUE 100% ADITIVO: endpoints nuevos, de solo lectura. Las V1 quedan
-- intactas. El SQL va con dollar-quoting ($sql$) para no duplicar comillas.
--
-- Versiones que nacen acá:
--   /retrieveInventoryManualEntries         -> V2
--   /retrieveInventoryProductRegistrations  -> V2
--   /retrieveStoreInventoryOrders           -> V2
-- =============================================================================


-- #############################################################################
-- 1) Materia prima y material de empaque: ING / REG
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/retrieveInventoryManualEntriesV2';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveInventoryManualEntriesV2','/retrieveInventoryManualEntriesV2',$sql$SELECT json_agg(
    json_build_object(
        'elementId', x.element_fk,
        'quantity', x.quantity,
        'entries', x.entries
    )
) as json_result
FROM (
    SELECT ie.element_fk,
           ie.quantity,
           i.inventory_type,
           i.unit_name,
           (
               SELECT json_agg(
                   json_build_object(
                       'id', e.id,
                       'kind', e.kind,
                       'quantity', e.quantity,
                       'remaining', least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0)),
                       'measure', e.measure_name,
                       'date', to_char(e.sort_date, 'YYYY-MM-DD'),
                       'creationDate', e.creation_date,
                       'comment', e."comment"
                   ) ORDER BY e.sort_date DESC, e.creation_date DESC, e.id DESC
               )
               FROM (
                   SELECT b.*,
                          sum(b.quantity) OVER (
                              ORDER BY b.sort_date DESC, b.creation_date DESC, b.id DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM (
                       SELECT a.id, a.quantity, a.creation_date, a."comment",
                              m."name" AS measure_name,
                              CASE a.action_type_id WHEN 1 THEN 'REG' ELSE 'ING' END AS kind,
                              coalesce(a.action_date,
                                       (a.creation_date AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::date) AS sort_date
                       FROM inventory_element_action a
                       LEFT JOIN measure m ON m.id = a.measure_id
                       WHERE a.source_inventory_element_id = ie.id
                         AND a.action_type_id IN (1, 2)
                   ) b
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    WHERE ie.quantity > 0
) x$sql$,'inventory_element_action','POST');


-- #############################################################################
-- 2) Producto terminado y abarrotes: REG / AGR / DEV
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/retrieveInventoryProductRegistrationsV2';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveInventoryProductRegistrationsV2','/retrieveInventoryProductRegistrationsV2',$sql$SELECT json_agg(
    json_build_object(
        'elementId', x.element_fk,
        'quantity', x.quantity,
        'entries', x.entries
    )
) as json_result
FROM (
    SELECT ie.element_fk,
           ie.quantity,
           i.inventory_type,
           i.unit_name,
           (
               SELECT json_agg(
                   json_build_object(
                       'id', e.id,
                       'kind', e.kind,
                       'quantity', e.quantity,
                       'remaining', least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0)),
                       'measure', e.measure_name,
                       'date', to_char(e.sort_date, 'YYYY-MM-DD'),
                       'creationDate', e.creation_date,
                       'comment', e."comment",
                       'producer', (SELECT pc."name" FROM customer pc WHERE pc.id = e.producer_customer_id)
                   ) ORDER BY e.sort_date DESC, e.creation_date DESC, e.id DESC
               )
               FROM (
                   SELECT b.*,
                          sum(b.quantity) OVER (
                              ORDER BY b.sort_date DESC, b.creation_date DESC, b.id DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM (
                       SELECT a.id, a.quantity, a.creation_date, a."comment", a.producer_customer_id,
                              m."name" AS measure_name,
                              CASE a.action_type_id WHEN 5 THEN 'REG' WHEN 6 THEN 'AGR' ELSE 'DEV' END AS kind,
                              coalesce(a.action_date,
                                       (a.creation_date AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::date) AS sort_date
                       FROM inventory_element_action a
                       LEFT JOIN measure m ON m.id = a.measure_id
                       WHERE a.source_inventory_element_id = ie.id
                         AND a.action_type_id IN (5, 6, 15, 18)
                   ) b
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    WHERE ie.quantity > 0
) x$sql$,'inventory_element_action','POST');


-- #############################################################################
-- 3) Inventario de tienda: REG / AGR / CAN
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrdersV2';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveStoreInventoryOrdersV2','/retrieveStoreInventoryOrdersV2',$sql$SELECT json_agg(
    json_build_object(
        'elementId', x.element_fk,
        'quantity', x.quantity,
        'entries', x.entries
    )
) as json_result
FROM (
    SELECT ie.element_fk,
           ie.quantity,
           i.inventory_type,
           i.unit_name,
           (
               SELECT json_agg(
                   json_build_object(
                       'kind', e.kind,
                       'orderId', e.order_id,
                       'orderNumber', e.order_number,
                       'quantity', e.quantity,
                       'remaining', least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0)),
                       'date', to_char((e.ts AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::date, 'YYYY-MM-DD')
                   ) ORDER BY e.ts DESC, e.tiebreak DESC
               )
               FROM (
                   SELECT u.*,
                          sum(u.quantity) OVER (
                              ORDER BY u.ts DESC, u.tiebreak DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM (
                       -- Pedidos recibidos; un producto repetido en el pedido suma en una línea
                       SELECT 'REG'::text AS kind,
                              so.id::text AS order_id,
                              so.order_number::bigint AS order_number,
                              coalesce(so.received_date, so.updated_date, so.creation_date) AS ts,
                              so.order_number::bigint AS tiebreak,
                              sum(soe.quantity * m.unit_base_quantity / iem.unit_base_quantity) AS quantity
                       FROM product_for_sale_store_order_element soe
                       JOIN product_for_sale_store_order so ON so.id = soe.pfsso_id
                       JOIN measure m ON m.id = soe.measure_id
                       WHERE soe.product_for_sale_id = ie.element_fk
                         AND so.establishment_id::text = i.unit_name
                         AND so.store_status_id = 22
                       GROUP BY so.id, so.order_number, so.received_date, so.updated_date, so.creation_date
                       UNION ALL
                       -- Ingresos manuales y reingresos por venta cancelada
                       SELECT CASE a.action_type_id WHEN 12 THEN 'AGR' ELSE 'CAN' END,
                              NULL::text,
                              NULL::bigint,
                              a.creation_date,
                              a.id::bigint,
                              a.quantity
                       FROM inventory_element_action a
                       WHERE a.source_inventory_element_id = ie.id
                         AND a.action_type_id IN (12, 16)
                   ) u
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    JOIN measure iem ON iem.id = ie.measure_id
    WHERE ie.quantity > 0
) x$sql$,'product_for_sale_store_order','POST');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Los 3 endpoints existen una sola vez
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/retrieveInventoryManualEntriesV2',
--                   '/retrieveInventoryProductRegistrationsV2',
--                   '/retrieveStoreInventoryOrdersV2')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Valores reales del filtro
-- SELECT DISTINCT inventory_type, unit_name FROM inventory ORDER BY 1, 2;
--
-- -- Probar cada uno: copiar consulta_sql y agregar al final, por ejemplo
-- --   WHERE x.inventory_type = 'raw_material' AND x.unit_name = '<unit_name>'
-- --   WHERE x.inventory_type = 'finished_product' AND x.unit_name = 'bodega'
-- --   WHERE x.inventory_type = 'product_for_sale' AND x.unit_name = '<establishment_id>'
-- SELECT "path", consulta_sql FROM public.sql_queries
--  WHERE "path" IN ('/retrieveInventoryManualEntriesV2',
--                   '/retrieveInventoryProductRegistrationsV2',
--                   '/retrieveStoreInventoryOrdersV2');
-- #############################################################################
