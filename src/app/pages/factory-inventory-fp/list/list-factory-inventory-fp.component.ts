import { Component, OnInit, AfterViewInit, ViewChild } from '@angular/core';
import { concatMap, first } from 'rxjs/operators';
import {map, startWith} from 'rxjs/operators';
import { actionTypeValues } from '@app/services';
import {MatTableDataSource} from '@angular/material/table';

import { AccountService, AlertService, CAPABILITIES, DataService, ExcelService, UNIT_VIEWS } from '@app/services';
import { FormControl, FormGroup, Validators } from '@angular/forms';
import { Establishment } from '@app/models/establishment.model';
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

/** Movimiento de /retrieveInventoryProductRegistrationsV2. Cantidades en la medida del elemento. */
interface InventoryProductRegistration {
    id: number;
    /** REG = Registrar, AGR = Agregar, DEV = devolucion. */
    kind: 'REG' | 'AGR' | 'DEV';
    quantity: number;
    /** Lo que de este registro sigue en inventario. Menor a quantity solo en el mas antiguo. */
    remaining: number;
    measure?: string;
    /** 'YYYY-MM-DD': fecha de accion, o de registro donde no hay. Es la del orden. */
    date: string;
    creationDate: string;
    comment?: string;
    /** Nombre del productor. null en los registros que no tienen. */
    producer?: string | null;
    /**
     * Solo en DEV: tienda que devolvio (18) o tienda del pedido devuelto estando En camino (15).
     * null si no se pudo determinar (EMB-ANY-008).
     */
    store?: string | null;
    /** 5 = Registrar, 6 = Agregar, 15 = devolucion de pedido En camino, 18 = devolucion desde tienda. */
    actionTypeId?: number;
}

@Component({
    templateUrl: 'list-factory-inventory-fp.component.html',
    styleUrls: ['list-factory-inventory-fp.component.scss']
})
export class ListFactoryInventoryFPComponent implements OnInit {

    submitting = false;
    inventory?: Inventory;
    inventoryElements?: InventoryElement[];
    allInventoryElements?: InventoryElement[];
    selectedInventoryElement?: InventoryElement;
    finishedProductForm!: FormGroup;
    selectedMeasure?: Measure;
    measureOptions?: Measure[];
    generalMeasureOptions?: Measure[];
    weightMeasureOptions?: Measure[];
    selectedMeasureTable?: Measure;
    /** Id de UNIT_VIEWS elegido en el selector de Unidad; undefined cuando es una medida normal. */
    selectedUnitView?: string;
    selectedMeasureTableSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    selectedWeightMeasure?: Measure;
    selectedWeightMeasureSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    elements: any = [];
    filteredMeasureOptions?: Measure[];
    inventoryUnitBase?: UnitBase;
    currentMeasureQuantity = 0;
    selectedQuantity = 0;
    formQuantity = 0;
    modalFinalQuantity = 0;
    modalSelectedQuantity = 0;
    modalUnitBaseTotalQuantity = 0;
    searchTerm?: string;
    entries = this.dataService.tableEntries;
    pageSize = this.dataService.defaultPageSize;
    page = 1;
    tableElementsValues?: any;
    activityLogName = "Acciones de Producto en Inventario de Bodega";
    productType = 1;
    inventoryRoute = '/inventory/factory/finishedProduct';
    pageTitle = 'Inventario de Productos';
    addModalTitle = 'AGREGAR producto terminado a inventario de FABRICA';
    removeModalTitle = 'ELIMINAR producto terminado de inventario de FABRICA';
    bulkModalTitle = 'Acciones de inventario de productos';
    savingInventoryActions = false;
    /** Maximo del campo Fecha de accion: no se registran movimientos a futuro. */
    maxActionDate = todayActionDate();

    /**
     * "Ver registros": ultimos registros de cada producto, hasta cubrir la cantidad actual. Se
     * piden al activarlo y se vuelven a pedir con cada recarga del inventario mientras siga activo.
     */
    showRegistrations = false;
    loadingRegistrations = false;
    /** element_fk (id del finishedProduct) -> registros, del mas reciente al mas antiguo. */
    private registrations = new Map<string, InventoryProductRegistration[]>();

    constructor(private accountService: AccountService, private dataService: DataService, private alertService: AlertService, private router: Router, private route: ActivatedRoute, private excelService: ExcelService) {}

    ngOnInit() {

        this.productType = this.route.snapshot.data['productType'] ?? 1;
        this.inventoryRoute = this.productType === 2 ? '/inventory/factory/abarrote' : '/inventory/factory/finishedProduct';
        this.activityLogName = this.productType === 2 ? "Acciones de Abarrote en Inventario de Bodega" : "Acciones de Producto en Inventario de Bodega";
        this.pageTitle = this.productType === 2 ? 'Inventario de Abarrotes' : 'Inventario de Productos';
        this.addModalTitle = this.productType === 2 ? 'AGREGAR abarrote a inventario de BODEGA' : 'AGREGAR producto terminado a inventario de FABRICA';
        this.removeModalTitle = this.productType === 2 ? 'ELIMINAR abarrote de inventario de BODEGA' : 'ELIMINAR producto terminado de inventario de FABRICA';
        this.bulkModalTitle = this.productType === 2 ? 'Acciones de inventario de abarrotes' : 'Acciones de inventario de productos';

        this.selectedMeasureTableSubject.subscribe(value => {
            this.setMeasure(String(value));
        });

        this.selectedWeightMeasureSubject.subscribe(value => {
            this.setWeightMeasure(String(value));
        });

        this.loadInventory();
        this.finishedProductForm = this.createFinishedProductFormGroup();
    }

    /**
     * La tabla usa `inventoryElements` sin definir como senal de carga; el boton de acciones
     * masivas cuelga de lo mismo para no quedar visible sobre cantidades viejas mientras se
     * repite la consulta despues de un movimiento.
     */
    get inventoryLoaded(): boolean {
        return !!this.inventoryElements;
    }

    private loadInventory() {
        this.inventory = undefined;
        this.inventoryElements = undefined;
        // Se limpia tambien lo que alimenta al dialogo masivo y a Exportar: si sobrevive a la
        // recarga, esas acciones trabajan sobre las cantidades anteriores.
        this.allInventoryElements = undefined;
        this.tableElementsValues = [];
        this.searchTerm = undefined;
        let requestArray = [];

        // V4 trae ademas las unidades por cajilla de cada producto terminado.
        requestArray.push(this.dataService.getInventoryByType({}, 'retrieveFinishedProductInventoryV4'));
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
                if (this.inventory){
                    this.inventoryElements = this.inventory?.inventoryElements?.filter(
                        el => (el.finishedProduct?.finishedProductTypeId ?? 1) === this.productType
                    );
                    this.allInventoryElements = this.inventoryElements;
                    this.setTableElements(this.inventoryElements);
                    // Las cantidades cambiaron: los registros que las cubren tambien
                    if (this.showRegistrations) {
                        this.loadRegistrations();
                    }
                } else {
                    this.inventoryElements = [];
                    this.allInventoryElements = [];
                    this.tableElementsValues = [];
                }
            }
        });
    }

    /**
     * Filas del dialogo de acciones masivas. La cantidad de `inventory_element` esta en la unidad
     * de su propia medida, asi que se manda tal cual junto con esa medida: lo escrito en la
     * casilla es directamente comparable con lo que hay en inventario.
     */
    get inventoryActionItems(): InventoryActionItem[] {
        return (this.allInventoryElements ?? []).map(element => ({
            id: String(element.finishedProduct?.id),
            title: element.finishedProduct?.name,
            measureId: element.measure?.id,
            unitName: element.measure?.unitBase?.name,
            quantity: Number(element.quantity) || 0
        }));
    }

    /** Agregar o eliminar varios productos de una sola vez, con un unico comentario. */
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
            actionTypeId: event.action === 'add'
                ? actionTypeValues.add_fp_manual.actionType.id
                : actionTypeValues.remove_fp_manual.actionType.id,
            actionDate: event.actionDate
        }));

        const successMessage = event.action === 'add'
            ? 'Productos agregados al inventario correctamente'
            : 'Productos eliminados del inventario correctamente';

        this.savingInventoryActions = true;
        // V2: guarda la fecha de accion
        this.dataService.multiAddRemoveInventoryElementV2(movements).pipe(first()).subscribe({
            next: () => {
                this.savingInventoryActions = false;
                this.alertService.success(successMessage);
                this.loadInventory();
            },
            error: error => {
                this.savingInventoryActions = false;
                let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error en movimiento de inventario, contacte con Administracion');
                this.alertService.error(errorMessage);
            }
        });
    }

    /**
     * Los botones de agregar y quitar. La pantalla sirve dos inventarios distintos segun
     * productType, asi que cada uno tiene su propia capacidad.
     */
    canWriteInventory(){
        return this.accountService.can(this.productType === 2
            ? CAPABILITIES.inventoryFactoryAbarroteWrite
            : CAPABILITIES.inventoryFactoryFinishedProductWrite);
    }

    /** Boton "Ver registros": solo Sistema y Administrador (inventory.registrations.read). */
    canViewRegistrations(){
        return this.accountService.can(CAPABILITIES.inventoryRegistrationsRead);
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
            // En las vistas, Medida y Cantidad se muestran por unidad (factor 1).
            this.selectedMeasureTable = unitView
                ? this.dataService.getUnitViewMeasure(this.measureOptions)
                : this.measureOptions?.find(meas => String(meas.id) === measureId);
            this.setTableElements(this.inventoryElements);
        }
    }

    search(value: any): void {
        if (this.allInventoryElements){
            this.inventoryElements = this.allInventoryElements?.filter((val) => {
                if(this.searchTerm){
                    const nameMatch = val.finishedProduct?.name?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                    const measureMatch = val.finishedProduct?.measure?.identifier?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());

                    return nameMatch || measureMatch;
                }
                return true;
            });
        }
        this.setTableElements(this.inventoryElements);
    }

    // ── Ultimos registros ────────────────────────────────────────────────────

    toggleRegistrations() {
        this.showRegistrations = !this.showRegistrations;
        if (this.showRegistrations) {
            this.loadRegistrations();
        } else {
            this.setTableElements(this.inventoryElements);
        }
    }

    private loadRegistrations() {
        this.loadingRegistrations = true;
        this.dataService.getInventoryProductRegistrations(this.inventory?.inventoryType, this.inventory?.unitName)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    const rows: { elementId: string, entries: InventoryProductRegistration[] | null }[] =
                        this.dataService.findJsonValue(response, 'json_result') || [];
                    this.registrations = new Map(rows.map(row => [String(row.elementId), row.entries || []]));
                    this.loadingRegistrations = false;
                    this.setTableElements(this.inventoryElements);
                },
                error: () => {
                    this.loadingRegistrations = false;
                    this.showRegistrations = false;
                    this.alertService.error('Error al cargar los registros del inventario');
                }
            });
    }

    /**
     * Una linea por movimiento: tipo (REG / AGR / DEV), fecha de accion, cantidad en la unidad
     * elegida en la barra y productor si tiene. Si del mas antiguo solo queda una parte, se indica
     * cuanto.
     */
    private registrationDetails(element: InventoryElement, tableMeasure?: Measure): string[] {
        const registrations = this.registrations.get(String(element.finishedProduct?.id)) || [];
        if (!registrations.length) {
            return ['Sin registros'];
        }
        const measureName = this.dataService.getConvertedMeasureName(tableMeasure, this.selectedWeightMeasure, element.measure);
        const convert = (quantity: number) =>
            this.dataService.getConvertedMeasure(Number(quantity), tableMeasure, this.selectedWeightMeasure, element.measure);
        return registrations.map(registration => {
            const date = formatActionDate(registration.date) ?? '';
            let line = `${registration.kind} · ${date} · ${convert(registration.quantity)} ${measureName}`;
            // REG: quien produjo (008)
            if (registration.producer) {
                line += ` · ${registration.producer}`;
            }
            // DEV: de donde vuelve (008). Un pedido devuelto estando En camino sale de tránsito.
            if (registration.kind === 'DEV') {
                if (registration.actionTypeId === 15) {
                    line += ` · En tránsito${registration.store ? ' (' + registration.store + ')' : ''}`;
                } else if (registration.store) {
                    line += ` · ${registration.store}`;
                }
            }
            if (Number(registration.remaining) < Number(registration.quantity)) {
                line += ` · quedan ${convert(registration.remaining)}`;
            }
            return line;
        });
    }

    setTableElements(elements?: InventoryElement[]){
        this.tableElementsValues = [];
        elements?.forEach((element: InventoryElement) => {
            const unitsPerBox = element.finishedProduct?.unitsPerBox;
            // "Cajilla" usa la cajilla de cada producto en Cantidad.
            const tableMeasure = this.dataService.getMeasureForUnitsPerBox(this.selectedMeasureTable, unitsPerBox);
            let curr_row: any = [
                    {
                        type: "text", value: element.finishedProduct?.name, header_name: "Producto", style: "width: 30%", id: element.finishedProduct?.id,
                        details: this.showRegistrations && !this.loadingRegistrations ? this.registrationDetails(element, tableMeasure) : undefined
                    },
                    { type: "text", value: this.dataService.getConvertedMeasureName(tableMeasure, this.selectedWeightMeasure, element.measure), header_name: "Medida", style: "width: 20%" },
                    { type: "text", value: this.dataService.getConvertedMeasure(Number(element.quantity), tableMeasure, this.selectedWeightMeasure, element.measure), header_name: "Cantidad", style: "width: 20%" },
                    // { type: "text", value: this.dataService.getFormatedPrice(Number(element.rawMaterialByProvider?.price)), header_name: "Precio" },
                    // { type: "text", value: element.status?.identifier, header_name: "Estado", style: "width: 15%" },
                    // { type: "text", value: element.paymentStatus.identifier, header_name: "Estado de pago" },
                    // { type: "text", value: this.dataService.getFormatedPrice(Number(element.pendingAmount)), header_name: "Monto pendiente" },
                    ...this.dataService.getUnitViewCells(this.selectedUnitView, element, unitsPerBox)
                  ];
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
                            }
                        ]
                    });
                  }
            this.tableElementsValues.push(curr_row);
        });
    }

    get r() {
        return this.finishedProductForm.controls;
    }

    restQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        // this.selectedMeasure = this.selectedInventoryElement?.measure;
        // this.currentMeasureQuantity = Number(this.selectedMeasure?.unitBase?.quantity);
        this.calculateModalQuantity('rest');
    }

    sumQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        // this.selectedMeasure = this.selectedInventoryElement?.measure;
        // this.currentMeasureQuantity = Number(this.selectedMeasure?.unitBase?.quantity);
        this.calculateModalQuantity('sum');
    }

    get quantityInput(){
        return this.finishedProductForm.get('quantity');
    }

    get operationReasonInput(){
        return this.finishedProductForm.get('reason');
    }

    get measureSelect(){
        return this.finishedProductForm.get('measure');
    }

    get operationActionDateInput(){
        return this.finishedProductForm.get('actionDate');
    }

    calculateModalQuantity(actionType?: string) {
        this.setInventoryElementElements();
        let totalQuantity = +(Number(this.formQuantity)*Number(this.currentMeasureQuantity) || 0).toFixed(2);
        this.modalUnitBaseTotalQuantity = +(Number(this.inventoryUnitBase?.quantity) * Number(this.selectedInventoryElement?.quantity)).toFixed(2);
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
        this.modalFinalQuantity = +this.modalFinalQuantity.toFixed(2);
        this.modalSelectedQuantity = totalQuantity;
    }

    onAddMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.add_fp_manual.actionType.id);
    }

    onDeleteMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.remove_fp_manual.actionType.id);
    }

    onAddRemoveInventoryElement(actionTypeId: number){
        let inventoryType = this.inventory?.inventoryType;
        let unitName = this.inventory?.unitName;
        let elementId = this.selectedInventoryElement?.finishedProduct?.id;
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

        // V2: guarda la fecha de accion
        this.dataService.addRemoveInventoryElementV2(addToInventory)
        .pipe(first())
        .subscribe({
            next: () => {
                this.router.navigateByUrl('/').then(() => {
                    this.alertService.success('Movimiento de inventario realizado correctamente', { keepAfterRouteChange: true });
                    this.router.navigate([this.inventoryRoute]);
                });
            },
            error: error => {
                let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error en movimiento de inventario, contacte con Administracion');
                this.alertService.error(errorMessage);
            }
        });
    }

    receiveData(data: any){
        this.selectedInventoryElement = data;
        this.inventoryUnitBase = this.selectedInventoryElement?.measure?.unitBase;
        this.elements = [];
        this.setInventoryElementElements();
        this.filteredMeasureOptions = this.measureOptions?.filter(item => this.selectedInventoryElement?.finishedProduct?.measure?.identifier?.includes(item.unitBase?.name!));
        this.measureSelect?.setValue('');
    }

    selectMeasure(measureId?: string){
        return this.measureOptions?.find(measure => String(measure.id) === measureId);
    }

    changeMeasure(measureId: any){
        if(measureId){
            if(this.selectedMeasure){
                this.elements.pop();
            }
            this.selectedMeasure = this.selectMeasure(measureId);
            this.currentMeasureQuantity = Number(this.selectedMeasure?.unitBase?.quantity);
        }
        this.calculateModalQuantity('rest');
    }

    goToActionsHistory(){
        this.router.navigate(['/activityLog/view'], { queryParams: { type: this.inventory?.inventoryType, unit: this.inventory?.unitName, productType: this.productType } });
    }

    exportToExcel(){
        const unitView = UNIT_VIEWS.find(view => view.id === this.selectedUnitView);
        this.excelService.exportTableToExcel(this.tableElementsValues, this.pageTitle + (unitView ? ' (' + unitView.identifier + ')' : ''));
    }

    setInventoryElementElements(){
        this.elements = [];
        // this.elements.push({icon : "scale", name : "Medida", value : rawMaterial.rawMaterialBase?.measure});
        this.elements.push({icon : "format_size", name : "Nombre", value : this.selectedInventoryElement?.finishedProduct?.name});
        this.elements.push({icon : "feed", name : "Descripción", value : this.selectedInventoryElement?.finishedProduct?.description});
        if(this.currentMeasureQuantity){
            this.elements.push({icon : "inbox", name : "Cantidad (" + this.inventoryUnitBase?.name + ")", value : this.currentMeasureQuantity});
        }
        // this.elements.push({icon : "shelves", name : "Disponible (" + this.inventoryElementMeasure?.unitBase?.name + ")", value : Number(this.inventoryElementMeasure?.unitBase?.quantity) * Number(this.selectedInventoryElement?.quantity) });
    }

    closeFinishedProductlDialog(){
        this.onResetFinishedProductForm();
    }

    onResetFinishedProductForm(){
        // La fecha de accion vuelve a hoy: reset() la dejaria vacia y el formulario invalido
        this.maxActionDate = todayActionDate();
        this.finishedProductForm.reset({ actionDate: this.maxActionDate });
        this.selectedInventoryElement = undefined;
        this.selectedMeasure = undefined;
        this.currentMeasureQuantity = 0;
        this.formQuantity = 0;
        this.modalSelectedQuantity = 0;
        this.modalUnitBaseTotalQuantity = 0;
        this.elements = [];
    }

    createFinishedProductFormGroup() {
        return new FormGroup({
            quantity: new FormControl('', [Validators.required, Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            reason: new FormControl('', [Validators.required, Validators.maxLength(50)]),
            measure: new FormControl('', [Validators.required]),
            // Fecha en que ocurrio el movimiento; la de registro la pone la base
            actionDate: new FormControl(todayActionDate(), [Validators.required, actionDateValidator])
        });
    }

}