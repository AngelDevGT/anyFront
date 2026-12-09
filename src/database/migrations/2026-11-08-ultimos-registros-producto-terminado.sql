-- =============================================================================
-- Migración: últimos registros en inventario de producto terminado y abarrotes
-- Fecha: 2026-11-08
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITO: 2026-11-05-productor-en-registro-producto-terminado.sql, que crea la
-- columna inventory_element_action.producer_customer_id que esta consulta lee.
--
-- Objetivo: en el listado del inventario, debajo de cada producto, mostrar los
-- registros más recientes hasta que su suma iguale o supere la cantidad que hay
-- hoy en inventario.
--
-- QUÉ CUENTA COMO REGISTRO
--   Solo los hechos desde la pantalla "Registrar" (action_type_id 5,
--   register_fp_by_creation). Los del botón Agregar (6) y las devoluciones
--   (15 y 18) no cuentan.
--
--   El productor NO filtra: los registros sin productor (todos los anteriores a
--   la columna) entran igual y "producer" llega en null. Por eso va como
--   subconsulta y no como JOIN.
--
-- CÓMO SE CALCULA
--   Igual que /retrieveInventoryManualEntries: del más reciente al más antiguo
--   por la FECHA REAL DE REGISTRO (creation_date), acumulando la cantidad. Un
--   registro entra si lo acumulado ANTES de él todavía no cubre la cantidad
--   actual. Si todos juntos no alcanzan, se muestran todos.
--
--   La fecha de acción (action_date) no interviene.
--
-- FILTRO
--   El front llama con {"x": {"inventory_type": ..., "unit_name": ...}}. El
--   backend concatena el WHERE al final: todo el cálculo vive en la subconsulta
--   "x" y la consulta exterior no tiene WHERE propio.
--
-- ENFOQUE 100% ADITIVO: endpoint nuevo, de solo lectura. No se toca nada.
--
-- Endpoints que nacen acá:
--   /retrieveInventoryProductRegistrations -> nuevo
-- =============================================================================


DELETE FROM public.sql_queries WHERE "path" = '/retrieveInventoryProductRegistrations';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveInventoryProductRegistrations','/retrieveInventoryProductRegistrations','SELECT json_agg(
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
                       ''id'', e.id,
                       ''quantity'', e.quantity,
                       ''remaining'', least(e.quantity, ie.quantity - coalesce(e.prev_sum, 0)),
                       ''measure'', e.measure_name,
                       ''creationDate'', e.creation_date,
                       ''comment'', e."comment",
                       ''producer'', (SELECT pc."name" FROM customer pc WHERE pc.id = e.producer_customer_id)
                   ) ORDER BY e.creation_date DESC, e.id DESC
               )
               FROM (
                   SELECT a.id, a.quantity, a.creation_date, a."comment", a.producer_customer_id,
                          m."name" AS measure_name,
                          sum(a.quantity) OVER (
                              ORDER BY a.creation_date DESC, a.id DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM inventory_element_action a
                   LEFT JOIN measure m ON m.id = a.measure_id
                   WHERE a.source_inventory_element_id = ie.id
                     AND a.action_type_id = 5
               ) e
               WHERE coalesce(e.prev_sum, 0) < ie.quantity
           ) AS entries
    FROM inventory_element ie
    JOIN inventory i ON i.id = ie.inventory_id
    WHERE ie.quantity > 0
) x','inventory_element_action','POST');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- El endpoint existe una sola vez
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" = '/retrieveInventoryProductRegistrations' GROUP BY "path";
--
-- -- Valores reales del filtro que manda el front
-- SELECT DISTINCT inventory_type, unit_name FROM inventory ORDER BY 1, 2;
--
-- -- Probar el cálculo: copiar consulta_sql del endpoint y agregar al final
-- --   WHERE x.inventory_type = 'finished_product' AND x.unit_name = '<unit_name>'
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/retrieveInventoryProductRegistrations';
-- #############################################################################
