-- =============================================================================
-- Migración: fecha de acción en el registro de producto terminado y abarrotes
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITO: correr antes 2026-11-05-fecha-de-accion-inventario.sql, que crea la
-- columna inventory_element_action.action_date, los procedures _v2 y el endpoint
-- /multiAddRemoveInventoryElementV2 que usa la pantalla de registro.
--
-- Objetivo: la pantalla "Registrar producto terminado / abarrote en inventario"
-- pide la fecha en que se fabricó o recibió. Se guarda con el mismo endpoint
-- masivo V2 de materia prima, así que acá solo falta que el historial la lea.
--
-- ENFOQUE 100% ADITIVO: la query de historial se clona a V2; la original sigue viva.
--
-- Versiones que nacen acá:
--   /retriveFinishedProductInventoryActions -> V2
-- =============================================================================


-- Historial de producto terminado y abarrotes (el front filtra por tipo con
-- fp.finished_product_type_id). Se deriva con replace() de la fila VIVA; el
-- ancla es "'id', iea.id,", igual que en los historiales de materia prima.
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveFinishedProductInventoryActionsV2','/retriveFinishedProductInventoryActionsV2',
       replace(consulta_sql,
           '''id'', iea.id,',
           '''id'', iea.id,
    	''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveFinishedProductInventoryActions'
  AND consulta_sql LIKE '%''id'', iea.id,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveFinishedProductInventoryActionsV2');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- El endpoint existe una sola vez y trae el campo nuevo
-- SELECT "path", COUNT(*) AS veces, bool_and(consulta_sql LIKE '%actionDate%') AS trae_fecha
--   FROM public.sql_queries
--  WHERE "path" = '/retriveFinishedProductInventoryActionsV2'
--  GROUP BY "path";
--
-- -- Últimos registros de producto terminado con fecha de acción
-- SELECT iea.id, iea.action_type_id, iea.quantity, iea.action_date, iea.creation_date
--   FROM inventory_element_action iea
--  WHERE iea.action_date IS NOT NULL
--  ORDER BY iea.id DESC LIMIT 10;
-- #############################################################################
