-- =============================================================================
-- Registro de clientes: mostrar las tiendas a las que pertenece cada cliente.
--
-- Cambio ADITIVO: /retrieveCustomersV5 se deriva de /retrieveCustomersV4 (que no se toca)
-- agregando 'establishments': [{id, name}] desde establishment_customer.
-- Solo tiendas activas (establishment.status_id = 28). Sin tiendas -> [].
-- V5 NO trae 'phone' (el listado ya no muestra el teléfono). Como V5 es nueva y de uso exclusivo del
-- listado de clientes, esta migración la recrea (DELETE + clone) si ya existía una versión previa.
--
-- Antes de correr: verificar que el ancla aparece exactamente una vez en V4.
--   SELECT (length(consulta_sql) - length(replace(consulta_sql, '''discountEnabled'', c.discount_enabled,', '')))
--          / length('''discountEnabled'', c.discount_enabled,') AS veces_ancla
--     FROM public.sql_queries WHERE "path" = '/retrieveCustomersV4';   -- debe dar 1
-- =============================================================================

BEGIN;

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

DELETE FROM public.sql_queries WHERE "path" = '/retrieveCustomersV5';

SELECT pg_temp.clone_query('/retrieveCustomersV4', '/retrieveCustomersV5',
    '''discountEnabled'', c.discount_enabled,',
    '
        ''establishments'', COALESCE((
            SELECT json_agg(json_build_object(
                       ''id'', e.id,
                       ''name'', e."name"
                   ) ORDER BY e."name")
            FROM establishment_customer ec
            JOIN establishment e ON e.id = ec.establishment_id
            WHERE ec.customer_id = c.id
              AND e.status_id = 28
        ), ''[]''::json),');

-- Quitar 'phone' de V5 (la línea debe existir exactamente una vez).
DO $do$
DECLARE _n int;
BEGIN
    SELECT (length(consulta_sql) - length(replace(consulta_sql, '''phone'', c.phone,', ''))) / length('''phone'', c.phone,')
      INTO _n FROM public.sql_queries WHERE "path" = '/retrieveCustomersV5';
    IF _n IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION '''phone'' aparece % veces en V5 (se esperaba 1). Revisar a mano.', _n;
    END IF;
    UPDATE public.sql_queries
       SET consulta_sql = regexp_replace(consulta_sql, E'\\s*''phone'', c\\.phone,', '')
     WHERE "path" = '/retrieveCustomersV5';
END
$do$;

-- Verificación: 1 fila con trae_tiendas y solo_activas en true, y sin_telefono en true.
SELECT "path", consulta_sql LIKE '%''establishments''%' AS trae_tiendas, consulta_sql LIKE '%e.status_id = 28%' AS solo_activas,
       consulta_sql NOT LIKE '%c.phone%' AS sin_telefono
  FROM public.sql_queries WHERE "path" = '/retrieveCustomersV5';

COMMIT;

-- ROLLBACK manual:
-- DELETE FROM public.sql_queries WHERE "path" = '/retrieveCustomersV5';
