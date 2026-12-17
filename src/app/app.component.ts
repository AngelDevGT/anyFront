import { Component } from '@angular/core';

import { AccountService, ScrollMemoryService } from '@app/services';
import { User } from './models/system/user.model';
import { isHolidaySeason } from './components/background-snow/background-snow.component';

@Component({
  selector: 'app-root',
  templateUrl: './app.component.html',
  styleUrls: ['./app.component.scss']
})
export class AppComponent {
  title = 'embutidos-any';

  user?: User | null;

  /**
   * En temporada la nieve del fondo (app-background-snow, z-index: -1) se pinta debajo de los
   * contenedores, y el `bg-light` de este la tapaba. Sin él se ve el fondo de `body`.
   */
  readonly snowing = isHolidaySeason(new Date());

    // ScrollMemoryService se inyecta acá solo para que exista desde la primera navegación
    constructor(private accountService: AccountService, private scrollMemory: ScrollMemoryService) {
        this.accountService.user.subscribe(x => this.user = x);
    }

    logout() {
        this.accountService.logout();
    }

}
