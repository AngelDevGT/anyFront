-- =============================================================================
-- Migración: fecha de acción en movimientos de inventario
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- Objetivo: al agregar o eliminar en el inventario de materia prima y de
-- material de empaque (una fila o de forma masiva) se registra la fecha real en
-- que ocurrió el movimiento. Es un dato ADICIONAL: creation_date sigue siendo la
-- fecha en que se registró en el sistema y no se toca.
--
-- El historial muestra la fecha de acción como "Acción". Los movimientos
-- anteriores a esta migración tienen action_date en NULL; el front muestra para
-- ellos la fecha de registro.
--
-- CÓMO SE GUARDA SIN TOCAR LOS PROCEDURES EN USO
--   add_inventory_element y remove_inventory_element (los que insertan en
--   inventory_element_action) los usan todos los inventarios y varios flujos
--   (ventas, pedidos, devoluciones). En vez de clonarlos con un parámetro más,
--   add_remove_inventory_element_v2 llama al original SIN CAMBIOS y después le
--   pone la fecha a la fila que acaba de insertarse.
--
--   La fila se identifica con currval() de la secuencia de inventory_element_action:
--   es local a la sesión, así que siempre devuelve el id que insertó ESTA llamada,
--   aunque otros usuarios estén registrando movimientos al mismo tiempo. Es
--   seguro porque cada uno de los dos procedures inserta exactamente una fila de
--   acción.
--
-- ENFOQUE 100% ADITIVO:
--   * Columna nueva action_date NULLABLE.
--   * add_remove_inventory_element y multi_add_remove_inventory_elements quedan
--     INTACTOS; nacen sus versiones _v2.
--   * Los endpoints de escritura y de historial se clonan a una versión nueva.
--
-- Versiones que nacen acá:
--   /addRemoveInventoryElement                  -> V2
--   /multiAddRemoveInventoryElement             -> V2
--   /retriveRawMaterialInventoryActions         -> V2
--   /retrivePackagingMaterialInventoryActions   -> V2
-- =============================================================================


-- #############################################################################
-- PASO 1 — Columna nueva
-- #############################################################################

-- date y no timestamp: se registra el día del movimiento, no la hora.
ALTER TABLE public.inventory_element_action
    ADD COLUMN IF NOT EXISTS action_date date NULL;


-- #############################################################################
-- PASO 2 — Procedures
-- #############################################################################

-- 2.a Una fila. Mismos parámetros que el original más _action_date al final.
--     Sin bloque EXCEPTION: un error en el original revierte también el UPDATE.
CREATE OR REPLACE PROCEDURE public.add_remove_inventory_element_v2(
    IN _inventory_type text,
    IN _unit_name text,
    IN _element_fk uuid,
    IN _measure_id integer,
    IN _quantity numeric,
    IN _creator_user_id uuid,
    IN _comment text,
    IN _action_type_id integer,
    IN _action_date date
)
 LANGUAGE plpgsql
AS $procedure$
BEGIN
    CALL public.add_remove_inventory_element(
        _inventory_type,
        _unit_name,
        _element_fk,
        _measure_id,
        _quantity,
        _creator_user_id,
        _comment,
        _action_type_id
    );

    IF _action_date IS NOT NULL THEN
        UPDATE public.inventory_element_action
           SET action_date = _action_date
         WHERE id = currval(pg_get_serial_sequence('public.inventory_element_action', 'id'));
    END IF;
END;
$procedure$
;

-- 2.b Masivo. Igual que el original, leyendo "actionDate" de cada elemento.
--     La cadena vacía se trata como NULL.
CREATE OR REPLACE PROCEDURE public.multi_add_remove_inventory_elements_v2(IN _data jsonb)
 LANGUAGE plpgsql
AS $procedure$
DECLARE
    item jsonb;
BEGIN
    FOR item IN SELECT * FROM jsonb_array_elements(_data)
    LOOP
        CALL public.add_remove_inventory_element_v2(
            item ->> 'inventoryType',
            item ->> 'unitName',
            (item ->> 'elementId')::uuid,
            (item ->> 'measureId')::integer,
            (item ->> 'quantity')::numeric,
            (item ->> 'creatorUserId')::uuid,
            item ->> 'comment',
            (item ->> 'actionTypeId')::integer,
            nullif(item ->> 'actionDate', '')::date
        );
    END LOOP;
END;
$procedure$
;


-- #############################################################################
-- PASO 3 — Endpoints de escritura
-- #############################################################################

DELETE FROM public.sql_queries
 WHERE "path" IN ('/addRemoveInventoryElementV2','/multiAddRemoveInventoryElementV2');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('addRemoveInventoryElementV2','/addRemoveInventoryElementV2','call add_remove_inventory_element_v2($1, $2, $3::uuid, $4, $5, $6::uuid, $7, $8, nullif($9, '''')::date)','inventory_element','PATCH'),
	 ('multiAddRemoveInventoryElementV2','/multiAddRemoveInventoryElementV2','call multi_add_remove_inventory_elements_v2($1)','inventory_element','PATCH');


-- #############################################################################
-- PASO 4 — Historial
--
-- Se derivan con replace() de la fila VIVA. El ancla es "'id', iea.id,", la
-- primera clave de cada movimiento; los objetos anidados usan otros alias.
-- action_date se devuelve como texto 'YYYY-MM-DD' para que el front no la
-- convierta de zona horaria (no es un instante, es un día).
-- #############################################################################

-- 4.a Historial de materia prima.
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveRawMaterialInventoryActionsV2','/retriveRawMaterialInventoryActionsV2',
       replace(consulta_sql,
           '''id'', iea.id,',
           '''id'', iea.id,
    	''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveRawMaterialInventoryActions'
  AND consulta_sql LIKE '%''id'', iea.id,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveRawMaterialInventoryActionsV2');

-- 4.b Historial de material de empaque.
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retrivePackagingMaterialInventoryActionsV2','/retrivePackagingMaterialInventoryActionsV2',
       replace(consulta_sql,
           '''id'', iea.id,',
           '''id'', iea.id,
    	''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retrivePackagingMaterialInventoryActions'
  AND consulta_sql LIKE '%''id'', iea.id,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retrivePackagingMaterialInventoryActionsV2');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Columna nueva
-- SELECT column_name, data_type, is_nullable FROM information_schema.columns
--  WHERE table_name = 'inventory_element_action' AND column_name = 'action_date';
--
-- -- La secuencia que usa el procedure (no debe dar NULL)
-- SELECT pg_get_serial_sequence('public.inventory_element_action', 'id');
--
-- -- Los 4 endpoints existen y ninguno está duplicado (4 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/addRemoveInventoryElementV2','/multiAddRemoveInventoryElementV2',
--                   '/retriveRawMaterialInventoryActionsV2','/retrivePackagingMaterialInventoryActionsV2')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Los historiales V2 traen el campo nuevo
-- SELECT "path", consulta_sql LIKE '%actionDate%' AS trae_fecha FROM public.sql_queries
--  WHERE "path" IN ('/retriveRawMaterialInventoryActionsV2','/retrivePackagingMaterialInventoryActionsV2');
--
-- -- Últimos movimientos con fecha de acción
-- SELECT id, action_type_id, quantity, action_date, creation_date
--   FROM inventory_element_action WHERE action_date IS NOT NULL
--  ORDER BY id DESC LIMIT 10;
-- #############################################################################
