-- =============================================================================
-- Migración E: descuento activado / desactivado por cliente
--              (EMB-ANY-020)
-- Fecha: 2026-12-07
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front. Independiente de las demás migraciones.
--
-- QUÉ HACE
--   Cada cliente tiene un interruptor "Descuento". Con el interruptor apagado, el
--   formulario de venta deshabilita los campos de descuento por producto.
--
--   customer.discount_enabled  boolean NOT NULL DEFAULT true
--     TRUE para todos los clientes, existentes y nuevos: no cambia nada hasta que
--     alguien lo apague.
--
--   La regla se aplica EN EL FRONT. register_shop_sale_with_elements_v7 (registra
--   la venta y descuenta inventario) NO se clona ni se toca; validar en la base
--   exigiría una v8 y queda para después si se pide.
--
-- ENFOQUE 100% ADITIVO: columna con DEFAULT; las lecturas y escrituras se clonan
-- a una versión nueva y las anteriores quedan vivas (el front anterior no manda
-- discountEnabled y sigue funcionando igual).
--
-- Versiones que nacen acá:
--   /retrieveCustomersV3            -> V4
--   /getCustomerV3                  -> V4
--   /addCustomerV3                  -> V4   ($7 = discountEnabled; creador pasa a $8)
--   /updateCustomerV3               -> V4   ($7 = discountEnabled; id pasa a $8)
--   /retrieveEstablishmentCustomers -> V2   (la lista que usa el formulario de venta)
--
--   Las lecturas se derivan con replace() de la fila VIVA. El ancla tiene que
--   aparecer EXACTAMENTE una vez; si no, la migración se detiene sin insertar nada.
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a Las queries de origen existen y traen el ancla una vez (veces_ancla = 1).
--     Las tres primeras anclan en 'isProducer'; la de tienda en 'assignmentId'.
SELECT "path",
       CASE WHEN "path" = '/retrieveEstablishmentCustomers'
            THEN (length(consulta_sql) - length(replace(consulta_sql, '''assignmentId'', ec.id,', ''))) / length('''assignmentId'', ec.id,')
            ELSE (length(consulta_sql) - length(replace(consulta_sql, '''isProducer'', c.is_producer,', ''))) / length('''isProducer'', c.is_producer,')
       END AS veces_ancla
  FROM public.sql_queries
 WHERE "path" IN ('/retrieveCustomersV3', '/getCustomerV3', '/retrieveEstablishmentCustomers')
 ORDER BY "path";

-- 0.b Las escrituras de origen existen (deben salir 2 filas).
SELECT "path" FROM public.sql_queries WHERE "path" IN ('/addCustomerV3', '/updateCustomerV3');

-- 0.c Cuántos clientes hay (todos quedarán con descuento activado).
SELECT status_id, count(*) AS clientes FROM customer GROUP BY status_id ORDER BY status_id;

-- 0.d Nada de esto debe existir todavía (0 filas la primera vez).
SELECT column_name AS nombre FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'customer' AND column_name = 'discount_enabled'
UNION ALL
SELECT "path" FROM public.sql_queries
 WHERE "path" IN ('/retrieveCustomersV4', '/getCustomerV4', '/addCustomerV4', '/updateCustomerV4',
                  '/retrieveEstablishmentCustomersV2');


BEGIN;

-- #############################################################################
-- PASO 1 — Columna nueva
-- #############################################################################

ALTER TABLE public.customer
    ADD COLUMN IF NOT EXISTS discount_enabled boolean NOT NULL DEFAULT true;

COMMENT ON COLUMN public.customer.discount_enabled IS
    'true = al venderle a este cliente se pueden aplicar descuentos por producto. Solo lo valida el front (formulario de venta).';


-- #############################################################################
-- PASO 2 — Lecturas (clon con replace sobre la fila viva, ancla exacta una vez)
-- #############################################################################

-- Función temporal: vive solo en esta sesión.
CREATE OR REPLACE FUNCTION pg_temp.clone_query(_from text, _to text, _anchor text, _addition text)
RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE
    _src text;
    _n int;
BEGIN
    IF EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = _to) THEN
        RAISE NOTICE '% ya existe: no se hace nada', _to;
        RETURN;
    END IF;

    SELECT consulta_sql INTO _src FROM public.sql_queries WHERE "path" = _from;
    IF _src IS NULL THEN
        RAISE EXCEPTION 'No existe % : no hay de dónde derivar %', _from, _to;
    END IF;

    _n := (length(_src) - length(replace(_src, _anchor, ''))) / length(_anchor);
    IF _n <> 1 THEN
        RAISE EXCEPTION 'El ancla % aparece % veces en % (se esperaba 1). Revisar a mano.', _anchor, _n, _from;
    END IF;

    INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
    SELECT ltrim(_to, '/'), _to, replace(consulta_sql, _anchor, _anchor || _addition), principal_table, "type"
      FROM public.sql_queries
     WHERE "path" = _from;
END
$fn$;

-- 2.a Listado de clientes (alias c).
SELECT pg_temp.clone_query('/retrieveCustomersV3', '/retrieveCustomersV4',
    '''isProducer'', c.is_producer,',
    '
        ''discountEnabled'', c.discount_enabled,');

-- 2.b Detalle de cliente (alias c).
SELECT pg_temp.clone_query('/getCustomerV3', '/getCustomerV4',
    '''isProducer'', c.is_producer,',
    '
        ''discountEnabled'', c.discount_enabled,');

-- 2.c Clientes de una tienda, la lista del formulario de venta (alias cu).
SELECT pg_temp.clone_query('/retrieveEstablishmentCustomers', '/retrieveEstablishmentCustomersV2',
    '''assignmentId'', ec.id,',
    '
        ''discountEnabled'', cu.discount_enabled,');


-- #############################################################################
-- PASO 3 — Alta y edición
--
-- Clones de la V3 con discount_enabled en $7; el usuario creador / id del cliente
-- pasa a $8. NULL en $7 = true (el default de la columna).
-- #############################################################################

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'addCustomerV4','/addCustomerV4','INSERT INTO customer ("name", phone, email, nit, is_operator, is_producer, discount_enabled, status_id, creator_user_id)
VALUES (
    $1::varchar(100),
    nullif($2, '''')::varchar(15),
    nullif($3, '''')::varchar(100),
    coalesce(nullif($4, ''''), ''C/F'')::varchar(15),
    coalesce($5::boolean, false),
    coalesce($6::boolean, false),
    coalesce($7::boolean, true),
    62,
    $8::uuid
)
RETURNING id','customer','PATCH'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/addCustomerV4');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'updateCustomerV4','/updateCustomerV4','UPDATE customer
SET "name" = $1::varchar(100),
    phone = nullif($2, '''')::varchar(15),
    email = nullif($3, '''')::varchar(100),
    nit = coalesce(nullif($4, ''''), ''C/F'')::varchar(15),
    is_operator = coalesce($5::boolean, false),
    is_producer = coalesce($6::boolean, false),
    discount_enabled = coalesce($7::boolean, true),
    updated_date = timezone(''UTC''::text, CURRENT_TIMESTAMP)
WHERE id = $8::uuid
RETURNING id','customer','PATCH'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/updateCustomerV4');


-- #############################################################################
-- PASO 4 — GUARDIA: los 5 endpoints quedaron una sola vez
-- #############################################################################

DO $do$
DECLARE
    _n int;
BEGIN
    SELECT count(*) INTO _n FROM public.sql_queries
     WHERE "path" IN ('/retrieveCustomersV4', '/getCustomerV4', '/addCustomerV4', '/updateCustomerV4',
                      '/retrieveEstablishmentCustomersV2');
    IF _n <> 5 THEN
        RAISE EXCEPTION 'Se esperaban 5 endpoints nuevos y hay %', _n;
    END IF;
    RAISE NOTICE 'Migración E OK';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Columna nueva, todos en true
-- SELECT discount_enabled, count(*) FROM customer GROUP BY 1;
--
-- -- Los 5 endpoints existen una sola vez (5 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/retrieveCustomersV4', '/getCustomerV4', '/addCustomerV4', '/updateCustomerV4',
--                   '/retrieveEstablishmentCustomersV2')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Los clones traen el campo nuevo y los anteriores siguen sin él
-- SELECT "path", consulta_sql LIKE '%discountEnabled%' AS trae_atributo FROM public.sql_queries
--  WHERE "path" IN ('/retrieveCustomersV3', '/retrieveCustomersV4', '/getCustomerV3', '/getCustomerV4',
--                   '/retrieveEstablishmentCustomers', '/retrieveEstablishmentCustomersV2');
--
-- #############################################################################
-- ROLLBACK
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" IN ('/retrieveCustomersV4', '/getCustomerV4', '/addCustomerV4',
--     '/updateCustomerV4', '/retrieveEstablishmentCustomersV2');
-- -- La columna puede quedarse: tiene DEFAULT y nada anterior la lee.
-- #############################################################################
