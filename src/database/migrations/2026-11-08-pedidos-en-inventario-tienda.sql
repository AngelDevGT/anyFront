-- =============================================================================
-- Migración: detalle de pedidos en inventario de tiendas
-- Fecha: 2026-11-08
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- Objetivo: en el inventario de cada tienda, debajo de cada producto, mostrar
-- los pedidos recibidos más recientes hasta que su suma iguale o supere la
-- cantidad que hay hoy en inventario, con número de pedido, fecha de recepción
-- y cantidad restante.
--
--   Ejemplo: hay 12.75 y los pedidos son #2 = 10 (el más reciente) y #1 = 20.
--   Se muestra #2 con 10 restantes y #1 con 2.75 restantes.
--
-- QUÉ PEDIDOS CUENTAN
--   Solo los Recibidos en tienda (store_status_id = 22), que es el estado que
--   deja la recepción al mover el inventario (Entregado(16) de bodega). La
--   verificación de bodega no cambia ese estado.
--
-- CÓMO SE CALCULA
--   Del más reciente al más antiguo por FECHA DE RECEPCIÓN, acumulando la
--   cantidad. Un pedido entra si lo acumulado ANTES de él todavía no cubre la
--   cantidad actual. Si todos juntos no alcanzan (por ejemplo, porque hubo
--   ingresos manuales), se muestran todos.
--
--   received_date no se rellenó hacia atrás: para los pedidos históricos se usa
--   updated_date, igual que el detalle de pedido, y como último recurso
--   creation_date.
--
--   Si un producto aparece varias veces en un pedido se suma en una sola línea.
--   La cantidad del pedido puede venir en otra medida (docenas, cajillas...),
--   así que se convierte a la medida del elemento de inventario antes de comparar.
--
-- FILTRO
--   El front llama con {"x": {"inventory_type": ..., "unit_name": ...}}. El
--   backend concatena el WHERE al final: todo el cálculo vive en la subconsulta
--   "x" y la consulta exterior no tiene WHERE propio.
--   En tienda, unit_name es el id del establecimiento como texto.
--
-- No depende de ninguna otra migración de este lote.
--
-- ENFOQUE 100% ADITIVO: endpoint nuevo, de solo lectura. No se toca nada.
--
-- Endpoints que nacen acá:
--   /retrieveStoreInventoryOrders -> nuevo
-- =============================================================================


DELETE FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrders';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveStoreInventoryOrders','/retrieveStoreInventoryOrders','SELECT json_agg(
    json_build_object(
        ''elementId'', x.element_fk,
        ''quantity'', x.quantity,
        ''entries'', x.entries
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
                       ''orderId'', e.order_id,
                       ''orderNumber'', e.order_number,
                       ''quantity'', e.quantity,
                       ''remaining'', least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0)),
                       ''receivedDate'', e.received_at
                   ) ORDER BY e.received_at DESC, e.order_number DESC
               )
               FROM (
                   SELECT o.order_id, o.order_number, o.received_at, o.quantity,
                          sum(o.quantity) OVER (
                              ORDER BY o.received_at DESC, o.order_number DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM (
                       SELECT so.id AS order_id,
                              so.order_number,
                              coalesce(so.received_date, so.updated_date, so.creation_date) AS received_at,
                              sum(soe.quantity * m.unit_base_quantity / iem.unit_base_quantity) AS quantity
                       FROM product_for_sale_store_order_element soe
                       JOIN product_for_sale_store_order so ON so.id = soe.pfsso_id
                       JOIN measure m ON m.id = soe.measure_id
                       WHERE soe.product_for_sale_id = ie.element_fk
                         AND so.establishment_id::text = i.unit_name
                         AND so.store_status_id = 22
                       GROUP BY so.id, so.order_number, so.received_date, so.updated_date, so.creation_date
                   ) o
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    JOIN measure iem ON iem.id = ie.measure_id
    WHERE ie.quantity > 0
) x','product_for_sale_store_order','POST');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- El endpoint existe una sola vez
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" = '/retrieveStoreInventoryOrders' GROUP BY "path";
--
-- -- Tiendas disponibles para el filtro
-- SELECT inventory_type, unit_name FROM inventory
--  WHERE inventory_type = 'product_for_sale' ORDER BY unit_name;
--
-- -- Probar el cálculo: copiar consulta_sql del endpoint y agregar al final
-- --   WHERE x.inventory_type = 'product_for_sale' AND x.unit_name = '<establishment_id>'
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrders';
-- #############################################################################
