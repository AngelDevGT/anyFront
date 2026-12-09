-- =============================================================================
-- Migración: horario de acceso por usuario
-- Fecha: 2026-11-05
-- Ejecución: MANUAL. Correr en el Postgres de producción.
--
-- Objetivo: cada usuario puede tener un horario semanal fuera del cual no puede
-- usar la aplicación. Se configura desde Sistema > Usuarios (botón reloj) y el
-- front lo verifica al iniciar sesión y al entrar a cada vista.
--
-- FORMATO DE access_schedule (jsonb)
--   NULL  = sin restricción (el estado de todos los usuarios existentes).
--   Array de 7 objetos, uno por día, con día ISO (1 = lunes ... 7 = domingo):
--
--     [{"day": 1, "enabled": true,  "start": "07:00", "end": "18:00"},
--      {"day": 2, "enabled": true,  "start": "07:00", "end": "18:00"},
--      ...
--      {"day": 7, "enabled": false, "start": "00:00", "end": "24:00"}]
--
--   El rango es [start, end): "end" = "24:00" significa hasta el final del día.
--   Un día deshabilitado o ausente = sin acceso ese día.
--
-- POR QUÉ LA HORA SE CALCULA EN LA BASE
--   /checkUserAccessSchedule compara contra la hora del servidor convertida a
--   America/Guatemala, no contra el reloj del navegador: si se usara el del
--   equipo, bastaría con cambiar la hora de la computadora para saltarse la
--   restricción.
--
-- El rol Sistema (role_id = 1) nunca tiene restricción, aunque tenga horario.
--
-- ENFOQUE 100% ADITIVO:
--   * Columna nueva NULLABLE, sin DEFAULT: nadie queda restringido.
--   * Ningún endpoint existente se toca; los tres son nuevos.
--
-- Endpoints que nacen acá:
--   /getUserAccessSchedule     -> nuevo (lectura para el modal)
--   /updateUserAccessSchedule  -> nuevo (guardado desde el modal)
--   /checkUserAccessSchedule   -> nuevo (verificación del guard)
-- =============================================================================


-- #############################################################################
-- PASO 1 — Columna nueva
-- #############################################################################

ALTER TABLE public."user"
    ADD COLUMN IF NOT EXISTS access_schedule jsonb NULL;


-- #############################################################################
-- PASO 2 — Endpoints
--
-- Los POST no llevan WHERE: el backend lo concatena con las llaves del wrapper
-- (aquí "u"), por eso ninguna de las dos lecturas termina en GROUP BY ni ORDER BY.
-- #############################################################################

DELETE FROM public.sql_queries
 WHERE "path" IN ('/getUserAccessSchedule','/updateUserAccessSchedule','/checkUserAccessSchedule');

INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type") VALUES

-- 2.a Horario del usuario, para abrir el modal con lo guardado.
	 ('getUserAccessSchedule','/getUserAccessSchedule','SELECT jsonb_build_object(
    ''id'', u.id,
    ''name'', u.username,
    ''roleId'', u.role_id,
    ''accessSchedule'', u.access_schedule
) as json_result
FROM "user" u','user','POST'),

-- 2.b Guardar el horario. La cadena vacía deja la columna en NULL (sin restricción).
	 ('updateUserAccessSchedule','/updateUserAccessSchedule','UPDATE "user"
SET access_schedule = nullif($1, '''')::jsonb,
    updated_date = timezone(''UTC''::text, CURRENT_TIMESTAMP)
WHERE id = $2::uuid
RETURNING id','user','PATCH'),

-- 2.c ¿El usuario puede usar la aplicación en este momento?
--     "allowed" es true si es rol Sistema, si no tiene horario, o si la hora
--     actual de Guatemala cae dentro del rango habilitado del día de hoy.
--     "now" se devuelve para mostrarlo en el mensaje de fuera de horario.
	 ('checkUserAccessSchedule','/checkUserAccessSchedule','SELECT jsonb_build_object(
    ''allowed'', (
        u.role_id = 1
        OR u.access_schedule IS NULL
        OR EXISTS (
            SELECT 1
            FROM jsonb_array_elements(u.access_schedule) d
            WHERE coalesce((d->>''enabled'')::boolean, false)
              AND (d->>''day'')::int = extract(isodow FROM timezone(''America/Guatemala'', now()))::int
              AND timezone(''America/Guatemala'', now())::time >= (d->>''start'')::time
              AND (d->>''end'' = ''24:00''
                   OR timezone(''America/Guatemala'', now())::time < (d->>''end'')::time)
        )
    ),
    ''now'', to_char(timezone(''America/Guatemala'', now()), ''YYYY-MM-DD"T"HH24:MI:SS''),
    ''accessSchedule'', u.access_schedule
) as json_result
FROM "user" u','user','POST');


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- -- Columna nueva
-- SELECT column_name, data_type, is_nullable FROM information_schema.columns
--  WHERE table_name = 'user' AND column_name = 'access_schedule';
--
-- -- Los 3 endpoints existen y ninguno está duplicado (3 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/getUserAccessSchedule','/updateUserAccessSchedule','/checkUserAccessSchedule')
--  GROUP BY "path" ORDER BY "path";
--
-- -- Hora y día que usa la verificación (isodow: 1 = lunes ... 7 = domingo)
-- SELECT timezone('America/Guatemala', now()) AS ahora_gt,
--        extract(isodow FROM timezone('America/Guatemala', now())) AS dia_iso;
--
-- -- Usuarios con horario configurado
-- SELECT id, username, role_id, access_schedule FROM "user" WHERE access_schedule IS NOT NULL;
--
-- -- Quitar la restricción a un usuario (por si alguien queda bloqueado)
-- -- UPDATE "user" SET access_schedule = NULL WHERE email = '<correo>';
-- #############################################################################
