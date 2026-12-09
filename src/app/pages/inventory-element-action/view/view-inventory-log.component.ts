import { Component, OnInit} from '@angular/core';
import { DatePipe } from '@angular/common';

import { AccountService, AlertService, DataService, measureUnitsConst } from '@app/services';
import { FormControl, FormGroup, Validators } from '@angular/forms';
import { BehaviorSubject, forkJoin } from 'rxjs';
import { ActivityLog } from '@app/models/system/activity-log';
import { User } from '@app/models/system/user.model';
import { LogElement } from '@app/models/system/log-element';
import { ItemsList } from '@app/models/store/item-list.model';
import { ActivatedRoute } from '@angular/router';
import { FinishedProductCreationConsumedElement } from '@app/models/product/fp-creation-consumed-element.model';
import { FinishedProductCreationProducedElement } from '@app/models/product/fp-creation-produced-element.model';
import { Measure } from '@app/models';
import { InventoryElementAction } from '@app/models/inventory/inventory-element-action.model';
import { Inventory } from '@app/models/inventory/inventory.model';
import { formatActionDate } from '@app/helpers/action-date';

/** Tipo de accion "consumo". En el inventario de producto terminado es el consumo de bodega por un pedido. */
const CONSUMPTION_ACTION_TYPE_ID = 8;
/** Tipo de accion "reingreso a tienda por venta cancelada". */
const CANCELLATION_ACTION_TYPE_ID = 16;

@Component({ 
    templateUrl: 'view-inventory-log.component.html',
    styleUrls: ['view-inventory-log.component.scss'],
    providers: [DatePipe]
})
export class ViewInventoryLogComponent implements OnInit {
    inventoryLogs?: InventoryElementAction[];
    allInventoryLogs?: InventoryElementAction[];
    inventoryType?: string;
    unitName?: string;
    productType?: number;
    materialType?: number;
    section?: string;
    title?: string;
    dateRange?: string;
    userOptions?: User[];
    cardElements?: any[];
    logForm!: FormGroup;
    maxDate: Date = new Date();
    searchTerm?: string;
    /**
     * Filtro "Estado": acciones presentes en el historial cargado (Venta, Retiro, Ingreso...). Se
     * arma con lo que trae la consulta, asi que solo aparecen las que existen en el rango elegido.
     */
    actionOptions: string[] = [];
    selectedActions: string[] = [];
    entries = this.dataService.tableEntries;
    pageSize = this.dataService.defaultPageSize;
    page = 1;

    constructor(private dataService: DataService, private route: ActivatedRoute, private accountService: AccountService, 
        private datePipe: DatePipe, private alertService: AlertService) {
        // this.selectedSortOptSubject.subscribe(value => {
        //     this.sortDataByDate(value);
        // });
    }

    ngOnInit() {
        this.route.queryParams.subscribe(params => {
            this.inventoryType = params['type'];
            this.unitName = params['unit'];
            this.productType = params['productType'] ? Number(params['productType']) : undefined;
            this.materialType = params['materialType'] ? Number(params['materialType']) : undefined;
            // this.section = params['sec'];
            // this.title = this.section?.split('|||')[0];
        });
        this.logForm = this.createFormGroup();
        this.retriveActivityLogs();
    }

    retriveActivityLogs(userId?: string, startDate?: string, endDate?: string){
        let activityLogFilter: any = {
            i :{
                inventory_type: this.inventoryType,
                unit_name: this.unitName
            }
        };
        // activityLogFilter.section = this.section;
        if (userId && userId !== ""){
            activityLogFilter.u = { id: userId };
        }
        const nowObject = new Date();
        let startDateObject = new Date(nowObject.getFullYear(), nowObject.getMonth(), 1, 0, 0, 0, 0);
        let endDateObject = nowObject;

        if (startDate && startDate !== "" && endDate && endDate !== "") {
            startDateObject = new Date(startDate);
            endDateObject = new Date(endDate);
            endDateObject.setHours(23, 59, 59, 999);
        } 

        const startDateOnly = new Date(startDateObject).toLocaleDateString('es-GT').replace(/-/g, '/');
        const endDateOnly = new Date(endDateObject).toLocaleDateString('es-GT').replace(/-/g, '/');

        let formmatedStartDateTime = this.datePipe.transform(startDateObject, 'yyyy-MM-dd HH:mm:ss', 'UTC');
        let formmatedEndDateTime = this.datePipe.transform(endDateObject, 'yyyy-MM-dd HH:mm:ss', 'UTC');

        let filterDates = {
            "creation_date$gte": formmatedStartDateTime,
            "creation_date$lte": formmatedEndDateTime
        };

        activityLogFilter = {
            ...activityLogFilter,
            ...filterDates
        };

        this.dateRange = `${startDateOnly} - ${endDateOnly}`;

        // this.cardElements = [];
        let requestArray = [];
        this.inventoryLogs = undefined;
        this.allInventoryLogs = undefined;
        this.cardElements = [];

        let catalogFilter = '';
        switch (this.inventoryType) {
            case 'product_for_sale':
                // V3: trae la fecha de accion, la existencia resultante y el pedido del reingreso
                catalogFilter = 'retriveProductForSaleInventoryActionsV3';
                break;
            case 'raw_material':
                // V4: trae la fecha de accion, el productor (consumos) y la existencia resultante
                catalogFilter = 'retriveRawMaterialInventoryActionsV4';
                break;
            case 'finished_product':
                // V5: trae la fecha de accion, el productor, quien devuelve / recibe, la existencia
                // resultante y la tienda del consumo de bodega
                catalogFilter = 'retriveFinishedProductInventoryActionsV5';
                if (this.productType !== undefined) {
                    activityLogFilter.fp = { finished_product_type_id: this.productType };
                }
                break;
            case 'packaging_material':
                // V4: trae la fecha de accion, el productor (consumos) y la existencia resultante
                catalogFilter = 'retrivePackagingMaterialInventoryActionsV4';
                break;
            default:
                catalogFilter = 'default_catalog';
                break;
        }

        requestArray.push(this.dataService.getAllInventoryLogsByFilter(activityLogFilter, catalogFilter));
        if (this.userOptions == undefined) {
            requestArray.push(this.accountService.getAllUsersByFilter({ status_id: 2 }));
        }

        forkJoin(requestArray).subscribe({
            next: (result: any) => {
                this.inventoryLogs = this.dataService.findJsonValue(result[0], 'json_result') || [];
                this.allInventoryLogs = this.inventoryLogs;
                if (result[1]) {
                    this.userOptions = this.dataService.findJsonValue(result[1], 'json_result') || [];
                }
            },
            error: (e) =>  this.alertService.error(this.dataService.findJsonValue(e, 'AcknowledgementDescription')),
            complete: () => {
                this.setActionOptions(this.allInventoryLogs);
                this.applyFilters();
            }
        });
    }

    initConstantValues(){

    }

    /** Inventarios cuyo historial trae la fecha de accion. */
    get showsActionDate(): boolean {
        return this.inventoryType === 'raw_material'
            || this.inventoryType === 'packaging_material'
            || this.inventoryType === 'finished_product'
            || this.inventoryType === 'product_for_sale';
    }

    /** Nombre de la accion para el filtro "Estado". Es el mismo texto del titulo de la tarjeta. */
    private getActionLabel(log: InventoryElementAction): string {
        return log.actionType?.action || log.actionType?.name || 'Sin acción';
    }

    /**
     * Opciones del filtro con las acciones del historial recien cargado. Cada consulta nueva
     * (otro usuario u otro rango de fechas) vuelve a dejar todas seleccionadas.
     */
    private setActionOptions(logs?: InventoryElementAction[]) {
        const labels = new Set((logs || []).map(log => this.getActionLabel(log)));
        this.actionOptions = Array.from(labels).sort((a, b) => a.localeCompare(b, 'es'));
        this.selectedActions = [...this.actionOptions];
    }

    get allActionsSelected(): boolean {
        return this.selectedActions.length === this.actionOptions.length;
    }

    /** Texto del select cuando estan todas: "Todos" en vez de la lista completa. */
    get selectedActionsText(): string {
        if (this.allActionsSelected) return 'Todos';
        return this.selectedActions.join(', ');
    }

    toggleAllActions() {
        this.selectedActions = this.allActionsSelected ? [] : [...this.actionOptions];
        this.applyFilters();
    }

    search(value: any): void {
        this.applyFilters();
    }

    /** Aplica el filtro "Estado" y la busqueda sobre el historial cargado. */
    applyFilters(): void {
        if (this.allInventoryLogs) {
            const selected = new Set(this.selectedActions);
            const term = this.searchTerm?.toLocaleLowerCase();
            this.inventoryLogs = this.allInventoryLogs.filter((val) => {
                if (!selected.has(this.getActionLabel(val))) {
                    return false;
                }
                if (term) {
                    const descriptionMatch = val.actionType?.name?.toLowerCase().includes(term);
                    const reasonMatch = val.reason?.toLowerCase().includes(term);
                    const elementMatch = val.element?.name?.toLowerCase().includes(term);
                    const userMatch = val.creatorUser?.name?.toLowerCase().includes(term);
                    // Tienda / pedido: se busca sobre el mismo texto que muestra la tarjeta
                    // ("Tienda X · Pedido #12", "#12 · 01/12/2026"). En los inventarios y acciones
                    // que no traen el dato el texto es null y no participa en la busqueda.
                    const storeMatch = this.getConsumptionStoreText(val)?.toLowerCase().includes(term);
                    const orderMatch = this.getStoreOrderText(val)?.toLowerCase().includes(term);
                    return descriptionMatch || userMatch || reasonMatch || elementMatch || storeMatch || orderMatch;
                }
                return true;
            });
        }
        this.setCardElements(this.inventoryLogs);
    }

    setCardElements(elements?: InventoryElementAction[]) {
        elements = elements?.sort((a, b) => new Date(b.creationDate!).getTime() - new Date(a.creationDate!).getTime());
        this.cardElements = [];
        elements?.forEach((element: InventoryElementAction) => {
            const registrationDate = this.dataService.getLocalDateTimeFromUTCTime(element.creationDate!);
            let cardElement = [
                { value: element.actionType?.color, title: "cardColor", type: "color" },
                { value: element.actionType?.action, title: "", type: "title" },
                { value: registrationDate, title: "Fecha", type: "row" },
                { value: element.actionType?.name, title: "Descripcion", type: "row" },
                { value: element.reason, title: "Razon", type: "row" },
                { value: element.element?.name, title: "Elemento", type: "row" },
                { value: `${element.quantity} ${element.measure?.identifier}(s)`, title: "Cantidad", type: "row" },
                { value: `${element.creatorUser?.name} (${element.creatorUser?.email})`, title: "Usuario", type: "row" },
            ]
            // Existencia despues de la accion (EMB-ANY-017). Las anteriores a 2026-12-07 no la tienen
            // y la fila se omite; resultante - cantidad = existencia anterior (misma medida).
            if (element.resultingQuantity !== null && element.resultingQuantity !== undefined && element.resultingQuantity !== '') {
                cardElement.splice(7, 0, {
                    value: `${this.formatQuantity(element.resultingQuantity)} ${element.measure?.identifier}(s)`,
                    title: "Existencia después",
                    type: "row"
                });
            }
            // Fecha de accion: solo en los inventarios que la registran. Los movimientos anteriores
            // a la columna no la tienen y muestran la de registro.
            if (this.showsActionDate) {
                cardElement.splice(3, 0, {
                    value: formatActionDate(element.actionDate) ?? registrationDate,
                    title: "Acción",
                    type: "row"
                });
            }
            // Productor: solo lo traen los registros de producto terminado y los consumos de
            // materia prima / material de empaque posteriores al cambio
            if (element.producer?.name) {
                cardElement.push({ value: element.producer.name, title: "Productor", type: "row" });
            }
            // Consumo de bodega por un pedido (EMB-ANY-014): tienda y numero del pedido
            if (this.inventoryType === 'finished_product' && element.actionTypeId === CONSUMPTION_ACTION_TYPE_ID) {
                cardElement.push({
                    value: this.getConsumptionStoreText(element) ?? '--',
                    title: "Tienda",
                    type: "row"
                });
            }
            // Reingreso por venta cancelada (EMB-ANY-009): ultimo pedido recibido de la tienda
            if (element.actionTypeId === CANCELLATION_ACTION_TYPE_ID) {
                cardElement.push({
                    value: this.getStoreOrderText(element) ?? 'Sin pedido',
                    title: "Pedido",
                    type: "row"
                });
            }
            // Devoluciones: de que inventario sale y a cual entra
            if (element.returnFrom || element.returnTo) {
                cardElement.push({ value: element.returnFrom || 'Sin dato', title: "Devuelve", type: "row" });
                cardElement.push({ value: element.returnTo || 'Sin dato', title: "Recibe", type: "row" });
            }

            this.cardElements?.push(cardElement);
        });
    }

    /**
     * "Tienda X · Pedido #12" del consumo de bodega (EMB-ANY-014). null si la accion no es un
     * consumo de producto terminado o no se pudo identificar la tienda.
     */
    private getConsumptionStoreText(element: InventoryElementAction): string | null {
        if (this.inventoryType !== 'finished_product' || element.actionTypeId !== CONSUMPTION_ACTION_TYPE_ID) return null;
        const store = element.consumptionStore;
        if (!store?.name) return null;
        return store.name + (store.orderNumber != null ? ` · Pedido #${store.orderNumber}` : '');
    }

    /** "#12 · 01/12/2026" del reingreso por cancelacion (EMB-ANY-009). null si no aplica o no tiene pedido. */
    private getStoreOrderText(element: InventoryElementAction): string | null {
        if (element.actionTypeId !== CANCELLATION_ACTION_TYPE_ID) return null;
        const order = element.storeOrder;
        if (!order) return null;
        return `#${order.orderNumber ?? '--'}${order.date ? ' · ' + formatActionDate(order.date) : ''}`;
    }

    /** Hasta 2 decimales sin ceros de mas. */
    private formatQuantity(value: string | number): string {
        const n = Number(value);
        return Number.isNaN(n) ? String(value) : String(Math.round(n * 100) / 100);
    }

    createFormGroup() {
        return new FormGroup({
            user: new FormControl('', [Validators.maxLength(45)]),
            startDate: new FormControl('', [Validators.maxLength(45)]),
            endDate: new FormControl('', [Validators.maxLength(45)])
        });
    }

    filterElements(){
        let filters = this.logForm.value;
        this.retriveActivityLogs(filters.user, filters.startDate, filters.endDate);
    }

}