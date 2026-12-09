-- =============================================================================
-- Migración: productor en el registro de producto terminado
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- REQUISITOS, en este orden:
--   1. 2026-11-05-productor-clientes.sql            (customer.is_producer)
--   2. 2026-11-05-fecha-de-accion-inventario.sql    (action_date y procedures _v2)
--   3. 2026-11-05-fecha-de-accion-producto-terminado.sql
--                                                   (/retriveFinishedProductInventoryActionsV2)
--
-- Objetivo: al registrar producto terminado en inventario se elige de forma
-- obligatoria un productor (un cliente con el atributo "Productor"). Es uno solo
-- por registro y aplica a todos los productos de esa tanda. Aplica igual al
-- registro de abarrotes, que usa la misma pantalla y el mismo endpoint.
--
-- Se guarda en el movimiento (inventory_element_action) y no en el producto: el
-- mismo producto lo pueden fabricar productores distintos. Con eso el historial
-- lo muestra y el dashboard de Grafana suma la cantidad por producto y productor.
-- Los movimientos anteriores quedan con producer_customer_id en NULL y el
-- dashboard no los cuenta.
--
-- La obligatoriedad es de pantalla, no de la base: la columna es NULLABLE porque
-- la usan también los demás movimientos (ventas, retiros, materia prima...), que
-- no tienen productor.
--
-- MISMA TÉCNICA QUE LA FECHA DE ACCIÓN
--   add_remove_inventory_element_v3 llama al _v2 sin cambios y después le pone el
--   productor a la fila que acaba de insertarse (currval de la secuencia, local a
--   la sesión). Ver 2026-11-05-fecha-de-accion-inventario.sql.
--
-- ENFOQUE 100% ADITIVO:
--   * Columna nueva NULLABLE con FK a customer.
--   * Los procedures _v2 quedan intactos; nacen los _v3.
--   * El endpoint de escritura y el historial se clonan a una versión nueva.
--
-- Versiones que nacen acá:
--   /multiAddRemoveInventoryElementV2           -> V3
--   /retriveFinishedProductInventoryActionsV2   -> V3
-- =============================================================================


-- #############################################################################
-- PASO 1 — Columna nueva
-- #############################################################################

ALTER TABLE public.inventory_element_action
    ADD COLUMN IF NOT EXISTS producer_customer_id uuid NULL;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'inventory_element_action_fk_producer_customer_id'
    ) THEN
        ALTER TABLE public.inventory_element_action
            ADD CONSTRAINT inventory_element_action_fk_producer_customer_id
            FOREIGN KEY (producer_customer_id) REFERENCES public.customer(id);
    END IF;
END $$;

-- Índice parcial: solo lo usan el historial y el dashboard, y solo los
-- registros de producto terminado tienen productor.
CREATE INDEX IF NOT EXISTS idx_iea_producer_customer_id
    ON public.inventory_element_action (producer_customer_id)
    WHERE producer_customer_id IS NOT NULL;


-- #############################################################################
-- PASO 2 — Procedures
-- #############################################################################

-- 2.a Una fila: los parámetros del _v2 más _producer_customer_id al final.
CREATE OR REPLACE PROCEDURE public.add_remove_inventory_element_v3(
    IN _inventory_type text,
    IN _unit_name text,
    IN _element_fk uuid,
    IN _measure_id integer,
    IN _quantity numeric,
    IN _creator_user_id uuid,
    IN _comment text,
    IN _action_type_id integer,
    IN _action_date date,
    IN _producer_customer_id uuid
)
 LANGUAGE plpgsql
AS $procedure$
BEGIN
    CALL public.add_remove_inventory_element_v2(
        _inventory_type,
        _unit_name,
        _element_fk,
        _measure_id,
        _quantity,
        _creator_user_id,
        _comment,
        _action_type_id,
        _action_date
    );

    IF _producer_customer_id IS NOT NULL THEN
        UPDATE public.inventory_element_action
           SET producer_customer_id = _producer_customer_id
         WHERE id = currval(pg_get_serial_sequence('public.inventory_element_action', 'id'));
    END IF;
END;
$procedure$
;

-- 2.b Masivo: lee además "producerId" de cada elemento. Cadena vacía = NULL.
CREATE OR REPLACE PROCEDURE public.multi_add_remove_inventory_elements_v3(IN _data jsonb)
 LANGUAGE plpgsql
AS $procedure$
DECLARE
    item jsonb;
BEGIN
    FOR item IN SELECT * FROM jsonb_array_elements(_data)
    LOOP
        CALL public.add_remove_inventory_element_v3(
            item ->> 'inventoryType',
            item ->> 'unitName',
            (item ->> 'elementId')::uuid,
            (item ->> 'measureId')::integer,
            (item ->> 'quantity')::numeric,
            (item ->> 'creatorUserId')::uuid,
            item ->> 'comment',
            (item ->> 'actionTypeId')::integer,
            nullif(item ->> 'actionDate', '')::date,
            nullif(item ->> 'producerId', '')::uuid
        );
    END LOOP;
END;
$procedure$
;


-- #############################################################################
-- PASO 3 — Endpoint de escritura
-- #############################################################################

DELETE FROM public.sql_queries WHERE "path" = '/multiAddRemoveInventoryElementV3';

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('multiAddRemoveInventoryElementV3','/multiAddRemoveInventoryElementV3','call multi_add_remove_inventory_elements_v3($1)','inventory_element','PATCH');


-- #############################################################################
-- PASO 4 — Historial de producto terminado
--
-- Se deriva con replace() de la V2 VIVA. El ancla es la clave actionDate que la
-- V2 agregó. El productor va como subconsulta y no como JOIN: así no se toca el
-- FROM, al que el backend le concatena el WHERE de los filtros.
-- Sin productor, "producer" llega en null.
-- #############################################################################

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retriveFinishedProductInventoryActionsV3','/retriveFinishedProductInventoryActionsV3',
       replace(consulta_sql,
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),',
           '''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),
    	''producer'', (SELECT json_build_object(''id'', pc.id, ''name'', pc."name")
    	               FROM customer pc WHERE pc.id = iea.producer_customer_id),'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retriveFinishedProductInventoryActionsV2'
  AND consulta_sql LIKE '%''actionDate'', to_char(iea.action_date, ''YYYY-MM-DD''),%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retriveFinishedProductInventoryActionsV3');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Columna y FK
-- SELECT column_name, data_type, is_nullable FROM information_schema.columns
--  WHERE table_name = 'inventory_element_action' AND column_name = 'producer_customer_id';
-- SELECT conname FROM pg_constraint WHERE conname = 'inventory_element_action_fk_producer_customer_id';
--
-- -- Los 2 endpoints existen y ninguno está duplicado (2 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/multiAddRemoveInventoryElementV3','/retriveFinishedProductInventoryActionsV3')
--  GROUP BY "path" ORDER BY "path";
--
-- -- El historial V3 trae el productor
-- SELECT consulta_sql LIKE '%producer_customer_id%' AS trae_productor FROM public.sql_queries
--  WHERE "path" = '/retriveFinishedProductInventoryActionsV3';
--
-- -- Últimos registros con productor
-- SELECT iea.id, iea.quantity, iea.action_date, c."name" AS productor
--   FROM inventory_element_action iea
--   JOIN customer c ON c.id = iea.producer_customer_id
--  ORDER BY iea.id DESC LIMIT 10;
-- #############################################################################
