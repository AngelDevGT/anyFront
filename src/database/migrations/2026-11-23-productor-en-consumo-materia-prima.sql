-- =============================================================================
-- Migración: fecha de acción y productor en consumo de materia prima y
--            material de empaque (agregado a EMB-ANY-004 y EMB-ANY-006)
-- Fecha: 2026-11-23
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITOS, en este orden:
--   1. 2026-11-05-fecha-de-accion-inventario.sql
--        (action_date, procedures _v2, historiales MP / empaque V2)
--   2. 2026-11-05-productor-en-registro-producto-terminado.sql
--        (producer_customer_id, procedures _v3, /multiAddRemoveInventoryElementV3)
--
-- Objetivo: la pantalla Consumir materia prima / material de empaque pide fecha
-- de acción y productor, igual que Registrar producto terminado.
--
-- ESCRITURA: no hace falta nada nuevo. El front guarda con
-- /multiAddRemoveInventoryElementV3, que ya acepta actionDate y producerId para
-- cualquier tipo de acción (aquí remove_rm_by_consume, 4).
--
-- LECTURA: los historiales de materia prima y de material de empaque se clonan a
-- V3 para devolver el productor, con la misma técnica que el de producto
-- terminado: replace() sobre la V2 VIVA, anclado en la clave actionDate, y el
-- productor como subconsulta para no tocar el FROM (el backend concatena ahí el
-- WHERE de los filtros). Sin productor, "producer" llega en null.
--
-- ENFOQUE 100% ADITIVO: las V2 quedan intactas.
--
-- Versiones que nacen acá:
--   /retriveRawMaterialInventoryActionsV2        -> V3
--   /retrivePackagingMaterialInventoryActionsV2  -> V3
-- =============================================================================


INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveRawMaterialInventoryActionsV3','/retriveRawMaterialInventoryActionsV3',
       replace(consulta_sql,
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),',
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),
    	''producer'', (SELECT json_build_object(''id'', pc.id, ''name'', pc."name")
    	               FROM customer pc WHERE pc.id = iea.producer_customer_id),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveRawMaterialInventoryActionsV2'
  AND consulta_sql LIKE '%''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveRawMaterialInventoryActionsV3');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retrivePackagingMaterialInventoryActionsV3','/retrivePackagingMaterialInventoryActionsV3',
       replace(consulta_sql,
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),',
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),
    	''producer'', (SELECT json_build_object(''id'', pc.id, ''name'', pc."name")
    	               FROM customer pc WHERE pc.id = iea.producer_customer_id),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retrivePackagingMaterialInventoryActionsV2'
  AND consulta_sql LIKE '%''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retrivePackagingMaterialInventoryActionsV3');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Los 2 endpoints existen una sola vez (2 filas, veces = 1). Si falta alguno,
-- -- la V2 no tenía el ancla: correr primero los requisitos.
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/retriveRawMaterialInventoryActionsV3','/retrivePackagingMaterialInventoryActionsV3')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Traen el productor
-- SELECT "path", consulta_sql LIKE '%producer_customer_id%' AS trae_productor FROM public.sql_queries
--  WHERE "path" IN ('/retriveRawMaterialInventoryActionsV3','/retrivePackagingMaterialInventoryActionsV3');
--
-- -- Últimos consumos con fecha de acción y productor
-- SELECT iea.id, iea.quantity, iea.action_date, c."name" AS productor
--   FROM inventory_element_action iea
--   LEFT JOIN customer c ON c.id = iea.producer_customer_id
--  WHERE iea.action_type_id = 4
--  ORDER BY iea.id DESC LIMIT 10;
-- #############################################################################
