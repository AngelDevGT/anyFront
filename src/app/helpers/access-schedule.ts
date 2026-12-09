/**
 * Horario de acceso de un usuario: columna "user".access_schedule (jsonb).
 *
 * NULL = sin restriccion. Si tiene valor, es un dia por elemento con el dia ISO (1 = lunes ...
 * 7 = domingo) y un rango [start, end) en "HH:MM". "24:00" como fin significa hasta el final del
 * dia. Un dia deshabilitado o ausente = sin acceso ese dia.
 *
 * La verificacion NO se hace con este archivo ni con el reloj del navegador: la hace la base con
 * /checkUserAccessSchedule, contra la hora de Guatemala del servidor. Aca solo vive lo que necesita
 * el modal para armar y validar el horario.
 *
 * Ver src/database/migrations/2026-11-05-horario-acceso-usuarios.sql
 */
export interface AccessScheduleDay {
    day: number;
    enabled: boolean;
    start: string;
    end: string;
}

export type AccessSchedule = AccessScheduleDay[];

/** Orden de la semana en el modal: lunes primero, igual que el dia ISO. */
export const ACCESS_SCHEDULE_DAY_NAMES: { [day: number]: string } = {
    1: 'Lunes',
    2: 'Martes',
    3: 'Miércoles',
    4: 'Jueves',
    5: 'Viernes',
    6: 'Sábado',
    7: 'Domingo'
};

/** Mensaje al cerrar la sesion (o rechazar el ingreso) por estar fuera del horario permitido. */
export const OUTSIDE_SCHEDULE_MESSAGE =
    'Estás fuera de tu horario de acceso. Si necesitas ingresar, consulta con el administrador.';

/**
 * Valor de ?reason= en /account/login cuando el guard cierra la sesion por horario. Se pasa por la
 * URL y no con AlertService porque el <alert> del layout de cuenta todavia no existe cuando el
 * guard corre: un alert emitido en ese momento se pierde.
 */
export const OUTSIDE_SCHEDULE_LOGIN_REASON = 'schedule';

export const ACCESS_SCHEDULE_DEFAULT_START = '07:00';
export const ACCESS_SCHEDULE_DEFAULT_END = '18:00';

/**
 * Opciones de hora de los selectores, cada 30 minutos de 00:00 a 24:00. Un select y no un
 * <input type="time"> porque este no admite 24:00, que es la unica forma de decir "hasta el final
 * del dia" sin perder el ultimo minuto.
 */
export const ACCESS_SCHEDULE_TIME_OPTIONS: string[] = Array.from({ length: 49 }, (_, i) => {
    const hours = Math.floor(i / 2);
    const minutes = i % 2 ? '30' : '00';
    return String(hours).padStart(2, '0') + ':' + minutes;
});

/** Horario por defecto al activar la restriccion: lunes a viernes en horario de oficina. */
export function defaultAccessSchedule(): AccessSchedule {
    return [1, 2, 3, 4, 5, 6, 7].map(day => ({
        day,
        enabled: day <= 5,
        start: ACCESS_SCHEDULE_DEFAULT_START,
        end: ACCESS_SCHEDULE_DEFAULT_END
    }));
}

/**
 * Normaliza lo que viene de la base a los 7 dias en orden. Tolera dias ausentes (se agregan
 * deshabilitados) y valores fuera de catalogo (se reemplazan por los de por defecto), para que un
 * jsonb editado a mano no rompa el modal.
 */
export function normalizeAccessSchedule(raw: any): AccessSchedule | null {
    if (raw == null) {
        return null;
    }
    const list: any[] = typeof raw === 'string' ? safeParse(raw) : raw;
    if (!Array.isArray(list)) {
        return null;
    }
    return [1, 2, 3, 4, 5, 6, 7].map(day => {
        const found = list.find(d => Number(d?.day) === day);
        return {
            day,
            enabled: !!found?.enabled,
            start: isTimeOption(found?.start) ? found.start : ACCESS_SCHEDULE_DEFAULT_START,
            end: isTimeOption(found?.end) ? found.end : ACCESS_SCHEDULE_DEFAULT_END
        };
    });
}

/** El dia habilitado tiene un rango vacio o invertido. */
export function isInvalidAccessScheduleDay(day: AccessScheduleDay): boolean {
    return day.enabled && day.start >= day.end;
}

function isTimeOption(value: any): boolean {
    return typeof value === 'string' && ACCESS_SCHEDULE_TIME_OPTIONS.includes(value);
}

function safeParse(text: string): any {
    try {
        return JSON.parse(text);
    } catch {
        return null;
    }
}
