import { Component, OnInit, AfterViewInit, ViewChild } from '@angular/core';
import { concatMap, first } from 'rxjs/operators';
import {map, startWith} from 'rxjs/operators';
import {MatTableDataSource} from '@angular/material/table';
import { actionTypeValues } from '@app/services';

import { AccountService, AlertService, CAPABILITIES, DataService, ExcelService} from '@app/services';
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

/** Ingreso de /retrieveInventoryManualEntriesV2. Cantidades en la medida del elemento. */
interface InventoryManualEntry {
    id: number;
    /** ING = ingreso manual, REG = pedido verificado. */
    kind: 'ING' | 'REG';
    quantity: number;
    /** Lo que de este ingreso sigue en inventario. Menor a quantity solo en el mas antiguo. */
    remaining: number;
    measure?: string;
    /** 'YYYY-MM-DD': fecha de accion, o de verificacion / registro donde no hay. Es la del orden. */
    date: string;
    creationDate: string;
    comment?: string;
}

@Component({
    templateUrl: 'list-factory-inventory-rm.component.html',
    styleUrls: ['list-factory-inventory-rm.component.scss']
})
export class ListFactoryInventoryRMComponent implements OnInit {

    submitting = false;
    inventory?: Inventory;
    inventoryElements?: InventoryElement[];
    allInventoryElements?: InventoryElement[];
    selectedInventoryElement?: InventoryElement;
    rawMaterialForm!: FormGroup;
    operationRawMaterialForm!: FormGroup;
    selectedMeasure?: Measure;
    elements: any = [];
    measureOptions?: Measure[];
    inventoryUnitBase?: UnitBase;
    unitMeasureOptions?: Measure[];
    weightMeasureOptions?: Measure[];
    selectedUnitMeasure?: Measure;
    selectedUnitMeasureSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    selectedWeightMeasure?: Measure;
    selectedWeightMeasureSubject: BehaviorSubject<string | undefined> = new BehaviorSubject<string | undefined>(undefined);
    currentMeasureQuantity = 0;
    filteredMeasureOptions?: Measure[];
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
    activityLogName = "Acciones de Materia Prima en Inventario de Bodega";
    materialType = 1;
    pageTitle = "Inventario de Materia Prima";
    inventoryRoute = '/inventory/factory/rawMaterial';
    savingInventoryActions = false;
    bulkModalTitle = "Acciones de inventario de materia prima";
    /** Maximo del campo Fecha de accion: no se registran movimientos a futuro. */
    maxActionDate = todayActionDate();

    /**
     * "Ver ingresos": ultimos ingresos manuales (ING) y pedidos verificados (REG) de cada producto,
     * hasta cubrir la cantidad actual.
     * Se piden al activarlo y se vuelven a pedir con cada recarga del inventario mientras siga activo.
     */
    showManualEntries = false;
    loadingManualEntries = false;
    /** element_fk (id del rawMaterialBase) -> ingresos, del mas reciente al mas antiguo. */
    private manualEntries = new Map<string, InventoryManualEntry[]>();

    constructor(private accountService: AccountService, private dataService: DataService, private alertService: AlertService, private router: Router, private route: ActivatedRoute, private excelService: ExcelService) {}

    ngOnInit() {

        this.selectedUnitMeasureSubject.subscribe(value => {
            this.setMeasure(String(value));
        });

        this.selectedWeightMeasureSubject.subscribe(value => {
            this.setWeightMeasure(String(value));
        });

        this.materialType = this.route.snapshot.data['materialType'] ?? 1;
        if (this.materialType === 2) {
            this.pageTitle = "Inventario de Material de Empaque";
            this.activityLogName = "Acciones de Material de Empaque en Inventario de Bodega";
            this.inventoryRoute = '/inventory/warehouse/packagingMaterial';
            this.bulkModalTitle = "Acciones de inventario de material de empaque";
        }

        this.loadInventory();
        this.rawMaterialForm = this.createMaterialFormGroup();
        this.operationRawMaterialForm = this.createOperationMaterialFormGroup();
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

        const inventoryQuery = this.materialType === 2 ? 'retrievePackagingMaterialInventoryV3' : 'retrieveRawMaterialInventoryV3';
        requestArray.push(this.dataService.getInventoryByType({}, inventoryQuery));
        requestArray.push(this.dataService.getAnyComponent({}, 'getMeasure')); // measureRequest

        forkJoin(requestArray).subscribe({
            next: (result: any) => {
                this.inventory = this.dataService.findJsonValue(result[0], 'json_result') || {};
                this.measureOptions = this.dataService.findJsonValue(result[1], 'json_result') || [];
            },
            error: (e) =>  console.error('Se ha producido un error al realizar una(s) de las peticiones', e),
            complete: () => {
                this.unitMeasureOptions = this.measureOptions?.filter(meas => meas.unitBase?.name === "Unidad");
                this.weightMeasureOptions = this.measureOptions?.filter(meas => meas.unitBase?.name === "Libra");
                if(this.unitMeasureOptions)
                        this.selectedUnitMeasure = this.unitMeasureOptions[1];
                if(this.weightMeasureOptions)
                    this.selectedWeightMeasure = this.weightMeasureOptions[1];
                // console.log('complete')
                if (this.inventory){
                    this.inventoryElements = this.inventory?.inventoryElements;
                    this.allInventoryElements = this.inventoryElements;
                    this.setTableElements(this.inventoryElements);
                    // Las cantidades cambiaron: los ingresos que las cubren tambien
                    if (this.showManualEntries) {
                        this.loadManualEntries();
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
            id: String(element.rawMaterialBase?.id),
            title: element.rawMaterialBase?.name,
            measureId: element.measure?.id,
            unitName: element.measure?.unitBase?.name,
            quantity: Number(element.quantity) || 0
        }));
    }

    /** Agregar o eliminar varios materiales de una sola vez, con un unico comentario. */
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
                ? actionTypeValues.add_rm_manual.actionType.id
                : actionTypeValues.remove_rm_manual.actionType.id,
            actionDate: event.actionDate
        }));

        const successMessage = event.action === 'add'
            ? 'Materiales agregados al inventario correctamente'
            : 'Materiales eliminados del inventario correctamente';

        this.savingInventoryActions = true;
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

    search(value: any): void {
        if (this.allInventoryElements){
            this.inventoryElements = this.allInventoryElements?.filter((val) => {
                if(this.searchTerm){
                    const nameMatch = val.rawMaterialBase?.name?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());
                    const measureMatch = val.measure?.identifier?.toLowerCase().includes(this.searchTerm?.toLocaleLowerCase());

                    return nameMatch || measureMatch;
                }
                return true;
            });
        }
        this.setTableElements(this.inventoryElements);
    }

    /**
     * Los botones de agregar y quitar. La pantalla sirve dos inventarios distintos segun
     * materialType, asi que cada uno tiene su propia capacidad.
     */
    canWriteInventory(){
        return this.accountService.can(this.materialType === 2
            ? CAPABILITIES.inventoryFactoryPackagingMaterialWrite
            : CAPABILITIES.inventoryFactoryRawMaterialWrite);
    }

    /** Boton "Ver ingresos": solo Sistema y Administrador (inventory.registrations.read). */
    canViewRegistrations(){
        return this.accountService.can(CAPABILITIES.inventoryRegistrationsRead);
    }

    // ── Ultimos ingresos manuales ────────────────────────────────────────────

    toggleManualEntries() {
        this.showManualEntries = !this.showManualEntries;
        if (this.showManualEntries) {
            this.loadManualEntries();
        } else {
            this.setTableElements(this.inventoryElements);
        }
    }

    private loadManualEntries() {
        this.loadingManualEntries = true;
        this.dataService.getInventoryManualEntries(this.inventory?.inventoryType, this.inventory?.unitName)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    const rows: { elementId: string, entries: InventoryManualEntry[] | null }[] =
                        this.dataService.findJsonValue(response, 'json_result') || [];
                    this.manualEntries = new Map(rows.map(row => [String(row.elementId), row.entries || []]));
                    this.loadingManualEntries = false;
                    this.setTableElements(this.inventoryElements);
                },
                error: () => {
                    this.loadingManualEntries = false;
                    this.showManualEntries = false;
                    this.alertService.error('Error al cargar los ingresos del inventario');
                }
            });
    }

    /**
     * Una linea por ingreso: tipo (ING manual / REG pedido), fecha y cantidad en la unidad elegida
     * en la barra. Si del ingreso mas antiguo solo queda una parte en inventario, se indica cuanto.
     */
    private manualEntriesDetails(element: InventoryElement): string[] {
        const entries = this.manualEntries.get(String(element.rawMaterialBase?.id)) || [];
        if (!entries.length) {
            return ['Sin ingresos'];
        }
        const measureName = this.dataService.getConvertedMeasureName(this.selectedUnitMeasure, this.selectedWeightMeasure, element.measure);
        const convert = (quantity: number) =>
            this.dataService.getConvertedMeasure(Number(quantity), this.selectedUnitMeasure, this.selectedWeightMeasure, element.measure);
        return entries.map(entry => {
            const date = formatActionDate(entry.date) ?? '';
            let line = `${entry.kind} · ${date} · ${convert(entry.quantity)} ${measureName}`;
            if (Number(entry.remaining) < Number(entry.quantity)) {
                line += ` · quedan ${convert(entry.remaining)}`;
            }
            return line;
        });
    }

    setTableElements(elements?: InventoryElement[]){
        this.tableElementsValues = [];
        elements?.forEach((element: InventoryElement) => {
            let curr_row: any = [
                    {
                        type: "text", value: element.rawMaterialBase?.name, header_name: "Producto", style: "width: 25%", id: element.rawMaterialBase?.id,
                        details: this.showManualEntries && !this.loadingManualEntries ? this.manualEntriesDetails(element) : undefined
                    },
                    { type: "text", value: this.dataService.getConvertedMeasureName(this.selectedUnitMeasure, this.selectedWeightMeasure, element.measure), header_name: "Medida", style: "width: 20%" },
                    { type: "text", value: this.dataService.getConvertedMeasure(Number(element.quantity), this.selectedUnitMeasure, this.selectedWeightMeasure, element.measure), header_name: "Cantidad", style: "width: 20%" },
                    // { type: "text", value: this.dataService.getFormatedPrice(Number(element.rawMaterialByProvider?.price)), header_name: "Precio" },
                    // { type: "text", value: element.paymentStatus.identifier, header_name: "Estado de pago" },
                    // { type: "text", value: this.dataService.getFormatedPrice(Number(element.pendingAmount)), header_name: "Monto pendiente" },
            ];
            if(this.canWriteInventory()){
                curr_row.push({
                    type: "modal_button",
                    style: "white-space: nowrap",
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
        return this.rawMaterialForm.controls;
    }

    get or() {
        return this.operationRawMaterialForm.controls;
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
            this.elements.push({icon : "inbox", name : "Cantidad (" + this.inventoryUnitBase?.name + ")", value : this.currentMeasureQuantity});
        }
        this.calculateModalQuantity('rest');
    }

    setQuantityValue(event: Event){
        if (event.target instanceof HTMLInputElement) {
            this.formQuantity = Number(event.target.value) || 0;
        }
        this.calculateModalQuantity();
    }

    get quantityInput(){
        return this.rawMaterialForm.get('quantity');
    }

    get measureSelect(){
        return this.rawMaterialForm.get('measure');
    }

    get operationQuantityInput(){
        return this.operationRawMaterialForm.get('quantity');
    }

    get operationReasonInput(){
        return this.operationRawMaterialForm.get('reason');
    }

    get operationActionDateInput(){
        return this.operationRawMaterialForm.get('actionDate');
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

    calculateModalQuantity(actionType?: string) {
        this.setInventoryElementElements();
        let totalQuantity = Number(this.formQuantity)*Number(this.currentMeasureQuantity) || 0;
        this.modalUnitBaseTotalQuantity = Number(this.inventoryUnitBase?.quantity) * Number(this.selectedInventoryElement?.quantity);
        if(actionType === 'rest'){
            if(totalQuantity > this.modalUnitBaseTotalQuantity){
                this.quantityInput?.setValue('0');
                this.operationQuantityInput?.setValue('0');
                this.formQuantity = 0;
                totalQuantity = 0;
            }
            this.modalFinalQuantity = this.modalUnitBaseTotalQuantity - totalQuantity;

        } else if(actionType === 'sum'){
            this.modalFinalQuantity = this.modalUnitBaseTotalQuantity + totalQuantity;
        }
        this.modalSelectedQuantity = totalQuantity;
    }

    onMoveMaterialForm(){
        this.tableElementsValues.forEach((curr_row: any) => {
            if(curr_row[0].id === this.selectedInventoryElement?.rawMaterialBase?.id){
                let buttons = curr_row[3].button;
                buttons[0].submitting = true;
                buttons.forEach((btn: any) => {
                    btn.disabled = true;
                });
            }
        });
        let newMoveStoreToFactory: MovementWarehouseToFactory = {
            rawMaterialByProviderID: this.selectedInventoryElement?.rawMaterialBase?.id,
            factoryInventoryID: "64d7240f838808573bd7e9ee",
            quantity: String(this.formQuantity),
            measure: this.selectedMeasure
        }
        this.dataService.moveStoreToFactory(newMoveStoreToFactory)
        .pipe(first())
            .subscribe({
                next: () => {
                    this.alertService.success('Movimiento de inventario realizado correctamente', { keepAfterRouteChange: true });
                    this.router.navigateByUrl(this.inventoryRoute);
                },
                error: error => {
                    this.alertService.error('Error en movimiento de inventario, contacte con Administracion');
            }});
    }

    onDeleteMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.remove_rm_manual.actionType.id);
    }

    onAddRemoveInventoryElement(actionTypeId: number){
        let inventoryType = this.inventory?.inventoryType;
        let unitName = this.inventory?.unitName;
        let elementId = this.selectedInventoryElement?.rawMaterialBase?.id;
        let selectedMeasureId = this.selectedMeasure?.id;
        let elementQuantity = String(this.modalSelectedQuantity);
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


    onAddMaterialForm(){
        this.onAddRemoveInventoryElement(actionTypeValues.add_rm_manual.actionType.id);
    }

    setMeasure(measureId: string){
        if(measureId){
            this.selectedUnitMeasure = this.measureOptions?.find(meas => String(meas.id) === measureId);
            this.setTableElements(this.inventoryElements);
        }
    }

    setWeightMeasure(measureId: string){
        if(measureId){
            this.selectedWeightMeasure = this.measureOptions?.find(meas => String(meas.id) === measureId);
            this.setTableElements(this.inventoryElements);
        }
    }

    goToActionsHistory(){
        this.router.navigate(['/activityLog/view'], { queryParams: { type: this.inventory?.inventoryType, unit: this.inventory?.unitName, materialType: this.materialType } });
    }

    exportToExcel(){
        this.excelService.exportTableToExcel(this.tableElementsValues, this.pageTitle);
    }

    receiveData(data: any){
        this.selectedInventoryElement = data;
        this.inventoryUnitBase = this.selectedInventoryElement?.measure?.unitBase;
        this.elements = [];
        this.setInventoryElementElements();
        this.filteredMeasureOptions = this.measureOptions?.filter(item => this.selectedInventoryElement?.rawMaterialByProvider?.rawMaterialBase?.measure?.identifier?.includes(item.unitBase?.name!));
        this.measureSelect?.setValue('');
    }

    setInventoryElementElements(){
        this.elements = [];
        // this.elements.push({icon : "scale", name : "Medida", value : rawMaterial.rawMaterialBase?.measure});
        this.elements.push({icon : "format_size", name : "Nombre", value : this.selectedInventoryElement?.rawMaterialBase?.name});
        this.elements.push({icon : "feed", name : "Descripción", value : this.selectedInventoryElement?.rawMaterialBase?.description});
        if(this.currentMeasureQuantity){
            this.elements.push({icon : "inbox", name : "Cantidad (" + this.inventoryUnitBase?.name + ")", value : this.currentMeasureQuantity});
        }
        // this.elements.push({icon : "shelves", name : "Disponible (" + this.inventoryElementMeasure?.unitBase?.name + ")", value : Number(this.inventoryElementMeasure?.unitBase?.quantity) * Number(this.selectedInventoryElement?.quantity) });
    }

    closeRawMaterialDialog(){
        this.onResetMaterialForm();
    }

    closeOperationRawMaterialDialog(){
        this.onResetOperationMaterialForm();
    }

    onResetMaterialForm(){
        this.rawMaterialForm.reset();
        this.selectedInventoryElement = undefined;
        this.selectedMeasure = undefined;
        this.currentMeasureQuantity = 0;
        this.formQuantity = 0;
        this.modalSelectedQuantity = 0;
        this.modalUnitBaseTotalQuantity = 0;
        this.elements = [];
    }

    onResetOperationMaterialForm(){
        // La fecha de accion vuelve a hoy: reset() la dejaria vacia y el formulario invalido
        this.maxActionDate = todayActionDate();
        this.operationRawMaterialForm.reset({ actionDate: this.maxActionDate });
        this.selectedInventoryElement = undefined;
        this.selectedMeasure = undefined;
        this.currentMeasureQuantity = 0;
        this.formQuantity = 0;
        this.modalSelectedQuantity = 0;
        this.modalUnitBaseTotalQuantity = 0;
        this.elements = [];
    }

    createMaterialFormGroup() {
        return new FormGroup({
            quantity: new FormControl('', [Validators.required, Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            measure: new FormControl('', [Validators.required])
        });
    }

    createOperationMaterialFormGroup() {
        return new FormGroup({
            quantity: new FormControl('', [Validators.required, Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            reason: new FormControl('', [Validators.required, Validators.maxLength(50)]),
            // Fecha en que ocurrio el movimiento; la de registro la pone la base
            actionDate: new FormControl(todayActionDate(), [Validators.required, actionDateValidator])
        });
    }

}