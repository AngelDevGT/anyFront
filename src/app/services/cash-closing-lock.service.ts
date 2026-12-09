import { Injectable } from '@angular/core';
import { Observable, of } from 'rxjs';
import { catchError, map } from 'rxjs/operators';

import { AccountService, CAPABILITIES } from './account.service';
import { DataService } from './data/data.service';
import { cashClosingLockMessage, isLockedByCashClosing } from '@app/helpers/cash-closing-lock';

/**
 * Bloqueo por cierre de caja (EMB-ANY-018) para las pantallas: trae la fecha del ultimo cierre de una
 * tienda y dice si un registro esta bloqueado para el usuario actual.
 *
 * La fecha se consulta cada vez que se abre la pantalla (no se cachea): un cierre nuevo cambia el
 * resultado de inmediato. Si la consulta falla se devuelve null (sin bloqueo en pantalla); la base
 * valida igual al escribir.
 */
@Injectable({ providedIn: 'root' })
export class CashClosingLockService {

    constructor(private dataService: DataService, private accountService: AccountService) {}

    /** Fecha del ultimo cierre de TODAS las tiendas: { [establishmentId]: fecha | null }. */
    allLastClosingDates(): Observable<Record<string, string | null>> {
        return this.dataService.getLastStoreCashClosingDate().pipe(
            map((res: any) => {
                const rows = this.dataService.findJsonValue(res, 'json_result');
                const result: Record<string, string | null> = {};
                (Array.isArray(rows) ? rows : []).forEach((row: any) => {
                    if (row?.establishmentId) result[String(row.establishmentId)] = row.lastClosingDate || null;
                });
                return result;
            }),
            catchError(() => of({} as Record<string, string | null>))
        );
    }

    /** ¿El usuario puede modificar registros cerrados? (Sistema o closing.override) */
    get canOverride(): boolean {
        return this.accountService.can(CAPABILITIES.closingOverride);
    }

    /** Fecha de registro del ultimo cierre no eliminado de la tienda, o null si no tiene. */
    lastClosingDate(establishmentId?: string | null): Observable<string | null> {
        if (!establishmentId) return of(null);
        return this.dataService.getLastStoreCashClosingDate(establishmentId).pipe(
            map((res: any) => {
                const rows = this.dataService.findJsonValue(res, 'json_result');
                const row = Array.isArray(rows) ? rows[0] : rows;
                return (row?.lastClosingDate as string) || null;
            }),
            catchError(() => of(null))
        );
    }

    /** ¿Esta bloqueado el registro para el usuario actual? Quien tiene closing.override nunca lo esta. */
    isLocked(recordDate?: string | Date | null, lastClosingDate?: string | Date | null): boolean {
        if (this.canOverride) return false;
        return isLockedByCashClosing(recordDate, lastClosingDate);
    }

    /** ¿Entro en un cierre, sin importar si el usuario puede modificarlo? (para avisos informativos) */
    isClosed(recordDate?: string | Date | null, lastClosingDate?: string | Date | null): boolean {
        return isLockedByCashClosing(recordDate, lastClosingDate);
    }

    message(lastClosingDate?: string | Date | null): string {
        return cashClosingLockMessage(lastClosingDate);
    }
}
