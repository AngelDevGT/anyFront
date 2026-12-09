-- =============================================================================
-- Migración F: permiso para "Ver registros / pedidos / ingresos" y eliminar
--              abonos ya incluidos en un cierre solo con Sistema
-- Fecha: 2026-12-08
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front.
--
-- REQUISITO: 2026-12-07-bloqueo-por-cierre-y-pagos.sql (migración A): usa
--            delete_shop_sale_payment, is_system_user e is_locked_by_cash_closing.
--
-- Se puede correr dos veces: CREATE OR REPLACE sobre un objeto NUEVO,
-- INSERT ... WHERE NOT EXISTS y UPDATE que no duplica la capacidad.
--
-- =============================================================================
-- 1. Capacidad inventory.registrations.read
-- =============================================================================
-- Los botones "Ver ingresos" (materia prima / material de empaque), "Ver
-- registros" (producto terminado / abarrotes) y "Ver pedidos" (tienda) solo se
-- muestran a Sistema (implícita) y a los roles con esta capacidad. Se le asigna
-- al Administrador. Es solo de pantalla: las consultas de lectura no cambian.
-- paths viaja en el JWT: los usuarios tienen que volver a iniciar sesión.
--
-- =============================================================================
-- 2. Eliminar abonos ya incluidos en un cierre: solo Sistema
-- =============================================================================
-- Con la migración A, el Administrador (closing.override) podía eliminar un
-- abono ya incluido en un cierre. delete_shop_sale_payment_v2 agrega la regla:
-- si el abono está bloqueado por un cierre de su tienda, solo un usuario Sistema
-- lo elimina, sin importar closing.override. Fuera de un cierre todo sigue igual
-- (payments.delete). Después llama a delete_shop_sale_payment, que queda
-- INTACTA y viva para el front anterior.
--
-- Versiones que nacen acá
--   procedure nuevo   delete_shop_sale_payment_v2   (delete_shop_sale_payment)
--   endpoint nuevo    /deleteShopSalePaymentV2      (/deleteShopSalePayment)
--   capacidad nueva   inventory.registrations.read  -> Administrador
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a Lo que se reutiliza de la migración A. Deben salir 3 filas.
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public'
   AND p.proname IN ('delete_shop_sale_payment', 'is_system_user', 'is_locked_by_cash_closing')
 ORDER BY p.proname;

-- 0.b El rol al que se le asigna la capacidad (por nombre). Debe salir una fila.
SELECT id, "name" FROM "role" WHERE lower(btrim("name")) = 'administrador';

-- 0.c Nada de esto debe existir todavía (0 filas la primera vez).
SELECT 'endpoint' AS tipo, "path" AS nombre FROM public.sql_queries WHERE "path" = '/deleteShopSalePaymentV2'
UNION ALL
SELECT 'procedure', p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public' AND p.proname = 'delete_shop_sale_payment_v2';


BEGIN;

-- #############################################################################
-- PASO 1 — delete_shop_sale_payment_v2
-- #############################################################################

CREATE OR REPLACE PROCEDURE public.delete_shop_sale_payment_v2(
    IN _payment_id integer,
    IN _user_id uuid,
    IN _reason text
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _payment_date timestamp;
    _establishment_id uuid;
    _last timestamp;
BEGIN
    SELECT ssp."date", COALESCE(ssp.establishment_id, ss.establishment_id)
      INTO _payment_date, _establishment_id
      FROM shop_sale_payment ssp
      JOIN shop_sale ss ON ss.id = ssp.shop_sale_id
     WHERE ssp.id = _payment_id;

    -- Si no existe se deja pasar: la v1 da el mensaje de siempre.
    IF FOUND
       AND public.is_locked_by_cash_closing(_establishment_id, _payment_date)
       AND NOT public.is_system_user(_user_id) THEN
        _last := public.last_cash_closing_date(_establishment_id);
        RAISE EXCEPTION 'El abono está incluido en el cierre de caja del %. Solo un usuario Sistema lo puede eliminar.',
            to_char(_last AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala', 'DD/MM/YYYY');
    END IF;

    CALL public.delete_shop_sale_payment(_payment_id, _user_id, _reason);
END;
$procedure$
;


-- #############################################################################
-- PASO 2 — Endpoint /deleteShopSalePaymentV2
-- #############################################################################

INSERT INTO public.sql_queries (descripcion, "path", consulta_sql, principal_table, "type")
SELECT 'deleteShopSalePaymentV2', '/deleteShopSalePaymentV2',
       $q$call delete_shop_sale_payment_v2($1::int, $2::uuid, $3::text)$q$,
       'shop_sale_payment', 'PATCH'
WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = '/deleteShopSalePaymentV2');


-- #############################################################################
-- PASO 3 — Capacidad inventory.registrations.read para el Administrador
--
-- Se asigna por NOMBRE de rol: si el PASO 0.b no mostró la fila, repetir el
-- UPDATE con WHERE r.id = <id>. Correrla dos veces deja una sola entrada.
-- #############################################################################

UPDATE "role" r
SET paths = (
    COALESCE(r.paths::jsonb, '[]'::jsonb) || (
        SELECT COALESCE(jsonb_agg(nueva.entrada), '[]'::jsonb)
        FROM (VALUES ('inventory.registrations.read')) AS caps(cap)
        CROSS JOIN LATERAL (
            SELECT jsonb_build_object(
                'name',         'perm:' || caps.cap,
                'route',        'perm:' || caps.cap,
                'matchPattern', '^perm:' || replace(caps.cap, '.', '\.') || '$'
            ) AS entrada
        ) AS nueva
        WHERE NOT COALESCE(r.paths::jsonb, '[]'::jsonb) @> jsonb_build_array(
            jsonb_build_object('matchPattern', nueva.entrada->>'matchPattern')
        )
    )
)::text
WHERE lower(btrim(r."name")) = 'administrador';


-- #############################################################################
-- PASO 4 — GUARDIA
-- #############################################################################

DO $do$
DECLARE
    _n int;
BEGIN
    SELECT count(*) INTO _n FROM public.sql_queries WHERE "path" = '/deleteShopSalePaymentV2';
    IF _n <> 1 THEN
        RAISE EXCEPTION 'Se esperaba 1 endpoint /deleteShopSalePaymentV2 y hay %', _n;
    END IF;

    SELECT count(*) INTO _n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public' AND p.proname = 'delete_shop_sale_payment_v2';
    IF _n <> 1 THEN
        RAISE EXCEPTION 'Se esperaba 1 procedure delete_shop_sale_payment_v2 y hay %', _n;
    END IF;

    RAISE NOTICE 'Migración F OK';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (a) Capacidad por usuario (Sistema y Administrador: true)
-- SELECT u.username, r."name",
--        public.user_has_capability(u.id, 'inventory.registrations.read') AS ver_registros
--   FROM "user" u JOIN "role" r ON r.id = u.role_id ORDER BY r.id, u.username;
--
-- (b) Con un abono de un período cerrado: el Administrador recibe el error
--     "Solo un usuario Sistema lo puede eliminar"; Sistema lo elimina.
--
-- #############################################################################
-- ROLLBACK (el front vuelve a /deleteShopSalePayment con revertir el commit)
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" = '/deleteShopSalePaymentV2';
-- DROP PROCEDURE IF EXISTS public.delete_shop_sale_payment_v2(integer, uuid, text);
-- UPDATE "role" r SET paths = (
--     SELECT COALESCE(jsonb_agg(p), '[]'::jsonb)
--       FROM jsonb_array_elements(r.paths::jsonb) p
--      WHERE p->>'matchPattern' <> '^perm:inventory\.registrations\.read$')::text
--  WHERE r.paths::jsonb @> '[{"matchPattern": "^perm:inventory\\.registrations\\.read$"}]';
