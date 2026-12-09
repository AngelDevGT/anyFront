-- =============================================================================
-- Migración G: "Ver pedidos" del inventario de tienda sin CAN
-- Fecha: 2026-12-08
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front. Solo lectura: no toca tablas ni procedures.
--
-- REQUISITO: 2026-11-05-fecha-de-accion-inventario.sql (columna action_date).
--
-- QUÉ CAMBIA FRENTE A /retrieveStoreInventoryOrdersV3
--   Los reingresos por venta cancelada (CAN, action_type 16) ya no son una línea.
--   La existencia se reparte solo entre pedidos recibidos (REG) e ingresos
--   manuales (AGR), del más reciente al más antiguo, como antes. Al no ocupar
--   lugar el CAN, lo reingresado queda en el pedido que se muestra:
--     antes   CAN · Sin pedido · 1.00 doc
--     ahora   REG · Pedido #N · 34.00 doc · quedan 1.00 doc
--   Si ninguno de los pedidos visibles tenía saldo, el que absorbe la cantidad es
--   el último pedido recibido con el producto (el más reciente de la lista).
--
--   Caso borde: si la existencia es MAYOR que todo lo que entró por pedidos e
--   ingresos manuales (solo pasa con datos históricos o entradas por otras
--   acciones), el excedente se suma al pedido más antiguo de la lista, aunque
--   "quedan" supere la cantidad del pedido. Así la suma de "quedan" siempre es
--   la existencia y no se pierde nada de vista.
--
-- Mismo formato de respuesta que la V3 (el front no cambia de lectura):
--   [{ elementId, quantity, entries: [{ kind, orderId, orderNumber, quantity,
--      remaining, date }] }]   kind solo 'REG' o 'AGR'.
--
-- ENFOQUE ADITIVO: endpoint nuevo; V1, V2 y V3 quedan intactas. Se puede correr
-- dos veces (INSERT ... WHERE NOT EXISTS).
--
-- Versión que nace acá:
--   /retrieveStoreInventoryOrdersV3 -> /retrieveStoreInventoryOrdersV4
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a Debe salir 0 filas la primera vez.
SELECT "path" FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrdersV4';

-- 0.b Productos de tienda cuya existencia supera lo que entró por pedidos e
--     ingresos manuales (caso borde de arriba). Solo informativo.
SELECT i.unit_name AS tienda, ie.element_fk, ie.quantity AS existencia, coalesce(t.entradas, 0) AS entradas
  FROM inventory_element ie
  JOIN inventory i ON i.id = ie.inventory_id
  JOIN measure iem ON iem.id = ie.measure_id
  LEFT JOIN LATERAL (
      SELECT sum(q) AS entradas FROM (
          SELECT soe.quantity * m.unit_base_quantity / iem.unit_base_quantity AS q
            FROM product_for_sale_store_order_element soe
            JOIN product_for_sale_store_order so ON so.id = soe.pfsso_id
            JOIN measure m ON m.id = soe.measure_id
           WHERE soe.product_for_sale_id = ie.element_fk
             AND so.establishment_id::text = i.unit_name
             AND so.store_status_id = 22
          UNION ALL
          SELECT a.quantity FROM inventory_element_action a
           WHERE a.source_inventory_element_id = ie.id AND a.action_type_id = 12
      ) s
  ) t ON true
 WHERE i.inventory_type = 'product_for_sale'
   AND ie.quantity > 0
   AND ie.quantity > coalesce(t.entradas, 0);


-- #############################################################################
-- PASO 1 — /retrieveStoreInventoryOrdersV4
-- #############################################################################

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retrieveStoreInventoryOrdersV4', '/retrieveStoreInventoryOrdersV4', $sql$SELECT json_agg(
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
                       -- El más antiguo de todos absorbe el excedente (caso borde)
                       'remaining', CASE WHEN e.is_oldest AND e.total_in < ie.quantity
                                         THEN ie.quantity - coalesce(e.prev_sum, 0)
                                         ELSE least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0))
                                    END,
                       'date', to_char((e.ts AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::date, 'YYYY-MM-DD')
                   ) ORDER BY e.ts DESC, e.tiebreak DESC
               )
               FROM (
                   SELECT u.*,
                          sum(u.quantity) OVER (
                              ORDER BY u.ts DESC, u.tiebreak DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum,
                          sum(u.quantity) OVER () AS total_in,
                          row_number() OVER (ORDER BY u.ts ASC, u.tiebreak ASC) = 1 AS is_oldest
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
                       -- Ingresos manuales, ordenados por fecha de acción (005). Los
                       -- reingresos por venta cancelada (16) ya no entran.
                       SELECT 'AGR',
                              NULL::text,
                              NULL::bigint,
                              CASE WHEN a.action_date IS NOT NULL
                                   THEN ((a.action_date::timestamp
                                          + (a.creation_date AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala')::time)
                                         AT TIME ZONE 'America/Guatemala') AT TIME ZONE 'UTC'
                                   ELSE a.creation_date
                              END,
                              a.id::bigint,
                              a.quantity
                       FROM inventory_element_action a
                       WHERE a.source_inventory_element_id = ie.id
                         AND a.action_type_id = 12
                   ) u
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    JOIN measure iem ON iem.id = ie.measure_id
    WHERE ie.quantity > 0
) x$sql$, 'product_for_sale_store_order', 'POST'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrdersV4');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (a) Existe una sola vez
-- SELECT "path", count(*) FROM public.sql_queries
--  WHERE "path" = '/retrieveStoreInventoryOrdersV4' GROUP BY "path";
--
-- (b) Comparar con la V3 en una tienda: mismos productos, sin entradas 'CAN', y
--     la suma de "remaining" de cada producto igual a su existencia.
--
-- #############################################################################
-- ROLLBACK (el front vuelve a la V3 con revertir el commit)
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" = '/retrieveStoreInventoryOrdersV4';
