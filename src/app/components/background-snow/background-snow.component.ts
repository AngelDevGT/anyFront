import { Component, HostBinding } from '@angular/core';

interface Snowflake {
    left: number;
    size: number;
    opacity: number;
    duration: number;
    delay: number;
    drift: string;
}

/** La nieve se muestra del 1 de diciembre al 6 de enero, segun el reloj del navegador. */
export function isHolidaySeason(date: Date): boolean {
    const month = date.getMonth();
    return month === 11 || (month === 0 && date.getDate() <= 6);
}

/**
 * Nieve que cae en el fondo de la app, del mismo gris que la reticula de puntos a la que reemplaza.
 *
 *   <app-background-snow></app-background-snow>
 *
 * Cubre la ventana (position: fixed) con z-index negativo: se pinta sobre el fondo del documento y
 * debajo de todo el contenido, por lo que los contenedores entre `body` y ella no deben tener fondo
 * propio mientras nieva (ver `.snowing` en admin-layout.component.scss). No recibe clics. Fuera de temporada no dibuja nada, por lo que no hace falta
 * quitarla del codigo en enero.
 */
@Component({
    selector: 'app-background-snow',
    templateUrl: './background-snow.component.html',
    styleUrls: ['./background-snow.component.scss']
})
export class BackgroundSnowComponent {

    @HostBinding('attr.aria-hidden') readonly ariaHidden = 'true';

    readonly visible = isHolidaySeason(new Date());

    readonly flakes: Snowflake[] = this.visible ? Array.from({ length: 80 }, () => {
        const duration = 8 + Math.random() * 8;

        return {
            left: Math.random() * 100,
            size: 14 + Math.random() * 18,
            opacity: 0.2 + Math.random() * 0.25,
            duration,
            // Negativo para que al cargar la nieve ya este cayendo, no arrancando toda desde arriba
            delay: -Math.random() * duration,
            drift: `${Math.round(Math.random() * 80 - 40)}px`
        };
    }) : [];
}
