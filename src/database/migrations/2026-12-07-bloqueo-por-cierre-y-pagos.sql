-- =============================================================================
-- Migración A: bloqueo por cierre de caja, permisos de pagos, eliminar abonos y
--              pedido de las cancelaciones
--              (EMB-ANY-018, 015 pendiente, 019 y 009 pendiente: cancelación)
-- Fecha: 2026-12-07
-- Ejecución: MANUAL. Correr en el Postgres de producción ANTES de publicar el
--            front. Va PRIMERA: las migraciones B a E no dependen de ella, pero la
--            D lee la columna inventory_element_action.pfs_store_order_id que
--            nace acá.
--
-- REQUISITO: 2026-11-23-modificar-pagos.sql
--   (columnas shop_sale_payment.establishment_id / updated_* y capacidad
--   payments.edit).
--
-- Se puede correr dos veces: todo es CREATE ... IF NOT EXISTS, CREATE OR REPLACE
-- sobre objetos NUEVOS (ninguno existía) o INSERT ... WHERE NOT EXISTS.
--
-- =============================================================================
-- EMB-ANY-018 — BLOQUEO POR CIERRE DE CAJA
-- =============================================================================
-- Un registro está CERRADO cuando su fecha de sistema es menor o igual que la
-- fecha de REGISTRO (cash_closing.creation_date) del último cierre no eliminado
-- de su tienda (status_id 55 registrado o 57 verificado; 56 = eliminado, no
-- cuenta). No se usa la fecha de verificación. Es la misma frontera con la que
-- los cierres arman su período.
--
--   Venta             shop_sale.creation_date, tienda de la venta
--   Pago / abono      shop_sale_payment."date" (inmutable desde 22-09),
--                     tienda COALESCE(ssp.establishment_id, ss.establishment_id)
--   Gasto             store_expense.creation_date, tienda del gasto
--   Pedido de tienda  NO se bloquea (solo se devuelve antes de recibirse y el
--                     cierre lo guarda como jsonb)
--   Acciones de inv.  inmutables, no aplica
--
-- QUIÉN PUEDE MODIFICAR LO BLOQUEADO: Sistema (role_id = 1) y los roles con la
-- capacidad closing.override (Administrador, PASO 8). El bloqueo se CALCULA, no
-- se guarda (no se toca register_cash_closing_v9).
--
-- La validación va en la base: las versiones nuevas de las escrituras reciben el
-- usuario que manda el front (la base no lee el JWT, igual que en todo el
-- sistema). Las versiones anteriores (/UpdateShopHistoryV2, /cancelShopHistory,
-- /updateStoreExpense, /deleteStoreExpense, /updateShopSalePaymentDetail) quedan
-- vivas y SIN bloqueo: solo las usa el front anterior.
--
-- Agregar un abono a una venta de un período cerrado SÍ se permite (no modifica
-- nada cerrado; entra al próximo cierre).
--
-- =============================================================================
-- EMB-ANY-015 — PERMISOS POR CAMPO
-- =============================================================================
--   * Banco y No. de referencia: solo Sistema.
--   * Tienda: Sistema y roles con payments.edit, y SOLO en abonos
--     (is_sale_payment = false) en Efectivo.
--   * Dentro de lo bloqueado por un cierre siguen valiendo estas reglas.
--   * Tienda NULL en la llamada = "no cambiar" (la v1 la interpretaba como
--     "volver a la tienda de la venta"; para eso se manda el id de esa tienda).
--   Los abonos en depósito o cheque ya movidos de tienda se dejan como están.
--
-- =============================================================================
-- EMB-ANY-019 — ELIMINAR ABONOS
-- =============================================================================
-- Se ARCHIVAN en shop_sale_payment_deleted y se BORRAN de shop_sale_payment, y
-- se recalcula paid / pending / estado de la venta (5 Pagado, 4 Parcial,
-- 3 Pendiente; columnas delivery_* si el abono era del envío). Así todas las
-- lecturas de pagos, saldos, cierres y dashboards siguen correctas sin cambios.
--   * Solo abonos (el pago hecho al vender no se elimina: se cancela la venta).
--   * Solo ventas activas (52).
--   * Motivo obligatorio de 10 a 200 caracteres.
--   * Capacidad payments.delete (Administrador; Sistema implícita).
--   * Se permite también en cierres anteriores al 22-09-2026, que leen sus pagos
--     en vivo (con la 018 solo Sistema y Administrador).
--
-- =============================================================================
-- EMB-ANY-009 (cancelación) — PEDIDO DEL REINGRESO
-- =============================================================================
-- cancel_shop_sale_v2 llama a cancel_shop_sale (intacta) y a las acciones 16
-- (reingreso por cancelación) que acaba de crear les guarda el último pedido
-- RECIBIDO de esa tienda que contenga el producto, con fecha de recepción
-- <= la cancelación. Las cancelaciones anteriores quedan sin pedido (NULL).
--
-- =============================================================================
-- Versiones que nacen acá
-- =============================================================================
--   funciones nuevas      is_system_user, user_has_capability,
--                         last_cash_closing_date, is_locked_by_cash_closing,
--                         assert_open_period
--   tabla nueva           shop_sale_payment_deleted
--   columna nueva         inventory_element_action.pfs_store_order_id
--   procedures nuevos     update_shop_sale_history_v3   (UpdateShopHistoryV2)
--                         cancel_shop_sale_v2           (cancel_shop_sale)
--                         update_shop_sale_payment_detail_v2
--                                                       (update_shop_sale_payment_detail)
--                         delete_shop_sale_payment
--                         update_store_expense_v2       (/updateStoreExpense)
--                         delete_store_expense_v2       (/deleteStoreExpense)
--   endpoints             /UpdateShopHistoryV3, /cancelShopHistoryV2,
--                         /updateShopSalePaymentDetailV2, /deleteShopSalePayment,
--                         /updateStoreExpenseV2, /deleteStoreExpenseV2,
--                         /getLastStoreCashClosingDate, /getShopSaleDeletedPayments
--   capacidades           closing.override, payments.delete  -> Administrador
--
-- CAMBIOS DE COMPORTAMIENTO FRENTE A LAS VERSIONES ANTERIORES (a propósito)
--   * update_store_expense_v2 guarda el título como text, sin el ::varchar(40)
--     del /updateStoreExpense: desde 2026-10-02 store_expense.title es text y
--     lleva varias etiquetas, que el cast recortaba a 40 caracteres.
--   * update_store_expense_v2 / delete_store_expense_v2 ponen updated_date en
--     UTC (la v1 usaba NOW(), que en un timestamp sin zona guarda la hora de la
--     sesión).
-- =============================================================================


-- #############################################################################
-- PASO 0 — REVISAR EL ESTADO ACTUAL (solo SELECT)
-- #############################################################################

-- 0.a Los procedures que se reutilizan tienen que existir. Deben salir 3 filas.
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public'
   AND p.proname IN ('cancel_shop_sale', 'update_shop_sale_payment_detail', 'add_shop_sale_payment_v6')
 ORDER BY p.proname;

-- 0.b Los estados que usa la regla: 55 / 57 cierres vivos, 56 eliminado,
--     58 / 59 gasto activo / eliminado.
SELECT id, "name", "type" FROM status WHERE id IN (55, 56, 57, 58, 59) ORDER BY id;

-- 0.c Las columnas de shop_sale_payment que archiva el procedure (deben ser
--     exactamente: id, shop_sale_id, amount, payment_type_id, date, payment_target,
--     comment, is_sale_payment, creator_user_id, bank, reference_no, payment_date,
--     establishment_id, updated_date, updated_user_id). Si hay alguna más, agregarla
--     a la tabla de archivo y al INSERT del PASO 4 antes de seguir.
SELECT column_name, data_type FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'shop_sale_payment' ORDER BY ordinal_position;

-- 0.d QUÉ QUEDA BLOQUEADO EL DÍA DE LA PUBLICACIÓN. La regla bloquea de una vez
--     todo lo anterior al último cierre de cada tienda, incluido el historial. Lo
--     que haya que corregir en ventas viejas se corrige ANTES de publicar el front.
WITH ult AS (
    SELECT cc.establishment_id, max(cc.creation_date) AS ultimo_cierre
      FROM cash_closing cc WHERE cc.status_id IN (55, 57) GROUP BY cc.establishment_id
)
SELECT e."name" AS tienda, u.ultimo_cierre,
       (SELECT count(*) FROM shop_sale ss WHERE ss.establishment_id = u.establishment_id AND ss.creation_date <= u.ultimo_cierre) AS ventas_bloqueadas,
       (SELECT count(*) FROM store_expense se WHERE se.establishment_id = u.establishment_id AND se.creation_date <= u.ultimo_cierre) AS gastos_bloqueados
  FROM ult u JOIN establishment e ON e.id = u.establishment_id
 ORDER BY e."name";

-- 0.e Abonos en depósito o cheque que ya se movieron de tienda (015). Se dejan
--     como están; solo para saber si existen.
SELECT ssp.id, ssp.amount, pt."name" AS tipo, ssp.establishment_id AS tienda_pago, ss.establishment_id AS tienda_venta
  FROM shop_sale_payment ssp
  JOIN shop_sale ss ON ss.id = ssp.shop_sale_id
  JOIN payment_type pt ON pt.id = ssp.payment_type_id
 WHERE ssp.establishment_id IS NOT NULL AND pt."name" <> 'Efectivo';

-- 0.f El rol al que se le asignan las capacidades del PASO 8 (se busca por
--     nombre, sin importar mayúsculas). Debe salir una fila "Administrador".
SELECT id, "name" FROM "role" WHERE lower(btrim("name")) = 'administrador';

-- 0.g Nada de esto debe existir todavía (0 filas la primera vez).
SELECT 'tabla' AS tipo, table_name AS nombre FROM information_schema.tables
 WHERE table_schema = 'public' AND table_name = 'shop_sale_payment_deleted'
UNION ALL
SELECT 'columna', column_name FROM information_schema.columns
 WHERE table_schema = 'public' AND table_name = 'inventory_element_action' AND column_name = 'pfs_store_order_id'
UNION ALL
SELECT 'endpoint', "path" FROM public.sql_queries
 WHERE "path" IN ('/UpdateShopHistoryV3', '/cancelShopHistoryV2', '/updateShopSalePaymentDetailV2',
                  '/deleteShopSalePayment', '/updateStoreExpenseV2', '/deleteStoreExpenseV2',
                  '/getLastStoreCashClosingDate', '/getShopSaleDeletedPayments');


BEGIN;

-- Inserta un endpoint si no existe (sql_queries no tiene unique en "path").
-- Función temporal: vive solo en esta sesión y se borra sola.
CREATE OR REPLACE FUNCTION pg_temp.add_query(_path text, _sql text, _table text, _type text)
RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
    INSERT INTO public.sql_queries (descripcion,"path",consulta_sql,principal_table,"type")
    SELECT ltrim(_path, '/'), _path, _sql, _table, _type
    WHERE NOT EXISTS (SELECT 1 FROM public.sql_queries WHERE "path" = _path);
END
$fn$;


-- #############################################################################
-- PASO 1 — Columna del pedido en las acciones de inventario (009)
--
-- NULL = sin pedido: todas las acciones existentes y todas las que no son una
-- cancelación nueva. FK a product_for_sale_store_order.
-- #############################################################################

ALTER TABLE public.inventory_element_action
    ADD COLUMN IF NOT EXISTS pfs_store_order_id uuid NULL;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'inventory_element_action_fk_pfs_store_order_id') THEN
        ALTER TABLE public.inventory_element_action
            ADD CONSTRAINT inventory_element_action_fk_pfs_store_order_id
            FOREIGN KEY (pfs_store_order_id) REFERENCES public.product_for_sale_store_order(id);
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_iea_pfs_store_order_id
    ON public.inventory_element_action (pfs_store_order_id)
    WHERE pfs_store_order_id IS NOT NULL;

COMMENT ON COLUMN public.inventory_element_action.pfs_store_order_id IS
    'Pedido de tienda asociado a la acción. Solo lo llena cancel_shop_sale_v2 en el reingreso por venta cancelada (acción 16): el último pedido recibido de esa tienda que contiene el producto. NULL en todo lo demás y en las cancelaciones anteriores a 2026-12-07.';


-- #############################################################################
-- PASO 2 — Tabla de abonos eliminados (019)
--
-- LIKE copia columnas, tipos y NOT NULL de shop_sale_payment, sin defaults ni
-- secuencia: id guarda el id ORIGINAL del abono.
-- #############################################################################

CREATE TABLE IF NOT EXISTS public.shop_sale_payment_deleted (
    LIKE public.shop_sale_payment,
    deleted_date    timestamp NOT NULL DEFAULT timezone('UTC'::text, CURRENT_TIMESTAMP),
    deleted_user_id uuid NULL,
    deleted_reason  varchar(200) NULL
);

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'shop_sale_payment_deleted_pkey') THEN
        ALTER TABLE public.shop_sale_payment_deleted
            ADD CONSTRAINT shop_sale_payment_deleted_pkey PRIMARY KEY (id);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'shop_sale_payment_deleted_fk_deleted_user_id') THEN
        ALTER TABLE public.shop_sale_payment_deleted
            ADD CONSTRAINT shop_sale_payment_deleted_fk_deleted_user_id
            FOREIGN KEY (deleted_user_id) REFERENCES public."user"(id);
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_sspd_shop_sale_id
    ON public.shop_sale_payment_deleted (shop_sale_id);

COMMENT ON TABLE public.shop_sale_payment_deleted IS
    'Abonos eliminados de ventas al crédito (delete_shop_sale_payment). Copia de la fila de shop_sale_payment al momento de eliminarla, más quién, cuándo y por qué.';


-- #############################################################################
-- PASO 3 — Funciones de la regla de bloqueo
--
-- Todas son NUEVAS (no reemplazan nada en uso).
-- #############################################################################

-- Rol Sistema: role_id = 1, igual que SYSTEM_ROLE_ID en el front.
CREATE OR REPLACE FUNCTION public.is_system_user(_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
AS $function$
    SELECT EXISTS (SELECT 1 FROM public."user" u WHERE u.id = _user_id AND u.role_id = 1);
$function$
;

-- ¿El rol del usuario tiene la capacidad? Misma lógica que AccountService.can():
-- Sistema las tiene todas; el resto, si alguna entrada de role.paths tiene un
-- matchPattern que cumple con 'perm:<capacidad>'. Cualquier dato mal formado en
-- role.paths = sin capacidad.
CREATE OR REPLACE FUNCTION public.user_has_capability(_user_id uuid, _capability text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
AS $function$
DECLARE
    _role_id int;
    _paths text;
    _target text := 'perm:' || _capability;
    _entry jsonb;
BEGIN
    SELECT u.role_id, r.paths INTO _role_id, _paths
      FROM public."user" u
      JOIN public."role" r ON r.id = u.role_id
     WHERE u.id = _user_id;

    IF NOT FOUND THEN
        RETURN false;
    END IF;
    IF _role_id = 1 THEN
        RETURN true;
    END IF;
    IF _paths IS NULL OR btrim(_paths) = '' THEN
        RETURN false;
    END IF;

    FOR _entry IN SELECT * FROM jsonb_array_elements(_paths::jsonb)
    LOOP
        IF coalesce(_entry ->> 'matchPattern', '') <> '' AND _target ~ (_entry ->> 'matchPattern') THEN
            RETURN true;
        END IF;
    END LOOP;
    RETURN false;
EXCEPTION
    WHEN OTHERS THEN
        RETURN false;
END;
$function$
;

-- Fecha de REGISTRO del último cierre no eliminado de la tienda (NULL si no hay).
CREATE OR REPLACE FUNCTION public.last_cash_closing_date(_establishment_id uuid)
RETURNS timestamp
LANGUAGE sql
STABLE
AS $function$
    SELECT max(cc.creation_date)
      FROM public.cash_closing cc
     WHERE cc.establishment_id = _establishment_id
       AND cc.status_id IN (55, 57);
$function$
;

-- ¿El registro con esa fecha de sistema ya entró en un cierre de la tienda?
CREATE OR REPLACE FUNCTION public.is_locked_by_cash_closing(_establishment_id uuid, _ts timestamp)
RETURNS boolean
LANGUAGE sql
STABLE
AS $function$
    SELECT _ts IS NOT NULL
       AND EXISTS (SELECT 1
                     FROM public.cash_closing cc
                    WHERE cc.establishment_id = _establishment_id
                      AND cc.status_id IN (55, 57)
                      AND cc.creation_date >= _ts);
$function$
;

-- Corta la operación si el registro está cerrado y el usuario no tiene
-- closing.override (Sistema la tiene implícita). Se llama con PERFORM.
CREATE OR REPLACE FUNCTION public.assert_open_period(_establishment_id uuid, _record_date timestamp, _user_id uuid)
RETURNS void
LANGUAGE plpgsql
STABLE
AS $function$
DECLARE
    _last timestamp;
BEGIN
    IF public.is_locked_by_cash_closing(_establishment_id, _record_date)
       AND NOT public.user_has_capability(_user_id, 'closing.override') THEN
        _last := public.last_cash_closing_date(_establishment_id);
        RAISE EXCEPTION 'Incluido en el cierre de caja del %',
            to_char(_last AT TIME ZONE 'UTC' AT TIME ZONE 'America/Guatemala', 'DD/MM/YYYY');
    END IF;
END;
$function$
;


-- #############################################################################
-- PASO 4 — Procedures
-- #############################################################################

-- 4.a Editar nombre / NIT / nota de una venta (clon de /UpdateShopHistoryV2 con
--     usuario y bloqueo). El cliente registrado no se modifica: nombre y NIT
--     solo se tocan si la venta es de cliente escrito a mano.
CREATE OR REPLACE PROCEDURE public.update_shop_sale_history_v3(
    IN _name_client text,
    IN _nit_client text,
    IN _nota text,
    IN _shop_sale_id uuid,
    IN _updated_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _establishment_id uuid;
    _creation_date timestamp;
BEGIN
    SELECT ss.establishment_id, ss.creation_date
      INTO _establishment_id, _creation_date
      FROM shop_sale ss
     WHERE ss.id = _shop_sale_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró la venta.';
    END IF;

    PERFORM public.assert_open_period(_establishment_id, _creation_date, _updated_user_id);

    UPDATE shop_sale
       SET name_client = CASE WHEN customer_id IS NULL THEN _name_client ELSE name_client END,
           nit_client = CASE WHEN customer_id IS NULL THEN _nit_client ELSE nit_client END,
           nota = _nota,
           updated_date = timezone('UTC'::text, CURRENT_TIMESTAMP)
     WHERE id = _shop_sale_id;
END;
$procedure$
;

-- 4.b Cancelar una venta (clon de cancel_shop_sale con bloqueo y pedido del
--     reingreso). cancel_shop_sale queda intacta y se llama tal cual.
--
--     Las acciones 16 que crea se identifican por tipo, usuario, inventario de la
--     tienda y creation_date igual al inicio de la transacción (el DEFAULT de la
--     columna es timezone('UTC', CURRENT_TIMESTAMP), constante dentro de la
--     transacción). Ligar el pedido NUNCA impide cancelar: si algo falla en ese
--     UPDATE, la venta se cancela igual y queda un WARNING.
CREATE OR REPLACE PROCEDURE public.cancel_shop_sale_v2(
    IN _shop_sale_id uuid,
    IN _creator_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _establishment_id uuid;
    _creation_date timestamp;
    _now timestamp := timezone('UTC'::text, CURRENT_TIMESTAMP);
BEGIN
    SELECT ss.establishment_id, ss.creation_date
      INTO _establishment_id, _creation_date
      FROM shop_sale ss
     WHERE ss.id = _shop_sale_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró la venta.';
    END IF;

    PERFORM public.assert_open_period(_establishment_id, _creation_date, _creator_user_id);

    CALL public.cancel_shop_sale(_shop_sale_id, _creator_user_id);

    BEGIN
        UPDATE inventory_element_action iea
           SET pfs_store_order_id = (
                   SELECT so.id
                     FROM product_for_sale_store_order so
                     JOIN product_for_sale_store_order_element soe ON soe.pfsso_id = so.id
                    WHERE soe.product_for_sale_id = ie.element_fk
                      AND so.establishment_id = _establishment_id
                      AND so.store_status_id = 22
                      AND coalesce(so.received_date, so.updated_date, so.creation_date) <= _now
                    ORDER BY coalesce(so.received_date, so.updated_date, so.creation_date) DESC,
                             so.order_number DESC
                    LIMIT 1)
          FROM inventory_element ie
          JOIN inventory i ON i.id = ie.inventory_id
         WHERE ie.id = iea.source_inventory_element_id
           AND i.inventory_type = 'product_for_sale'
           AND i.unit_name = _establishment_id::text
           AND iea.action_type_id = 16
           AND iea.creator_user_id = _creator_user_id
           AND iea.creation_date = _now
           AND iea.pfs_store_order_id IS NULL
           AND ie.element_fk IN (SELECT sse.product_for_sale_id
                                   FROM shop_sale_element sse
                                  WHERE sse.shop_sale_id = _shop_sale_id);
    EXCEPTION
        WHEN OTHERS THEN
            RAISE WARNING 'cancel_shop_sale_v2: no se pudo ligar el pedido al reingreso: %', SQLERRM;
    END;
END;
$procedure$
;

-- 4.c Modificar tienda / banco / referencia de un pago (clon de
--     update_shop_sale_payment_detail con las reglas por campo y el bloqueo).
CREATE OR REPLACE PROCEDURE public.update_shop_sale_payment_detail_v2(
    IN _payment_id integer,
    IN _establishment_id uuid,
    IN _bank varchar,
    IN _reference_no varchar,
    IN _updated_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _is_system boolean;
    _is_sale_payment boolean;
    _payment_date timestamp;
    _current_establishment_id uuid;
    _current_bank varchar;
    _current_reference_no varchar;
    _payment_type_name varchar;
    _sale_establishment_id uuid;
    _new_establishment_id uuid;
    _new_bank varchar;
    _new_reference_no varchar;
BEGIN
    _is_system := public.is_system_user(_updated_user_id);

    IF NOT (_is_system OR public.user_has_capability(_updated_user_id, 'payments.edit')) THEN
        RAISE EXCEPTION 'No tiene permiso para modificar pagos.';
    END IF;

    SELECT ssp.is_sale_payment, ssp."date", ssp.establishment_id, ssp.bank, ssp.reference_no,
           pt."name", ss.establishment_id
      INTO _is_sale_payment, _payment_date, _current_establishment_id, _current_bank, _current_reference_no,
           _payment_type_name, _sale_establishment_id
      FROM shop_sale_payment ssp
      JOIN shop_sale ss ON ss.id = ssp.shop_sale_id
      JOIN payment_type pt ON pt.id = ssp.payment_type_id
     WHERE ssp.id = _payment_id
       FOR UPDATE OF ssp;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró el pago %.', _payment_id;
    END IF;

    IF _establishment_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM establishment WHERE id = _establishment_id) THEN
        RAISE EXCEPTION 'La tienda seleccionada no existe.';
    END IF;

    -- Bloqueo por cierre: la tienda del pago es la propia o, si no tiene, la de la venta
    PERFORM public.assert_open_period(
        COALESCE(_current_establishment_id, _sale_establishment_id), _payment_date, _updated_user_id);

    -- Banco y referencia: solo Sistema
    _new_bank := left(NULLIF(btrim(_bank), ''), 50);
    _new_reference_no := left(NULLIF(btrim(_reference_no), ''), 50);

    IF NOT _is_system
       AND (_new_bank IS DISTINCT FROM left(NULLIF(btrim(_current_bank), ''), 50)
            OR _new_reference_no IS DISTINCT FROM left(NULLIF(btrim(_current_reference_no), ''), 50)) THEN
        RAISE EXCEPTION 'Solo el rol Sistema puede modificar el banco y el No. de referencia.';
    END IF;

    -- Tienda: NULL o pago hecho al vender = sin cambio; la tienda de la venta se guarda como NULL
    IF _establishment_id IS NULL OR coalesce(_is_sale_payment, false) THEN
        _new_establishment_id := _current_establishment_id;
    ELSIF _establishment_id = _sale_establishment_id THEN
        _new_establishment_id := NULL;
    ELSE
        _new_establishment_id := _establishment_id;
    END IF;

    IF _new_establishment_id IS DISTINCT FROM _current_establishment_id
       AND _payment_type_name <> 'Efectivo' THEN
        RAISE EXCEPTION 'La tienda solo se puede cambiar en los abonos en efectivo.';
    END IF;

    -- Nada que cambiar
    IF _new_establishment_id IS NOT DISTINCT FROM _current_establishment_id
       AND (NOT _is_system
            OR (_new_bank IS NOT DISTINCT FROM left(NULLIF(btrim(_current_bank), ''), 50)
                AND _new_reference_no IS NOT DISTINCT FROM left(NULLIF(btrim(_current_reference_no), ''), 50))) THEN
        RETURN;
    END IF;

    UPDATE shop_sale_payment
       SET establishment_id = _new_establishment_id,
           bank             = CASE WHEN _is_system THEN _new_bank ELSE bank END,
           reference_no     = CASE WHEN _is_system THEN _new_reference_no ELSE reference_no END,
           updated_date     = timezone('UTC'::text, CURRENT_TIMESTAMP),
           updated_user_id  = _updated_user_id
     WHERE id = _payment_id;
END;
$procedure$
;

-- 4.d Eliminar un abono: archivar, borrar y recalcular la venta.
--     Orden de bloqueos: primero la venta y luego el pago, igual que
--     add_shop_sale_payment_v6, para no cruzarse con un abono que se registra.
CREATE OR REPLACE PROCEDURE public.delete_shop_sale_payment(
    IN _payment_id integer,
    IN _user_id uuid,
    IN _reason text
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _clean_reason text;
    _sale_id uuid;
    _sale_status_id int;
    _sale_establishment_id uuid;
    _sale_total numeric;
    _sale_delivery numeric;
    _sale_paid numeric;
    _sale_delivery_paid numeric;
    _p record;
    _base numeric(10,2);
    _paid numeric(10,2);
    _pending numeric(10,2);
    _status_id int;
BEGIN
    IF NOT public.user_has_capability(_user_id, 'payments.delete') THEN
        RAISE EXCEPTION 'No tiene permiso para eliminar abonos.';
    END IF;

    _clean_reason := NULLIF(btrim(_reason), '');
    IF _clean_reason IS NULL OR char_length(_clean_reason) < 10 OR char_length(_clean_reason) > 200 THEN
        RAISE EXCEPTION 'El motivo es obligatorio y debe tener entre 10 y 200 caracteres.';
    END IF;

    SELECT ssp.shop_sale_id INTO _sale_id FROM shop_sale_payment ssp WHERE ssp.id = _payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró el abono %.', _payment_id;
    END IF;

    SELECT ss.status_id, ss.establishment_id, ss.total, coalesce(ss.delivery, 0),
           ss.paid_amount, ss.delivery_paid_amount
      INTO _sale_status_id, _sale_establishment_id, _sale_total, _sale_delivery,
           _sale_paid, _sale_delivery_paid
      FROM shop_sale ss
     WHERE ss.id = _sale_id
       FOR UPDATE;

    SELECT ssp.* INTO _p FROM shop_sale_payment ssp WHERE ssp.id = _payment_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'El abono % ya fue eliminado.', _payment_id;
    END IF;

    IF _p.is_sale_payment THEN
        RAISE EXCEPTION 'El pago hecho al registrar la venta no se puede eliminar. Para anularlo, cancele la venta.';
    END IF;
    IF _sale_status_id <> 52 THEN
        RAISE EXCEPTION 'Solo se pueden eliminar abonos de ventas activas.';
    END IF;

    PERFORM public.assert_open_period(
        COALESCE(_p.establishment_id, _sale_establishment_id), _p."date", _user_id);

    -- Saldo de la parte a la que pertenecía el abono, ya sin él
    IF _p.payment_target = 'DELIVERY' THEN
        _base := _sale_delivery;
        _paid := _sale_delivery_paid - _p.amount;
    ELSE
        _base := _sale_total - _sale_delivery;
        _paid := _sale_paid - _p.amount;
    END IF;

    IF _paid < 0 THEN
        RAISE EXCEPTION 'El saldo de la venta no es consistente con el abono (pagado %, abono %). No se eliminó nada.',
            CASE WHEN _p.payment_target = 'DELIVERY' THEN _sale_delivery_paid ELSE _sale_paid END, _p.amount;
    END IF;

    _pending := _base - _paid;
    IF _pending <= 0 THEN
        _status_id := 5;   -- Pagado
    ELSIF _paid > 0 THEN
        _status_id := 4;   -- Parcial
    ELSE
        _status_id := 3;   -- Pendiente
    END IF;

    INSERT INTO shop_sale_payment_deleted (
        id, shop_sale_id, amount, payment_type_id, "date", payment_target, "comment",
        is_sale_payment, creator_user_id, bank, reference_no, payment_date,
        establishment_id, updated_date, updated_user_id,
        deleted_date, deleted_user_id, deleted_reason)
    VALUES (
        _p.id, _p.shop_sale_id, _p.amount, _p.payment_type_id, _p."date", _p.payment_target, _p."comment",
        _p.is_sale_payment, _p.creator_user_id, _p.bank, _p.reference_no, _p.payment_date,
        _p.establishment_id, _p.updated_date, _p.updated_user_id,
        timezone('UTC'::text, CURRENT_TIMESTAMP), _user_id, _clean_reason);

    DELETE FROM shop_sale_payment WHERE id = _payment_id;

    IF _p.payment_target = 'DELIVERY' THEN
        UPDATE shop_sale
           SET delivery_paid_amount = _paid,
               delivery_pending_amount = _pending,
               delivery_payment_status_id = _status_id,
               updated_date = timezone('UTC'::text, CURRENT_TIMESTAMP)
         WHERE id = _sale_id;
    ELSE
        UPDATE shop_sale
           SET paid_amount = _paid,
               pending_amount = _pending,
               payment_status_id = _status_id,
               updated_date = timezone('UTC'::text, CURRENT_TIMESTAMP)
         WHERE id = _sale_id;
    END IF;
END;
$procedure$
;

-- 4.e Editar un gasto (clon de /updateStoreExpense con usuario y bloqueo).
--     comment, supplier y nit conservan el recorte de la v1 (::varchar(n)).
CREATE OR REPLACE PROCEDURE public.update_store_expense_v2(
    IN _title text,
    IN _comment text,
    IN _total_amount numeric,
    IN _nit text,
    IN _supplier text,
    IN _expense_id uuid,
    IN _updated_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _establishment_id uuid;
    _creation_date timestamp;
BEGIN
    SELECT se.establishment_id, se.creation_date
      INTO _establishment_id, _creation_date
      FROM store_expense se
     WHERE se.id = _expense_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró el gasto.';
    END IF;

    PERFORM public.assert_open_period(_establishment_id, _creation_date, _updated_user_id);

    UPDATE store_expense
       SET title        = _title,
           "comment"    = _comment::varchar(100),
           total_amount = _total_amount::numeric(10,2),
           nit          = COALESCE(NULLIF(_nit, ''), 'C/F')::varchar(10),
           supplier     = _supplier::varchar(20),
           updated_date = timezone('UTC'::text, CURRENT_TIMESTAMP)
     WHERE id = _expense_id;
END;
$procedure$
;

-- 4.f Eliminar un gasto (borrado lógico a 59, con usuario y bloqueo).
CREATE OR REPLACE PROCEDURE public.delete_store_expense_v2(
    IN _expense_id uuid,
    IN _updated_user_id uuid
)
LANGUAGE plpgsql
AS $procedure$
DECLARE
    _establishment_id uuid;
    _creation_date timestamp;
BEGIN
    SELECT se.establishment_id, se.creation_date
      INTO _establishment_id, _creation_date
      FROM store_expense se
     WHERE se.id = _expense_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No se encontró el gasto.';
    END IF;

    PERFORM public.assert_open_period(_establishment_id, _creation_date, _updated_user_id);

    UPDATE store_expense
       SET status_id    = 59,
           updated_date = timezone('UTC'::text, CURRENT_TIMESTAMP)
     WHERE id = _expense_id;
END;
$procedure$
;


-- #############################################################################
-- PASO 5 — Endpoints de escritura
-- #############################################################################

SELECT pg_temp.add_query('/UpdateShopHistoryV3',
    $q$call update_shop_sale_history_v3($1::text, $2::text, $3::text, $4::uuid, $5::uuid)$q$,
    'shop_sale', 'PATCH');

SELECT pg_temp.add_query('/cancelShopHistoryV2',
    $q$call cancel_shop_sale_v2($1::uuid, $2::uuid)$q$,
    'shop_sale', 'PATCH');

SELECT pg_temp.add_query('/updateShopSalePaymentDetailV2',
    $q$call update_shop_sale_payment_detail_v2($1::int, nullif($2::text,'')::uuid, nullif($3::text,''), nullif($4::text,''), $5::uuid)$q$,
    'shop_sale_payment', 'PATCH');

SELECT pg_temp.add_query('/deleteShopSalePayment',
    $q$call delete_shop_sale_payment($1::int, $2::uuid, $3::text)$q$,
    'shop_sale_payment', 'PATCH');

SELECT pg_temp.add_query('/updateStoreExpenseV2',
    $q$call update_store_expense_v2($1::text, $2::text, $3::numeric, $4::text, $5::text, $6::uuid, $7::uuid)$q$,
    'store_expense', 'PATCH');

SELECT pg_temp.add_query('/deleteStoreExpenseV2',
    $q$call delete_store_expense_v2($1::uuid, $2::uuid)$q$,
    'store_expense', 'PATCH');


-- #############################################################################
-- PASO 6 — Lectura liviana de la fecha del último cierre
--
-- El front compara esta fecha contra la fecha de sistema de cada registro para
-- ocultar o deshabilitar botones, sin clonar cada lectura para agregar un campo
-- "locked". Filtro: {"x": {"establishment_id": "<uuid>"}} (el backend concatena
-- el WHERE al final; sin filtro devuelve todas las tiendas).
-- lastClosingDate es null si la tienda no tiene cierres vivos.
-- #############################################################################

SELECT pg_temp.add_query('/getLastStoreCashClosingDate',
$q$SELECT json_agg(
    json_build_object(
        'establishmentId', x.establishment_id,
        'lastClosingDate', x.last_closing_date
    )
) AS json_result
FROM (
    SELECT e.id AS establishment_id,
           public.last_cash_closing_date(e.id) AS last_closing_date
    FROM establishment e
) x$q$,
    'cash_closing', 'POST');


-- #############################################################################
-- PASO 7 — Abonos eliminados de una venta (P-019-2: aparecen en el Historial)
--
-- Filtro: {"sspd": {"shop_sale_id": "<uuid>"}}. Mismas claves que
-- /getShopSalePaymentsV8 más quién y por qué se eliminó.
-- #############################################################################

SELECT pg_temp.add_query('/getShopSaleDeletedPayments',
$q$SELECT json_agg(
    json_build_object(
        'id', sspd.id,
        'amount', sspd.amount,
        'date', sspd."date",
        'paymentDate', COALESCE(sspd.payment_date, sspd."date"),
        'paymentTarget', sspd.payment_target,
        'comment', sspd."comment",
        'bank', sspd.bank,
        'referenceNo', sspd.reference_no,
        'paymentType', json_build_object(
            'identifier', pt_d."name",
            'id', pt_d.id
        ),
        'creatorUser', CASE WHEN u_c.id IS NULL THEN NULL ELSE json_build_object(
            'id', u_c.id,
            'name', u_c.username,
            'email', u_c.email
        ) END,
        'deletedDate', sspd.deleted_date,
        'deletedReason', sspd.deleted_reason,
        'deletedBy', CASE WHEN u_d.id IS NULL THEN NULL ELSE json_build_object(
            'id', u_d.id,
            'name', u_d.username,
            'email', u_d.email
        ) END
    ) ORDER BY sspd.deleted_date DESC, sspd.id DESC
) AS json_result
FROM shop_sale_payment_deleted sspd
JOIN payment_type pt_d ON pt_d.id = sspd.payment_type_id
LEFT JOIN "user" u_c ON u_c.id = sspd.creator_user_id
LEFT JOIN "user" u_d ON u_d.id = sspd.deleted_user_id$q$,
    'shop_sale_payment_deleted', 'POST');


-- #############################################################################
-- PASO 8 — Capacidades closing.override y payments.delete para el Administrador
--
-- Sistema no las necesita (implícitas). Se asignan por NOMBRE de rol: si el PASO
-- 0.f no mostró la fila, repetir el UPDATE con WHERE r.id = <id>. Idempotente:
-- correrla dos veces deja una sola entrada por capacidad. paths viaja en el JWT:
-- los usuarios tienen que volver a iniciar sesión.
-- #############################################################################

UPDATE "role" r
SET paths = (
    COALESCE(r.paths::jsonb, '[]'::jsonb) || (
        SELECT COALESCE(jsonb_agg(nueva.entrada), '[]'::jsonb)
        FROM (VALUES ('closing.override'), ('payments.delete')) AS caps(cap)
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
-- PASO 9 — GUARDIA: todo quedó creado
-- #############################################################################

DO $do$
DECLARE
    _n int;
BEGIN
    SELECT count(*) INTO _n FROM public.sql_queries
     WHERE "path" IN ('/UpdateShopHistoryV3', '/cancelShopHistoryV2', '/updateShopSalePaymentDetailV2',
                      '/deleteShopSalePayment', '/updateStoreExpenseV2', '/deleteStoreExpenseV2',
                      '/getLastStoreCashClosingDate', '/getShopSaleDeletedPayments');
    IF _n <> 8 THEN
        RAISE EXCEPTION 'Se esperaban 8 endpoints nuevos y hay %', _n;
    END IF;

    SELECT count(*) INTO _n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public'
       AND p.proname IN ('is_system_user', 'user_has_capability', 'last_cash_closing_date',
                         'is_locked_by_cash_closing', 'assert_open_period',
                         'update_shop_sale_history_v3', 'cancel_shop_sale_v2',
                         'update_shop_sale_payment_detail_v2', 'delete_shop_sale_payment',
                         'update_store_expense_v2', 'delete_store_expense_v2');
    IF _n <> 11 THEN
        RAISE EXCEPTION 'Se esperaban 11 funciones/procedures nuevos y hay %', _n;
    END IF;

    RAISE NOTICE 'Migración A OK';
END
$do$;

COMMIT;


-- #############################################################################
-- VERIFICACIÓN
-- #############################################################################
--
-- (a) Capacidades del Administrador (una fila por capacidad)
-- SELECT r.id, r."name", p->>'name' AS capacidad
--   FROM "role" r, jsonb_array_elements(COALESCE(r.paths::jsonb, '[]'::jsonb)) p
--  WHERE p->>'matchPattern' IN ('^perm:closing\.override$', '^perm:payments\.delete$', '^perm:payments\.edit$');
--
-- (b) Regla de bloqueo, con una tienda real y su último cierre
-- SELECT public.last_cash_closing_date('<uuid tienda>');
-- SELECT public.is_locked_by_cash_closing('<uuid tienda>', '2020-01-01'::timestamp);  -- true si hay cierres
-- SELECT public.is_locked_by_cash_closing('<uuid tienda>', now()::timestamp);         -- false
--
-- (c) Capacidades por usuario (Sistema: todas true)
-- SELECT u.username, r."name", public.user_has_capability(u.id, 'closing.override') AS override,
--        public.user_has_capability(u.id, 'payments.delete') AS borrar_abonos,
--        public.user_has_capability(u.id, 'payments.edit') AS editar_pagos
--   FROM "user" u JOIN "role" r ON r.id = u.role_id ORDER BY r.id, u.username;
--
-- (d) Fecha del último cierre por tienda (lo que usa el front)
-- SELECT consulta_sql FROM public.sql_queries WHERE "path" = '/getLastStoreCashClosingDate';
--   -> copiarla y agregar al final WHERE x.establishment_id = '<uuid tienda>'
--
-- (e) Los 8 endpoints existen una sola vez (8 filas, veces = 1)
-- SELECT "path", COUNT(*) AS veces FROM public.sql_queries
--  WHERE "path" IN ('/UpdateShopHistoryV3', '/cancelShopHistoryV2', '/updateShopSalePaymentDetailV2',
--                   '/deleteShopSalePayment', '/updateStoreExpenseV2', '/deleteStoreExpenseV2',
--                   '/getLastStoreCashClosingDate', '/getShopSaleDeletedPayments')
--  GROUP BY "path" ORDER BY "path";
--
-- (f) PRUEBA REAL de eliminar un abono (en una venta de prueba, período abierto):
--     antes y después, la venta debe quedar con paid/pending/estado coherentes
-- SELECT id, paid_amount, pending_amount, payment_status_id, delivery_paid_amount,
--        delivery_pending_amount, delivery_payment_status_id
--   FROM shop_sale WHERE id = '<uuid venta>';
-- SELECT * FROM shop_sale_payment_deleted ORDER BY deleted_date DESC LIMIT 5;
--
-- (g) PRUEBA REAL de la cancelación: después de cancelar una venta con la V2, el
--     reingreso (acción 16) trae el pedido
-- SELECT iea.id, iea.action_type_id, iea.pfs_store_order_id, so.order_number
--   FROM inventory_element_action iea
--   LEFT JOIN product_for_sale_store_order so ON so.id = iea.pfs_store_order_id
--  WHERE iea.action_type_id = 16 ORDER BY iea.id DESC LIMIT 5;
--
-- #############################################################################
-- ROLLBACK (no toca nada de lo anterior; el front vuelve a las versiones viejas
-- con revertir el commit)
-- #############################################################################
-- DELETE FROM public.sql_queries WHERE "path" IN ('/UpdateShopHistoryV3', '/cancelShopHistoryV2',
--     '/updateShopSalePaymentDetailV2', '/deleteShopSalePayment', '/updateStoreExpenseV2',
--     '/deleteStoreExpenseV2', '/getLastStoreCashClosingDate', '/getShopSaleDeletedPayments');
-- DROP PROCEDURE IF EXISTS public.update_shop_sale_history_v3(text, text, text, uuid, uuid);
-- DROP PROCEDURE IF EXISTS public.cancel_shop_sale_v2(uuid, uuid);
-- DROP PROCEDURE IF EXISTS public.update_shop_sale_payment_detail_v2(integer, uuid, varchar, varchar, uuid);
-- DROP PROCEDURE IF EXISTS public.delete_shop_sale_payment(integer, uuid, text);
-- DROP PROCEDURE IF EXISTS public.update_store_expense_v2(text, text, numeric, text, text, uuid, uuid);
-- DROP PROCEDURE IF EXISTS public.delete_store_expense_v2(uuid, uuid);
-- DROP FUNCTION IF EXISTS public.assert_open_period(uuid, timestamp, uuid);
-- DROP FUNCTION IF EXISTS public.is_locked_by_cash_closing(uuid, timestamp);
-- DROP FUNCTION IF EXISTS public.last_cash_closing_date(uuid);
-- DROP FUNCTION IF EXISTS public.user_has_capability(uuid, text);
-- DROP FUNCTION IF EXISTS public.is_system_user(uuid);
-- NO borrar shop_sale_payment_deleted si ya se eliminó algún abono: ahí está el
-- único rastro (y los abonos ya no existen en shop_sale_payment). Las columnas
-- nuevas pueden quedarse: son NULLABLE y nada anterior las lee.
-- #############################################################################
