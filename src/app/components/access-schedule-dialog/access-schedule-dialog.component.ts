import { Component, EventEmitter, Input, OnChanges, Output, SimpleChanges } from '@angular/core';

import {
    ACCESS_SCHEDULE_DAY_NAMES,
    ACCESS_SCHEDULE_TIME_OPTIONS,
    AccessSchedule,
    AccessScheduleDay,
    defaultAccessSchedule,
    isInvalidAccessScheduleDay
} from '@app/helpers/access-schedule';

/**
 * Modal del horario de acceso de un usuario (Sistema > Usuarios, boton reloj).
 *
 *   <app-access-schedule-dialog
 *       [open]="scheduleDialogOpen"
 *       [userName]="scheduleTarget?.name"
 *       [initial]="initialSchedule"
 *       [loading]="loadingSchedule"
 *       [saving]="savingSchedule"
 *       [exempt]="scheduleTargetIsSystem"
 *       (confirm)="onScheduleConfirmed($event)"
 *       (cancel)="onScheduleCancelled()">
 *   </app-access-schedule-dialog>
 *
 * Overlay con *ngIf, igual que app-banks-dialog. Emite el horario completo (7 dias) o null si se
 * apaga la restriccion; guardarlo es cosa del host.
 */
@Component({
    selector: 'app-access-schedule-dialog',
    templateUrl: './access-schedule-dialog.component.html',
    styleUrls: ['./access-schedule-dialog.component.scss']
})
export class AccessScheduleDialogComponent implements OnChanges {

    @Input() open = false;
    @Input() userName?: string;
    /** Horario guardado. null = sin restriccion. Llega despues que [open], cuando responde la lectura. */
    @Input() initial: AccessSchedule | null = null;
    @Input() loading = false;
    @Input() saving = false;
    /** El usuario es rol Sistema: se puede guardar un horario, pero no se le aplica. */
    @Input() exempt = false;

    @Output() confirm = new EventEmitter<AccessSchedule | null>();
    @Output() cancel = new EventEmitter<void>();

    readonly dayNames = ACCESS_SCHEDULE_DAY_NAMES;
    readonly timeOptions = ACCESS_SCHEDULE_TIME_OPTIONS;

    /** Copia de trabajo: cancelar no deja rastro en el host. */
    restricted = false;
    days: AccessSchedule = defaultAccessSchedule();

    /**
     * Se rearma al abrir y al llegar [initial]. Si la lectura llega cuando el usuario ya empezo a
     * editar, igual se aplica: el modal no deja editar mientras carga.
     */
    ngOnChanges(changes: SimpleChanges) {
        const opened = changes['open'] && changes['open'].currentValue && !changes['open'].previousValue;
        if (opened || (changes['initial'] && this.open)) {
            this.reset();
        }
    }

    private reset() {
        this.restricted = !!this.initial;
        this.days = this.initial ? this.initial.map(d => ({ ...d })) : defaultAccessSchedule();
    }

    isInvalid(day: AccessScheduleDay): boolean {
        return isInvalidAccessScheduleDay(day);
    }

    get hasInvalidDays(): boolean {
        return this.restricted && this.days.some(d => isInvalidAccessScheduleDay(d));
    }

    /** Restriccion activa sin ningun dia habilitado: el usuario no podria entrar nunca. */
    get noEnabledDays(): boolean {
        return this.restricted && !this.days.some(d => d.enabled);
    }

    /** Copia el horario del primer dia habilitado a todos los dias habilitados. */
    copyFirstToAll() {
        const first = this.days.find(d => d.enabled);
        if (!first) return;
        this.days.forEach(d => {
            if (d.enabled) {
                d.start = first.start;
                d.end = first.end;
            }
        });
    }

    trackByDay(index: number, day: AccessScheduleDay) {
        return day.day;
    }

    onConfirm() {
        if (this.hasInvalidDays) return;
        this.confirm.emit(this.restricted ? this.days.map(d => ({ ...d })) : null);
    }

    onCancel() {
        this.cancel.emit();
    }
}
