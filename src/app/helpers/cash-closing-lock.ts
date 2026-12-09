/**
 * Bloqueo por cierre de caja (EMB-ANY-018).
 *
 * Un registro (venta, pago o abono, gasto) esta CERRADO cuando su fecha de sistema es menor o igual
 * que la fecha de REGISTRO (cash_closing.creation_date) del ultimo cierre no eliminado de su tienda
 * (estados 55 y 57; 56 = eliminado no cuenta). No se usa la fecha de verificacion.
 *
 *   Venta     shop_sale.creation_date
 *   Pago      shop_sale_payment."date"  (la fecha de REGISTRO, no la fecha del pago)
 *   Gasto     store_expense.creation_date
 *
 * Los pedidos de tienda y las acciones de inventario NO se bloquean.
 *
 * Quien puede modificar lo cerrado: Sistema y los roles con la capacidad `closing.override`
 * (CAPABILITIES.closingOverride). La base lo valida de todos modos al escribir; esto solo evita
 * ofrecer botones que van a fallar y explica el motivo.
 *
 * Ver src/database/migrations/2026-12-07-bloqueo-por-cierre-y-pagos.sql
 */

/** Las fechas llegan en UTC y sin marcarlo: sin la 'Z' el navegador las leeria como hora local. */
export function parseUtcTimestamp(value?: string | Date | null): Date | null {
    if (!value) return null;
    if (value instanceof Date) return isNaN(value.getTime()) ? null : value;
    let clean = String(value).replace(/"/g, '').trim();
    if (!clean) return null;
    if (clean.includes(' ') && !clean.includes('T')) clean = clean.replace(' ', 'T');
    if (!/(Z|[+-]\d{2}:?\d{2})$/.test(clean)) clean += 'Z';
    const date = new Date(clean);
    return isNaN(date.getTime()) ? null : date;
}

/**
 * ¿El registro ya entro en un cierre? Sin cierres en la tienda (lastClosingDate vacio) no hay
 * nada bloqueado. Sin fecha del registro tampoco se bloquea: la base decide al escribir.
 */
export function isLockedByCashClosing(
    recordDate?: string | Date | null,
    lastClosingDate?: string | Date | null
): boolean {
    const record = parseUtcTimestamp(recordDate);
    const closing = parseUtcTimestamp(lastClosingDate);
    if (!record || !closing) return false;
    return record.getTime() <= closing.getTime();
}

/** "Incluido en el cierre de caja del 05/12/2026" (dia en hora de Guatemala). */
export function cashClosingLockMessage(lastClosingDate?: string | Date | null): string {
    const closing = parseUtcTimestamp(lastClosingDate);
    if (!closing) return 'Incluido en un cierre de caja';
    const day = new Intl.DateTimeFormat('es-GT', {
        timeZone: 'America/Guatemala', day: '2-digit', month: '2-digit', year: 'numeric'
    }).format(closing);
    return 'Incluido en el cierre de caja del ' + day;
}
