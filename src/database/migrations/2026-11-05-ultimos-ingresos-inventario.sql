-- =============================================================================
-- Migración: últimos ingresos manuales en inventario de materia prima y
--            material de empaque
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- Objetivo: en el listado del inventario, debajo de cada producto, mostrar los
-- ingresos manuales más recientes hasta que su suma iguale o supere la cantidad
-- que hay hoy en inventario. Sirve para saber de qué ingresos viene lo que hay
-- en bodega.
--
--   Ejemplo: hay 30 lb y los últimos ingresos fueron 20 lb (el más reciente) y
--   15 lb. Se muestran los dos, porque 20 no alcanza y 20 + 15 = 35 sí. Del de
--   15 lb quedan 10 ("remaining").
--
-- CÓMO SE CALCULA
--   Para cada elemento de inventario se ordenan sus ingresos del más reciente al
--   más antiguo por la FECHA REAL DE REGISTRO (creation_date) y se acumula la
--   cantidad. Un ingreso entra si lo acumulado ANTES de él todavía no cubre la
--   cantidad actual. Si todos los ingresos juntos no alcanzan (por ejemplo,
--   porque buena parte del inventario entró por pedidos y no a mano), se
--   muestran todos.
--
--   La fecha de acción (action_date) no interviene: es una referencia para el
--   historial y puede estar atrasada a propósito.
--
--   La comparación es directa porque add_inventory_element guarda la cantidad de
--   la acción ya convertida a la medida del elemento de inventario.
--
--   Solo cuentan los ingresos manuales (action_type_id 2, add_rm_manual), que es
--   el que usan tanto materia prima como material de empaque.
--
-- FILTRO
--   El front llama con {"x": {"inventory_type": ..., "unit_name": ...}}. El
--   backend concatena "WHERE x.inventory_type = ... AND x.unit_name = ..." al
--   final: por eso todo el cálculo vive en la subconsulta "x" y la consulta
--   exterior no tiene WHERE propio.
--
-- No depende de ninguna otra migración de este lote.
--
-- ENFOQUE 100% ADITIVO: endpoint nuevo, de solo lectura. No se toca nada.
--
-- Endpoints que nacen acá:
--   /retrieveInventoryManualEntries -> nuevo
-- =============================================================================


DELETE FROM public.sql_queries WHERE "path" = '/retrieveInventoryManualEntries';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('retrieveInventoryManualEntries','/retrieveInventoryManualEntries','SELECT json_agg(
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
                       ''comment'', e."comment"
                   ) ORDER BY e.creation_date DESC, e.id DESC
               )
               FROM (
                   SELECT a.id, a.quantity, a.creation_date, a."comment",
                          m."name" AS measure_name,
                          sum(a.quantity) OVER (
                              ORDER BY a.creation_date DESC, a.id DESC
                              ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                          ) AS prev_sum
                   FROM inventory_element_action a
                   LEFT JOIN measure m ON m.id = a.measure_id
                   WHERE a.source_inventory_element_id = ie.id
                     AND a.action_type_id = 2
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
--  WHERE "path" = '/retrieveInventoryManualEntries' GROUP BY "path";
--
-- -- Valores reales del filtro que manda el front
-- SELECT DISTINCT inventory_type, unit_name FROM inventory ORDER BY 1, 2;
--
-- -- Probar el cálculo: copiar consulta_sql del endpoint y agregar al final
-- --   WHERE x.inventory_type = 'raw_material' AND x.unit_name = '<unit_name>'
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/retrieveInventoryManualEntries';
-- #############################################################################
