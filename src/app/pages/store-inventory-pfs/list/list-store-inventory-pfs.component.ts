import { Component, OnInit, AfterViewInit, ViewChild } from '@angular/core';
import { concatMap, first } from 'rxjs/operators';
import {map, startWith} from 'rxjs/operators';
import {MatTableDataSource} from '@angular/material/table';
import { actionTypeValues } from '@app/services';

import { AccountService, AlertService, CAPABILITIES, DataService, ExcelService, UNIT_VIEWS } from '@app/services';
import { FormControl, FormGroup, Validators } from '@angular/forms';
import { RawMaterialOrder } from '@app/models/raw-material/raw-material-order.model';
import { Inventory } from '@app/models/inventory/inventory.model';
import { InventoryElement } from '@app/models/inventory/inventory-element.model';
import { RawMaterialByProvider } from '@app/models/raw-material/raw-material-by-provider.model';
import { Measure } from '@app/models';
import { UnitBase } from '@app/models/auxiliary/unit-base.model';
import { BehaviorSubject, forkJoin } from 'rxjs';
import { MovementWarehouseToFactory } from '@app/models/inventory/movement-store-to-factory.model';
import { ActivatedRoute, Router } from '@angular/router';
import { UpdateInventoryElement } from '@app/models/inventory/update-inventory-element.model';
import { ActivityLog } from '@app/models/system/activity-log';
import { BulkInventoryAction, InventoryActionItem } from '@app/components/bulk-inventory-dialog/bulk-inventory-dialog.component';
import { actionDateValidator, formatActionDate, todayActionDate } from '@app/helpers/action-date';

/** Movimiento de /retrieveStoreInventoryOrdersV3. Cantidades en la medida del elemento de inventario. */
interface StoreInventoryOrder {
    /** REG = pedido recibido, AGR = ingreso manual, CAN = reingreso por venta cancelada. */
    kind: 'REG' | 'AGR' | 'CAN';
    /** En REG, y en los CAN hechos desde 2026-12-07 (pedido recibido mas reciente al cancelar). */
    orderId?: string | null;
    orderNumber?: number | null;
    quantity: number;
    /** Lo que de este movimiento sigue en inventario. Menor a quantity solo en el mas antiguo. */
    remaining: number;
    /** 'YYYY-MM-DD': recepcion del pedido o registro del movimiento. */
    date: string;
}

@Component({ 
    templateUrl: 'list-store-inventory-pfs.component.html',
    styleUrls: ['list-store-inventory-pfs.component.scss']
})
export class ListStoreInventoryPFSComponent implements OnInit {

    submitting = false;
    storeName?: string;
    establishmentId?: string;
    /** Sin tienda en la ruta no se consulta nada. */
    storeSelected = false;
    inventory?: Inventory;
    inventoryElements?: InventoryElement[];
    allInventoryElements?: InventoryElement[];
    selectedInventoryElement?: InventoryElement;
    productForSaleForm!: FormGroup;
    selectedMeasure?: Measure;
    elements: any = [];
    measureOptions?: Measure[];
    generalMeasureOptions?: Measure[];
    inventoryUnitBase?: UnitBase;
    currentMeasureQuantity = 0;
    filteredMeasureOptions?: Measure[];
    selectedQuantity = 0;
    formQuantity = 0;
    modalSelectedQuantity = 0;
    modalFinalQuantity = 0;
    modalUnitBaseTotalQuantity = 0;
    searchTerm?: string;
    entries = this.dataService.tableEntries;
    selectedMeasureTable?: Measure;
    /** Id de UNIT_VIEWS elegido en el selector de Unidad; undefined cuando es una medida normal. */
    selectedUnitView?: string;
    weightMeasureOptions?: Measure[];
    selectedMeasureTableSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    selectedWeightMeasure?: Measure;
    selectedWeightMeasureSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    pageSize = this.dataService.defaultPageSize;
    page = 1;
    tableElementsValues?: any;
    savingInventoryActions = false;
    /** Tope del campo "Fecha de acción" de los modales: hoy. */
    maxActionDate = todayActionDate();
    private readonly activityLogBaseName = "Acciones de Producto para Venta en tienda";
    activityLogName = this.activityLogBaseName;

    /**
     * "Ver pedidos": pedidos recibidos (REG), ingresos manuales (AGR) y reingresos por venta
     * cancelada (CAN) mas recientes de cada producto, hasta cubrir la cantidad
     * actual. Se piden al activarlo y se vuelven a pedir con cada recarga mientras siga activo.
     */
    showOrders = false;
    loadingOrders = false;
    /** element_fk (id del productForSale) -> pedidos, del mas reciente al mas antiguo. */
    private storeOrders = new Map<string, StoreInventoryOrder[]>();

    constructor(private accountService: AccountService, private dataService: DataService, private route: ActivatedRoute, private alertService: AlertService, private router: Router, private excelService: ExcelService) {}

    ngOnInit() {

        this.selectedMeasureTableSubject.subscribe(value => {
            this.setMeasure(String(value));
        });

        this.selectedWeightMeasureSubject.subscribe(value => {
            this.setWeightMeasure(String(value));
        });

        this.productForSaleForm = this.createProductForSaleFormGroup();

        // La tienda viaja en la ruta y ya viene filtrada por el listado de tiendas. El nombre sale
        // de la respuesta del inventario.
        this.route.paramMap.subscribe(params => this.onStoreChange(params.get('id') ?? undefined));
    }

    /** Sin tienda no se consulta nada y la tabla queda vacia. */
    private onStoreChange(establishmentId?: string) {
        this.storeSelected = !!establishmentId;
        this.storeName = undefined;
        this.establishmentId = establishmentId;

        if (!establishmentId) {
            this.inventory = undefined;
            this.inventoryElements = [];
            this.allInventoryElements = [];
            this.tableElementsValues = [];
            return;
        }
        this.loadInventory(establishmentId);
    }

    /**
     * La tabla ya usa `inventoryElements` sin definir como senal de carga; los botones del
     * encabezado cuelgan de lo mismo para no quedar visibles sobre datos viejos mientras se
     * repite la consulta (por ejemplo, al recargar despues de un movimiento).
     */
    get inventoryLoaded(): boolean {
        return !!this.inventoryElements;
    }

    private loadInventory(establishmentId: string) {
        this.inventory = undefined;
        this.inventoryElements = undefined;
        // Se limpia tambien lo que alimenta al dialogo masivo y a Exportar: si sobrevive a la
        // recarga, esas acciones trabajan sobre las cantidades anteriores.
        this.allInventoryElements = undefined;
        this.tableElementsValues = [];
        this.searchTerm = undefined;
        let requestArray = [];

        // V5 devuelve ademas el costo del producto para venta; solo se pide con la capacidad costRead.
        // Las dos (V4/V5) traen las unidades por cajilla del producto terminado.
        requestArray.push(this.dataService.getInventoryByType({unit_name: establishmentId}, this.canReadCost() ? 'retrieveProductForSaleInventoryV5' : 'retrieveProductForSaleInventoryV4'));
        requestArray.push(this.dataService.getAnyComponent({}, 'getMeasure')); // measureRequest

        forkJoin(requestArray).subscribe({
            next: (result: any) => {
                this.inventory = this.dataService.findJsonValue(result[0], 'json_result') || {};
                this.measureOptions = this.dataService.findJsonValue(result[1], 'json_result') || [];
            },
            error: (e) =>  console.error('Se ha producido un error al realizar una(s) de las peticiones', e),
            complete: () => {
                // console.log('complete')
                // Las vistas van al final para no mover el valor por defecto (posicion 1).
                this.generalMeasureOptions = [
                    ...(this.measureOptions?.filter(meas => meas.unitBase?.name === "Unidad") ?? []),
                    ...UNIT_VIEWS
                ];
                this.selectedUnitView = undefined;
                if(this.generalMeasureOptions)
                        this.selectedMeasureTable = this.generalMeasureOptions[1];
                this.weightMeasureOptions = this.measureOptions?.filter(meas => meas.unitBase?.name === "Libra");
                if(this.weightMeasureOptions)
                    this.selectedWeightMeasure = this.weightMeasureOptions[1];
                if (this.inventory && this.inventory.id){
                    this.inventoryElements = this.inventory?.inventoryElements;
                    this.allInventoryElements = this.inventoryElements;
                    this.setTableElements(this.inventoryElements);
                    this.storeName = this.inventory.establishment?.name;
                    this.activityLogName = this.activityLogBaseName + "|||" + this.inventory.establishment?.id;
                    // Otra tienda o cantidades nuevas: los pedidos que las cubren tambien cambian
                    if (this.showOrders) {
                        this.loadOrders();
                    }
                } else {
                    this.inventoryElements = [];
                    this.allInventoryElements = [];
                    this.tableElementsValues = [];
                }
            }
        });
    }

    /** Los botones de agregar, quitar y devolver a bodega. */
    canWriteInventory(){
        return this.accountService.can(CAPABILITIES.inventoryStoreWrite);
    }

    /** Boton "Ver pedidos": solo Sistema y Administrador (inventory.registrations.read). */
    canViewRegistrations(){
        return this.accountService.can(CAPABILITIES.inventoryRegistrationsRead);
    }

    /** La columna Costo. Define ademas que endpoint se pide: solo V3 trae el costo. */
    canReadCost(){
        return this.accountService.can(CAPABILITIES.costRead);
    }

    search(value: any): void {
        if (this.allInventoryElements){
            this.inventoryElements = this.allInventoryElements?.filter((val) => {
                if(this.searchTerm){
                    const nameMatch = val.productForSale?.finishedProduct?.name?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                    const measureMatch = val.measure?.identifier?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());

                    return nameMatch || measureMatch;
                }
                return true;
            });
        }
        this.setTableElements(this.inventoryElements);
    }

    setWeightMeasure(measureId: string){
        if(measureId){
            this.selectedWeightMeasure = this.measureOptions?.find(meas => String(meas.id) === measureId);
            this.setTableElements(this.inventoryElements);
        }
    }

    setMeasure(measureId: string){
        if(measureId){
            const unitView = UNIT_VIEWS.find(view => view.id === measureId);
            this.selectedUnitView = unitView?.id;
            // En las vistas, Medida/Cantidad/Precio se muestran por unidad (factor 1).
            this.selectedMeasureTable = unitView
                ? this.dataService.getUnitViewMeasure(this.measureOptions)
                : this.measureOptions?.find(meas => String(meas.id) === measureId);
            this.setTableElements(this.inventoryElements);
        }
    }

    // ── Pedidos que cubren el inventario ─────────────────────────────────────

    toggleOrders() {
        this.showOrders = !this.showOrders;
        if (this.showOrders) {
            this.loadOrders();
        } else {
            this.setTableElements(this.inventoryElements);
        }
    }

    private loadOrders() {
        const requestedStore = this.establishmentId;
        this.loadingOrders = true;
        this.dataService.getStoreInventoryOrders(this.inventory?.inventoryType, this.inventory?.unitName)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    // Si mientras cargaba se cambio de tienda, la recarga ya pidio los de la nueva
                    if (requestedStore !== this.establishmentId) return;
                    const rows: { elementId: string, entries: StoreInventoryOrder[] | null }[] =
                        this.dataService.findJsonValue(response, 'json_result') || [];
                    this.storeOrders = new Map(rows.map(row => [String(row.elementId), row.entries || []]));
                    this.loadingOrders = false;
                    this.setTableElements(this.inventoryElements);
                },
                error: () => {
                    if (requestedStore !== this.establishmentId) return;
                    this.loadingOrders = false;
                    this.showOrders = false;
                    this.alertService.error('Error al cargar los pedidos del inventario');
                }
            });
    }

    /**
     * Una linea por movimiento: tipo (REG pedido / AGR manual / CAN cancelacion), numero de pedido
     * si es REG, fecha y cantidad en la unidad de la barra. Si del mas antiguo solo queda una parte
     * en inventario, se indica cuanto.
     */
    private orderDetails(element: InventoryElement, tableMeasure?: Measure): string[] {
        const orders = this.storeOrders.get(String(element.productForSale?.id)) || [];
        if (!orders.length) {
            return ['Sin pedidos ni ingresos'];
        }
        const measureName = this.dataService.getConvertedMeasureName(tableMeasure, this.selectedWeightMeasure, element.measure);
        const convert = (quantity: number) =>
            this.dataService.getConvertedMeasure(Number(quantity), tableMeasure, this.selectedWeightMeasure, element.measure);
        return orders.map(order => {
            const date = formatActionDate(order.date) ?? '';
            // CAN: el pedido que guardo la cancelacion, o "Sin pedido" (cancelaciones anteriores o sin
            // pedido recibido con ese producto)
            const label = order.kind === 'REG'
                ? `REG · Pedido #${order.orderNumber}`
                : order.kind === 'CAN'
                    ? (order.orderNumber != null ? `CAN · Pedido #${order.orderNumber}` : 'CAN · Sin pedido')
                    : order.kind;
            let line = `${label} · ${date} · ${convert(order.quantity)} ${measureName}`;
            // Distinto (no solo menor): con la V4, si la existencia supera todo lo que entro, el pedido
            // mas antiguo absorbe el excedente y "quedan" puede ser mayor que la cantidad del pedido.
            if (Number(order.remaining) !== Number(order.quantity)) {
                line += ` · quedan ${convert(order.remaining)}`;
            }
            return line;
        });
    }

    setTableElements(elements?: InventoryElement[]){
        this.tableElementsValues = [];
        elements?.forEach((element: InventoryElement) => {
            const unitsPerBox = element.productForSale?.finishedProduct?.unitsPerBox;
            // "Cajilla" usa la cajilla de cada producto en Cantidad, Precio y Costo.
            const tableMeasure = this.dataService.getMeasureForUnitsPerBox(this.selectedMeasureTable, unitsPerBox);
            let curr_row: any = [
                    {
                        type: "text", value: element.productForSale?.finishedProduct?.name, header_name: "Producto", style: "width: 30%", id: element.productForSale?.id,
                        details: this.showOrders && !this.loadingOrders ? this.orderDetails(element, tableMeasure) : undefined
                    },
                    { type: "text", value: this.dataService.getConvertedMeasureName(tableMeasure, this.selectedWeightMeasure, element.measure), header_name: "Medida", style: "width: 15%" },
                    { type: "text", value: this.dataService.getConvertedMeasure(Number(element.quantity), tableMeasure, this.selectedWeightMeasure, element.measure), header_name: "Cantidad", style: "width: 15%" },
                    { type: "text", value: this.dataService.getConvertedPrice(Number(element.productForSale?.price), tableMeasure, this.selectedWeightMeasure, element.measure), header_name: "Precio", style: "width: 15%", exportValue: this.dataService.getConvertedPriceRaw(Number(element.productForSale?.price), tableMeasure, this.selectedWeightMeasure, element.measure), exportFormat: '"Q. "#,##0.00' }
            ];
            // El costo solo viaja en la respuesta (V5) cuando el usuario tiene costRead.
            if(this.canReadCost()){
                const cost = element.productForSale?.cost;
                curr_row.push({
                    type: "text",
                    value: cost != null ? this.dataService.getConvertedPrice(Number(cost), tableMeasure, this.selectedWeightMeasure, element.measure) : '-',
                    header_name: "Costo",
                    style: "width: 15%",
                    exportValue: cost != null ? this.dataService.getConvertedPriceRaw(Number(cost), tableMeasure, this.selectedWeightMeasure, element.measure) : null,
                    exportFormat: cost != null ? '"Q. "#,##0.00' : undefined
                });
            }
            // Cajillas/Docenas/Unidades van despues de Precio y Costo: esos dos siguen siendo por
            // unidad y pegados a Cantidad no se confunden con el reparto.
            curr_row.push(...this.dataService.getUnitViewCells(this.selectedUnitView, element, unitsPerBox));
            if(this.canWriteInventory()){
                curr_row.push({
                    type: "modal_button",
                    style: "white-space: nowrap width: 30%",
                    header_name: "Acciones",
                    data: element,
                    button: [
                        {
                            type: "button",
                            data_bs_target: "#addInventoryRawMaterialModal",
                            colorClass: "dt-btn-view",
                            icon: { class: "material-icons", icon: "add_circle" },
                            title: "Agregar"
                        },
                        {
                            type: "button",
                            data_bs_target: "#removeInventoryRawMaterialModal",
                            colorClass: "dt-btn-delete",
                            icon: { class: "material-icons", icon: "remove_circle" },
                            title: "Eliminar"
                        },
                        {
                            type: "button",
                            data_bs_target: "#returnToWarehouseModal",
                            colorClass: "dt-btn-warning",
                            icon: { class: "material-icons", icon: "undo" },
                            title: "Devolver"
                        }
                    ]
                });
            }
            this.tableElementsValues.push(curr_row);
        });
    }

    get r() {
        return this.productForSaleForm.controls;
    }

    restQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        this.selectedMeasure = this.selectedInventoryElement?.measure;
        this.currentMeasureQuantity = Number(this.selectedMeasure?.unitBase?.quantity);
        this.calculateModalQuantity('rest');
    }

    sumQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        this.selectedMeasure = this.selectedInventoryElement?.measure;
        this.currentMeasureQuantity = Number(this.selectedMeasure?.unitBase?.quantity);
        this.calculateModalQuantity('sum');
    }

    setQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        this.calculateModalQuantity();
    }

    get quantityInput(){
        return this.productForSaleForm.get('quantity');
    }

    calculateModalQuantity(actionType?: string) {
        this.setInventoryElementElements();
        let totalQuantity = Number(this.formQuantity)*Number(this.currentMeasureQuantity) || 0;
        this.modalUnitBaseTotalQuantity = Number(this.inventoryUnitBase?.quantity) * Number(this.selectedInventoryElement?.quantity);
        if(actionType === 'rest'){
            if(totalQuantity > this.modalUnitBaseTotalQuantity){
                this.quantityInput?.setValue('0');
                this.formQuantity = 0;
                totalQuantity = 0;
            }
            this.modalFinalQuantity = this.modalUnitBaseTotalQuantity - totalQuantity;

        } else if(actionType === 'sum'){
            this.modalFinalQuantity = this.modalUnitBaseTotalQuantity + totalQuantity;
        }
        this.modalSelectedQuantity = totalQuantity;
    }

    onAddRemoveInventoryElement(actionTypeId: number){
        let inventoryType = this.inventory?.inventoryType;
        let unitName = this.inventory?.unitName;
        let elementId = this.selectedInventoryElement?.productForSale?.id;
        let selectedMeasureId = this.selectedMeasure?.id;
        let elementQuantity = String(this.formQuantity);
        let reason = this.operationReasonInput?.value;

        let addToInventory: any = {
            inventoryType: inventoryType,
            unitName: unitName,
            elementId: elementId,
            selectedMeasureId: selectedMeasureId,
            elementQuantity: elementQuantity,
            reason: reason,
            actionTypeId: actionTypeId,
            actionDate: this.operationActionDateInput?.value
        };
        this.submitting = true;
        // V2: guarda la fecha de accion
        this.dataService.addRemoveInventoryElementV2(addToInventory)
        .pipe(first())
        .subscribe({
            next: () => {
                this.router.navigateByUrl('/').then(() => {
                    this.alertService.success('Movimiento de inventario realizado correctamente', { keepAfterRouteChange: true });
                    this.router.navigate(['/store/inventory/' + this.inventory?.establishment?.id]);
                });
            },
            error: error => {
                this.submitting = false;
                let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error en movimiento de inventario, contacte con Administracion');
                this.alertService.error(errorMessage);
            }
        });
    }

    onAddMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.add_pfs_manual.actionType.id);
    }

    onDeleteMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.remove_pfs_manual.actionType.id);
    }

    onReturnToWarehouseForm(){
        let params = {
            inventoryType: this.inventory?.inventoryType,
            unitName: this.inventory?.unitName,
            elementId: this.selectedInventoryElement?.productForSale?.id,
            measureId: this.selectedMeasure?.id,
            quantity: this.formQuantity,
            reason: this.operationReasonInput?.value,
            actionDate: this.operationActionDateInput?.value
        };

        this.submitting = true;
        this.dataService.returnPFSToWarehouse(params)
        .pipe(first())
        .subscribe({
            next: () => {
                this.router.navigateByUrl('/').then(() => {
                    this.alertService.success('Devolución a bodega realizada correctamente', { keepAfterRouteChange: true });
                    this.router.navigate(['/store/inventory/' + this.inventory?.establishment?.id]);
                });
            },
            error: error => {
                this.submitting = false;
                let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error en devolución a bodega, contacte con Administracion');
                this.alertService.error(errorMessage);
            }
        });
    }


    // onAddMaterialForm(){
    //     this.tableElementsValues.forEach((curr_row: any) => {
    //         if(curr_row[0].id === this.selectedInventoryElement?.productForSale?.id){
    //             let buttons = curr_row[4].button;
    //             buttons[0].submitting = true;
    //             buttons.forEach((btn: any) => {
    //                 btn.disabled = true;
    //             });
    //         }
    //     });
    //     let addToInventory: UpdateInventoryElement = {
    //         inventoryID: "65bf467e008f7e88678d3927",
    //         inventoryTypeID: "4",
    //         elementID: this.selectedInventoryElement?.productForSale?.id,
    //         newQuantity: String(this.modalFinalQuantity),
    //     }
    //     let activityLog: ActivityLog = {
    //         action: "add",
    //         section: this.activityLogName,
    //         description: "Adicion del producto para venta '" + this.selectedInventoryElement?.productForSale?.finishedProduct?.name + "' al inventario de tienda",
    //         extra: {
    //             inventoryElement: this.selectedInventoryElement,
    //             reason: this.operationReasonInput?.value
    //         },
    //         request: addToInventory
    //     }
    //     this.dataService.updateInventoryElement(addToInventory)
    //     .pipe(concatMap((result: any) => {
    //         activityLog.response = result;
    //         activityLog.status = result.updateInventoryElementResponse.AcknowledgementIndicator;
    //         return this.dataService.addActivityLog(activityLog);
    //     }))
    //     .subscribe({
    //         next: () => {
    //             this.router.navigateByUrl('/').then(() => {
    //                 this.alertService.success('Accion de inventario realizado correctamente', { keepAfterRouteChange: true });
    //                 this.router.navigate(['/establishments/inventory/' + this.inventory?.establishment?.id]);
    //             });
    //         },
    //         error: error => {
    //             this.alertService.error('Error en accion de inventario, contacte con Administracion');
    //     }});    
    // }

    // onDeleteMaterialForm(){
    //     this.tableElementsValues.forEach((curr_row: any) => {
    //         if(curr_row[0].id === this.selectedInventoryElement?.productForSale?.id){
    //             let buttons = curr_row[4].button;
    //             buttons[1].submitting = true;
    //             buttons.forEach((btn: any) => {
    //                 btn.disabled = true;
    //             });
    //         }
    //     });
    //     let deleteFromInventory: UpdateInventoryElement = {
    //         inventoryID: "65bf467e008f7e88678d3927",
    //         inventoryTypeID: "4",
    //         elementID: this.selectedInventoryElement?.productForSale?.id,
    //         newQuantity: String(this.modalFinalQuantity),
    //     }
    //     let activityLog: ActivityLog = {
    //         action: "remove",
    //         section: this.activityLogName,
    //         description: "Retiro de Producto para Venta '" + this.selectedInventoryElement?.productForSale?.finishedProduct?.name + "' del inventario de tienda",
    //         extra: {
    //             inventoryElement: this.selectedInventoryElement,
    //             reason: this.operationReasonInput?.value
    //         },
    //         request: deleteFromInventory
    //     }
    //     this.dataService.updateInventoryElement(deleteFromInventory)
    //     .pipe(concatMap((result: any) => {
    //         activityLog.response = result;
    //         activityLog.status = result.updateInventoryElementResponse.AcknowledgementIndicator;
    //         return this.dataService.addActivityLog(activityLog);
    //     }))
    //     .subscribe({
    //         next: () => {
    //             this.router.navigateByUrl('/').then(() => {
    //                 this.alertService.success('Movimiento de inventario realizado correctamente', { keepAfterRouteChange: true });
    //                 this.router.navigate(['/establishments/inventory/' + this.inventory?.establishment?.id]);
    //             });
    //         },
    //         error: error => {
    //             this.alertService.error('Error en movimiento de inventario, contacte con Administracion');
    //     }});
    // }

    /**
     * Filas del dialogo de acciones masivas. La cantidad de `inventory_element` esta en la unidad
     * base del elemento (Unidad / Libra), asi que se manda tal cual junto con su propia medida:
     * lo escrito en la casilla es directamente comparable con lo que hay en inventario.
     */
    get inventoryActionItems(): InventoryActionItem[] {
        return (this.allInventoryElements ?? []).map(element => ({
            id: String(element.productForSale?.id),
            title: element.productForSale?.finishedProduct?.name,
            measureId: element.measure?.id,
            unitName: element.measure?.unitBase?.name,
            quantity: Number(element.quantity) || 0
        }));
    }

    /** Agregar, eliminar o devolver varios productos de una sola vez, con un unico comentario. */
    onSaveInventoryActions(event: BulkInventoryAction){
        if(!event.items.length) return;

        const movements = event.items.map(item => ({
            inventoryType: this.inventory?.inventoryType,
            unitName: this.inventory?.unitName,
            elementId: item.id,
            measureId: item.measureId,
            quantity: item.quantity,
            creatorUserId: this.accountService.userValue.uuid,
            comment: event.comment,
            actionDate: event.actionDate
        }));

        // Devolver mueve dos inventarios (saca de tienda, entra a bodega) y tiene su propio endpoint.
        // Los dos guardan la fecha de accion (la devolucion, en sus dos movimientos).
        const request = event.action === 'return'
            ? this.dataService.multiReturnPFSToWarehouse(movements)
            : this.dataService.multiAddRemoveInventoryElementV2(movements.map(movement => ({
                ...movement,
                actionTypeId: event.action === 'add'
                    ? actionTypeValues.add_pfs_manual.actionType.id
                    : actionTypeValues.remove_pfs_manual.actionType.id
            })));

        const successMessage = event.action === 'add'
            ? 'Productos agregados al inventario correctamente'
            : event.action === 'remove'
                ? 'Productos eliminados del inventario correctamente'
                : 'Devolución a bodega realizada correctamente';

        this.savingInventoryActions = true;
        request.pipe(first()).subscribe({
            next: () => {
                this.savingInventoryActions = false;
                this.alertService.success(successMessage);
                if(this.establishmentId) this.loadInventory(this.establishmentId);
            },
            error: error => {
                this.savingInventoryActions = false;
                let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error en movimiento de inventario, contacte con Administracion');
                this.alertService.error(errorMessage);
            }
        });
    }

    goToActionsHistory(){
        this.router.navigate(['/activityLog/view'], { queryParams: { type: this.inventory?.inventoryType, unit: this.inventory?.unitName } });
    }

    exportToExcel(){
        const unitView = UNIT_VIEWS.find(view => view.id === this.selectedUnitView);
        const title = (this.storeName ? this.storeName + ' ' : '') + 'Inventario de Producto Para Venta'
            + (unitView ? ' (' + unitView.identifier + ')' : '');
        this.excelService.exportTableToExcel(this.tableElementsValues, title);
    }

    get operationReasonInput(){
        return this.productForSaleForm.get('reason');
    }

    get operationActionDateInput(){
        return this.productForSaleForm.get('actionDate');
    }

    receiveData(data: any){
        this.selectedInventoryElement = data;
        this.inventoryUnitBase = this.selectedInventoryElement?.measure?.unitBase;
        this.elements = [];
        this.setInventoryElementElements();
    }

    setInventoryElementElements(){
        this.elements = [];
        // this.elements.push({icon : "scale", name : "Medida", value : rawMaterial.rawMaterialBase?.measure});
        this.elements.push({icon : "format_size", name : "Nombre", value : this.selectedInventoryElement?.productForSale?.finishedProduct?.name});
        this.elements.push({icon : "feed", name : "Descripción", value : this.selectedInventoryElement?.productForSale?.finishedProduct?.description});
        if(this.currentMeasureQuantity){
            this.elements.push({icon : "inbox", name : "Cantidad (" + this.inventoryUnitBase?.name + ")", value : this.currentMeasureQuantity});
        }
        // this.elements.push({icon : "shelves", name : "Disponible (" + this.inventoryElementMeasure?.unitBase?.name + ")", value : Number(this.inventoryElementMeasure?.unitBase?.quantity) * Number(this.selectedInventoryElement?.quantity) });
    }

    closeProductForSaleDialog(){
        this.onResetProductForSalelForm();
    }

    onResetProductForSalelForm(){
        // La fecha de accion vuelve a hoy: reset() la dejaria vacia y el formulario invalido
        this.maxActionDate = todayActionDate();
        this.productForSaleForm.reset({ actionDate: this.maxActionDate });
        this.selectedInventoryElement = undefined;
        this.selectedMeasure = undefined;
        this.currentMeasureQuantity = 0;
        this.formQuantity = 0;
        this.modalSelectedQuantity = 0;
        this.modalUnitBaseTotalQuantity = 0;
        this.elements = [];
    }

    createProductForSaleFormGroup() {
        return new FormGroup({
            quantity: new FormControl('', [Validators.required, Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            reason: new FormControl('', [Validators.required, Validators.maxLength(50)]),
            // Fecha en que ocurrio el movimiento; la de registro la pone la base
            actionDate: new FormControl(todayActionDate(), [Validators.required, actionDateValidator])
        });
    }

}