-- =============================================================================
-- Migración: atributo "Productor" en clientes
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- Objetivo: marcar a los clientes que producen producto terminado. Funciona igual
-- que el atributo "Operador" (ver 2026-08-26-operadores-pedidos.sql): un toggle en
-- el cliente y un catálogo con solo id y nombre. El catálogo lo consume el
-- registro de producto terminado en inventario, donde el productor será
-- obligatorio (EMB-ANY-006).
--
-- ENFOQUE 100% ADITIVO:
--   * Columna nueva is_producer con DEFAULT false.
--   * Las queries que cambian se clonan a una versión nueva; las V2 siguen vivas.
--
-- Versiones que nacen acá:
--   /retrieveCustomersV2        -> V3
--   /getCustomerV2              -> V3
--   /addCustomerV2              -> V3
--   /updateCustomerV2           -> V3
--   /retrieveProducerCustomers  -> nuevo
-- =============================================================================


-- #############################################################################
-- PASO 1 — Columna nueva
-- #############################################################################

-- NOT NULL con DEFAULT false: nadie es productor hasta que se lo marque.
ALTER TABLE public.customer
    ADD COLUMN IF NOT EXISTS is_producer boolean NOT NULL DEFAULT false;

-- Índice parcial: la única consulta que lo usa pide is_producer = true.
CREATE INDEX IF NOT EXISTS idx_customer_is_producer
    ON public.customer (is_producer) WHERE is_producer;


-- #############################################################################
-- PASO 2 — Lecturas
--
-- Se derivan con replace() de la fila VIVA de la V2. El ancla es
-- "'isOperator', c.is_operator,", que la V2 agregó justo después de "'id', c.id,"
-- y aparece una sola vez en cada query.
--
-- El guard NOT EXISTS las hace idempotentes; sql_queries no tiene unique en
-- "path".
-- #############################################################################

-- 2.a Listado de clientes.
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'retrieveCustomersV3','/retrieveCustomersV3',
       replace(consulta_sql,
           '''isOperator'', c.is_operator,',
           '''isOperator'', c.is_operator,
        ''isProducer'', c.is_producer,'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/retrieveCustomersV2'
  AND consulta_sql LIKE '%''isOperator'', c.is_operator,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/retrieveCustomersV3');

-- 2.b Detalle de cliente.
INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
SELECT 'getCustomerV3','/getCustomerV3',
       replace(consulta_sql,
           '''isOperator'', c.is_operator,',
           '''isOperator'', c.is_operator,
        ''isProducer'', c.is_producer,'),
       principal_table, "type"
FROM public.sql_queries
WHERE "path" = '/getCustomerV2'
  AND consulta_sql LIKE '%''isOperator'', c.is_operator,%'
  AND NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/getCustomerV3');


-- #############################################################################
-- PASO 3 — Alta, edición y catálogo de productores
--
-- Clones de la V2 con is_producer en $6; el usuario creador / id del cliente
-- pasa a $7.
--
-- /retrieveProducerCustomers devuelve SOLO id y nombre, igual que
-- /retrieveOperatorCustomers. El front lo llama con el wrapper vacío ({"c":{}}).
-- #############################################################################

DELETE FROM public.sql_queries
 WHERE "path" IN ('/addCustomerV3','/updateCustomerV3','/retrieveProducerCustomers');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES
	 ('addCustomerV3','/addCustomerV3','INSERT INTO customer ("name", phone, email, nit, is_operator, is_producer, status_id, creator_user_id)
VALUES (
    $1::varchar(100),
    nullif($2, '''')::varchar(15),
    nullif($3, '''')::varchar(100),
    coalesce(nullif($4, ''''), ''C/F'')::varchar(15),
    coalesce($5::boolean, false),
    coalesce($6::boolean, false),
    62,
    $7::uuid
)
RETURNING id','customer','PATCH'),
	 ('updateCustomerV3','/updateCustomerV3','UPDATE customer
SET "name" = $1::varchar(100),
    phone = nullif($2, '''')::varchar(15),
    email = nullif($3, '''')::varchar(100),
    nit = coalesce(nullif($4, ''''), ''C/F'')::varchar(15),
    is_operator = coalesce($5::boolean, false),
    is_producer = coalesce($6::boolean, false),
    updated_date = timezone(''UTC''::text, CURRENT_TIMESTAMP)
WHERE id = $7::uuid
RETURNING id','customer','PATCH'),
	 ('retrieveProducerCustomers','/retrieveProducerCustomers','SELECT json_agg(
    json_build_object(
        ''id'', c.id,
        ''name'', c."name"
    ) ORDER BY c."name" ASC
) as json_result
FROM customer c
WHERE c.is_producer = true
  AND c.status_id = 62','customer','POST');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Columna nueva
-- SELECT column_name, data_type, is_nullable, column_default
--   FROM information_schema.columns
--  WHERE table_name = 'customer' AND column_name = 'is_producer';
--
-- -- Los 5 endpoints existen y ninguno está duplicado (debe dar 5 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/retrieveCustomersV3','/getCustomerV3','/addCustomerV3',
--                   '/updateCustomerV3','/retrieveProducerCustomers')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Los clones traen el campo nuevo y las V2 siguen sin él
-- SELECT "path", consulta_sql LIKE '%isProducer%' AS trae_atributo FROM public.sql_queries
--  WHERE "path" IN ('/retrieveCustomersV2','/retrieveCustomersV3','/getCustomerV2','/getCustomerV3');
--
-- -- Catálogo de productores
-- SELECT id, "name", is_producer FROM customer WHERE is_producer ORDER BY "name";
-- #############################################################################
