import { Component, OnInit } from '@angular/core';
import { first } from 'rxjs/operators';
import { AccountService, AlertService, DataService } from '@app/services';
import { User } from '@app/models/system/user.model';
import { AccessSchedule, normalizeAccessSchedule } from '@app/helpers/access-schedule';

/** Accion del boton reloj de la tabla. La emite data-table por (modalAction). */
const SCHEDULE_ACTION = 'schedule';

@Component({ 
    templateUrl: 'list.component.html',
    styleUrls: ['list.component.scss']
})
export class ListComponent implements OnInit {
    users?: User[];
    allUsers?: User[];
    searchTerm?: string;
    pageSize = this.dataService.defaultPageSize;
    page = 1;
    entries = this.dataService.tableEntries;
    tableElementsValues?: any;

    // Modal de horario de acceso
    scheduleDialogOpen = false;
    scheduleTarget?: User;
    initialSchedule: AccessSchedule | null = null;
    loadingSchedule = false;
    savingSchedule = false;

    constructor(private readonly accountService: AccountService, private readonly alertService: AlertService, private readonly dataService: DataService) {}

    ngOnInit() {
        this.retriveUsers();
    }

    retriveUsers(){
        this.users = undefined;
        // this.accountService.getAllUsersByFilter({"status": { "id": 2}})
        this.accountService.getAllUsersByFilter({})
            .pipe(first())
            .subscribe({
                next: (users: any) => {
                    this.users = this.dataService.findJsonValue(users, 'json_result') || [];
                    this.allUsers = this.users;
                    this.setTableElements(this.users);
                }
            });
    }

    search(value: any): void {
        this.users = this.allUsers?.filter((val) => {
            if(this.searchTerm){
                const nameMatch = val.name!.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                const emailMatch = val.email!.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                const statusMatch = val.status!.identifier!.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                const roleMatch = val.role!.identifier!.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                const phoneMatch = String(val.phone!).toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                return nameMatch || emailMatch || statusMatch || roleMatch || phoneMatch;
            }
            return true;
        });
        this.setTableElements(this.users);
    }

    // deleteUser(usr: any) {
    //     let deleteUser = Object.assign({}, usr);
    //     deleteUser.status = 3;
    //     usr.isDeleting = true;
    //     this.accountService.delete(deleteUser)
    //         .pipe(first())
    //         .subscribe({
    //             next: () => {
    //             this.alertService.success('Usuario eliminado')
    //             this.retriveUsers()
    //             },
    //             error: error => {
    //                 this.alertService.error(error);
    //             }});
    // }

    setTableElements(elements?: User[]){
        this.tableElementsValues = [];
        elements?.forEach((element) => {
            const curr_row = [
                { type: "avatar_text", value: element.name, header_name: "Nombre" },
                { type: "text", value: element.phone, header_name: "Teléfono" },
                { type: "text", value: element.email, header_name: "Correo" },
                { type: "text", value: element.role?.identifier, header_name: "Rol" },
                {
                    type: "badge",
                    value: element.status?.text || element.status?.identifier,
                    identifier: element.status?.identifier?.toLowerCase(),
                    bg_color: element.status?.bg_color,
                    color: element.status?.color,
                    header_name: "Estado"
                },
                {
                    type: "button",
                    header_name: "Acciones",
                    // La consume el boton con 'action', que en vez de navegar emite (modalAction)
                    data: element,
                    button: [
                        {
                            type: "button",
                            routerLink: "view/" + element.id,
                            colorClass: "dt-btn-view",
                            icon: { class: "material-icons", icon: "visibility" }
                        },
                        {
                            type: "button",
                            routerLink: "edit/" + element.id,
                            colorClass: "dt-btn-edit",
                            icon: { class: "material-icons", icon: "edit" }
                        },
                        // Horario de acceso: solo el rol Sistema
                        ...(this.canManageSchedules ? [{
                            type: "button",
                            action: SCHEDULE_ACTION,
                            colorClass: "dt-btn-secondary",
                            icon: { class: "material-icons", icon: "schedule" },
                            title: "Horario"
                        }] : [])
                    ]
                }
            ];
            this.tableElementsValues.push(curr_row);
        });
    }

    // ── Horario de acceso ────────────────────────────────────────────────────

    /** El horario de acceso solo lo configura el rol Sistema (Administrador ya no). */
    get canManageSchedules(): boolean {
        return this.accountService.isAdminUser();
    }

    onTableAction(event: { target: string; data: any }) {
        if (event.target === SCHEDULE_ACTION && this.canManageSchedules) {
            this.openSchedule(event.data);
        }
    }

    /** El usuario objetivo es rol Sistema: se le puede guardar horario, pero no se aplica. */
    get scheduleTargetIsSystem(): boolean {
        return this.accountService.isSystemRole(this.scheduleTarget?.role);
    }

    private openSchedule(user: User) {
        this.scheduleTarget = user;
        this.initialSchedule = null;
        this.savingSchedule = false;
        this.loadingSchedule = true;
        this.scheduleDialogOpen = true;

        this.accountService.getUserAccessSchedule(user.id!)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    // Si mientras cargaba se cerro el modal o se abrio para otro usuario, se descarta
                    if (!this.isScheduleDialogFor(user)) return;
                    const detail = this.dataService.findJsonValue(response, 'json_result');
                    this.initialSchedule = normalizeAccessSchedule(detail?.accessSchedule);
                    this.loadingSchedule = false;
                },
                error: () => {
                    if (!this.isScheduleDialogFor(user)) return;
                    this.loadingSchedule = false;
                    this.scheduleDialogOpen = false;
                    this.alertService.error('Error al cargar el horario del usuario');
                }
            });
    }

    private isScheduleDialogFor(user: User): boolean {
        return this.scheduleDialogOpen && this.scheduleTarget?.id === user.id;
    }

    onScheduleConfirmed(schedule: AccessSchedule | null) {
        if (!this.scheduleTarget) return;
        this.savingSchedule = true;
        this.accountService.updateUserAccessSchedule(this.scheduleTarget.id!, schedule)
            .pipe(first())
            .subscribe({
                next: () => {
                    this.savingSchedule = false;
                    this.scheduleDialogOpen = false;
                    this.alertService.success(schedule ? 'Horario de acceso guardado' : 'Restricción de horario eliminada');
                },
                error: (error) => {
                    this.savingSchedule = false;
                    this.alertService.error(this.dataService.getErrorMessageResponse(error, 'Error al guardar el horario, consulte con el administrador'));
                }
            });
    }

    onScheduleCancelled() {
        this.scheduleDialogOpen = false;
    }

}