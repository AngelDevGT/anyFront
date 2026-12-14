import { Component, HostBinding, Input } from '@angular/core';

interface Snowflake {
    left: number;
    size: number;
    opacity: number;
    duration: number;
    delay: number;
    drift: string;
}

/** La decoracion se muestra del 1 de diciembre al 6 de enero, segun el reloj del navegador. */
export function isHolidaySeason(date: Date): boolean {
    const month = date.getMonth();
    return month === 11 || (month === 0 && date.getDate() <= 6);
}

/**
 * Decoracion navideña (nieve y luces) para las barras oscuras de la app.
 *
 *   <app-holiday-decor></app-holiday-decor>
 *
 * Ocupa todo el contenedor padre, que tiene que estar posicionado (relative, fixed, etc.). No
 * recibe clics, asi que puede ir encima del logo y de los botones. Fuera de temporada no dibuja
 * nada, por lo que no hace falta quitarla del codigo en enero.
 */
@Component({
    selector: 'app-holiday-decor',
    templateUrl: './holiday-decor.component.html',
    styleUrls: ['./holiday-decor.component.scss']
})
export class HolidayDecorComponent {

    /** Para contenedores angostos (menu lateral colapsado): muestra menos copos. */
    @Input() @HostBinding('class.compact') compact = false;

    @HostBinding('attr.aria-hidden') readonly ariaHidden = 'true';

    readonly visible = isHolidaySeason(new Date());

    readonly flakes: Snowflake[] = Array.from({ length: 24 }, () => {
        const duration = 3 + Math.random() * 4;

        return {
            left: Math.random() * 100,
            size: 2 + Math.random() * 3,
            opacity: 0.35 + Math.random() * 0.5,
            duration,
            // Negativo para que al cargar la nieve ya este cayendo, no arrancando toda desde arriba
            delay: -Math.random() * duration,
            drift: `${Math.round(Math.random() * 30 - 15)}px`
        };
    });

    // Alcanzan para el ancho maximo de la barra movil (991px); las que sobran quedan recortadas
    readonly bulbs = Array.from({ length: 42 });
}
