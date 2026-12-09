/**
 * Fecha de accion de un movimiento de inventario: columna inventory_element_action.action_date.
 *
 * Es un DIA, no un instante: se manda y se recibe como 'YYYY-MM-DD' sin pasar por UTC. Si se
 * convirtiera como las fechas de registro, un movimiento del 5 a las 7 p.m. en Guatemala se
 * guardaria como del 6.
 *
 * Los formularios usan <input type="date">, que ya trabaja en 'YYYY-MM-DD'. No se usa el datepicker
 * de Material porque estos campos viven dentro de modales de Bootstrap y su calendario se abre
 * detras del modal.
 *
 * Ver src/database/migrations/2026-11-05-fecha-de-accion-inventario.sql
 */

import { AbstractControl, ValidationErrors } from '@angular/forms';

const ACTION_DATE_PATTERN = /^(\d{4})-(\d{2})-(\d{2})$/;

/** Validador de formularios reactivos: { actionDate: true } si la fecha es invalida o futura. */
export function actionDateValidator(control: AbstractControl): ValidationErrors | null {
    if (!control.value) return null; // de lo vacio se encarga Validators.required
    return isValidActionDate(control.value) ? null : { actionDate: true };
}

/** Hoy en 'YYYY-MM-DD' con la fecha local: valor por defecto y maximo del campo. */
export function todayActionDate(): string {
    const now = new Date();
    const month = String(now.getMonth() + 1).padStart(2, '0');
    const day = String(now.getDate()).padStart(2, '0');
    return `${now.getFullYear()}-${month}-${day}`;
}

/** Fecha valida y no futura. Las cadenas 'YYYY-MM-DD' se comparan bien como texto. */
export function isValidActionDate(value?: string | null): boolean {
    return !!value && ACTION_DATE_PATTERN.test(value) && value <= todayActionDate();
}

/** 'YYYY-MM-DD' -> 'DD/MM/YYYY' para mostrar. Sin valor, undefined. */
export function formatActionDate(value?: string | null): string | undefined {
    const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(value || '');
    return match ? `${match[3]}/${match[2]}/${match[1]}` : undefined;
}
