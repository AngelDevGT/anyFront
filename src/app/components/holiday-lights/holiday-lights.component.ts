import { Component, HostBinding } from '@angular/core';
import { isHolidaySeason } from '../background-snow/background-snow.component';

/**
 * Guirnalda de foquitos de colores pegada al borde inferior de las barras oscuras (logo del menu
 * lateral y barra superior en movil).
 *
 *   <app-holiday-lights></app-holiday-lights>
 *
 * Ocupa todo el contenedor padre, que tiene que estar posicionado (relative, fixed, etc.). No
 * recibe clics, asi que puede ir encima del logo y de los botones. Fuera de temporada no dibuja
 * nada, por lo que no hace falta quitarla del codigo en enero.
 */
@Component({
    selector: 'app-holiday-lights',
    templateUrl: './holiday-lights.component.html',
    styleUrls: ['./holiday-lights.component.scss']
})
export class HolidayLightsComponent {

    @HostBinding('attr.aria-hidden') readonly ariaHidden = 'true';

    readonly visible = isHolidaySeason(new Date());

    // Alcanzan para el ancho maximo de la barra movil (991px); las que sobran quedan recortadas
    readonly bulbs = Array.from({ length: 42 });
}
