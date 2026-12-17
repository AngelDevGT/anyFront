import { Component, OnInit } from '@angular/core';
import { first } from 'rxjs/operators';

import { AlertService, DataService } from '@app/services';
import { customerStatusValues } from '@app/services/data/data.service';
import { DEFAULT_SALE_TYPE_COLOR, OPERATOR_CHIP_COLOR, PRODUCER_CHIP_COLOR, SALE_TYPE_COLORS } from '@app/helpers';
import { Customer } from '@app/models/system/customer.model';

// Morado suave, el mismo tono que la capsula de Cheque (SALE_TYPE_COLORS).
const STORE_CHIP_COLOR = { bg_color: '#e2d9f3', color: '#432874' };

@Component({
    templateUrl: 'list-customer.component.html',
    styleUrls: ['list-customer.component.scss']
})
export class ListCustomerComponent implements OnInit {

    customers?: Customer[];
    allCustomers?: Customer[];
    searchTerm?: string;
    pageSize = this.dataService.defaultPageSize;
    tableElementsValues?: any;

    constructor(private dataService: DataService, private alertService: AlertService) {}

    ngOnInit() {
        this.retrieveCustomers();
    }

    retrieveCustomers() {
        this.customers = undefined;
        this.dataService.getAllCustomersWithStores({ status_id: customerStatusValues.activo.status.id })
            .pipe(first())
            .subscribe({
                next: (result: any) => {
                    this.customers = this.dataService.findJsonValue(result, 'json_result') || [];
                    this.allCustomers = this.customers;
                    this.setTableElements(this.customers);
                },
                error: error => {
                    this.customers = [];
                    this.allCustomers = [];
                    this.setTableElements(this.customers);
                    this.alertService.error(this.dataService.getErrorMessageResponse(error, 'Error al cargar los clientes'));
                }
            });
    }

    search(): void {
        if (this.allCustomers) {
            this.customers = this.allCustomers.filter(val => {
                if (this.searchTerm) {
                    const term = this.searchTerm.toLowerCase();
                    return (
                        val.name?.toLowerCase().includes(term) ||
                        val.nit?.toLowerCase().includes(term) ||
                        val.email?.toLowerCase().includes(term) ||
                        val.establishments?.some(e => e.name?.toLowerCase().includes(term))
                    );
                }
                return true;
            });
        }
        this.setTableElements(this.customers);
    }

    setTableElements(elements?: Customer[]) {
        this.tableElementsValues = [];
        elements?.forEach((customer: Customer) => {
            const curr_row = [
                { type: 'text', value: customer.name, header_name: 'Nombre' },
                { type: 'text', value: customer.nit || 'C/F', header_name: 'NIT' },
                // Una pastilla por tienda activa; `value` (nombres unidos) es el que usa el ordenamiento.
                {
                    type: 'chips',
                    values: customer.establishments?.map(e => e.name) ?? [],
                    value: customer.establishments?.map(e => e.name).join(', ') || '',
                    bg_color: STORE_CHIP_COLOR.bg_color,
                    color: STORE_CHIP_COLOR.color,
                    header_name: 'Tienda'
                },
                // Capsula en los dos casos, como la columna Estado. Un cliente sin
                // el atributo tiene is_operator = false, pero los anteriores a la
                // columna pueden venir en null: los dos son "No".
                {
                    type: 'badge',
                    value: customer.isOperator ? 'Si' : 'No',
                    identifier: customer.isOperator ? 'operador' : 'no-operador',
                    bg_color: customer.isOperator ? OPERATOR_CHIP_COLOR.bg_color : DEFAULT_SALE_TYPE_COLOR.bg_color,
                    color: customer.isOperator ? OPERATOR_CHIP_COLOR.color : DEFAULT_SALE_TYPE_COLOR.color,
                    header_name: 'Operador'
                },
                {
                    type: 'badge',
                    value: customer.isProducer ? 'Si' : 'No',
                    identifier: customer.isProducer ? 'productor' : 'no-productor',
                    bg_color: customer.isProducer ? PRODUCER_CHIP_COLOR.bg_color : DEFAULT_SALE_TYPE_COLOR.bg_color,
                    color: customer.isProducer ? PRODUCER_CHIP_COLOR.color : DEFAULT_SALE_TYPE_COLOR.color,
                    header_name: 'Productor'
                },
                // Descuento (EMB-ANY-020): verde si se le pueden aplicar descuentos, gris si no.
                // Solo un false explicito lo apaga.
                {
                    type: 'badge',
                    value: customer.discountEnabled === false ? 'No' : 'Si',
                    identifier: customer.discountEnabled === false ? 'sin-descuento' : 'con-descuento',
                    bg_color: customer.discountEnabled === false ? DEFAULT_SALE_TYPE_COLOR.bg_color : SALE_TYPE_COLORS['Efectivo'].bg_color,
                    color: customer.discountEnabled === false ? DEFAULT_SALE_TYPE_COLOR.color : SALE_TYPE_COLORS['Efectivo'].color,
                    header_name: 'Descuento'
                },
                {
                    type: 'badge',
                    value: customer.status?.identifier,
                    identifier: customer.status?.identifier,
                    bg_color: customer.status?.bg_color,
                    color: customer.status?.color,
                    header_name: 'Estado'
                },
                {
                    type: 'button',
                    header_name: 'Acciones',
                    button: [
                        {
                            type: 'button',
                            routerLink: 'view/' + customer.id,
                            colorClass: 'dt-btn-view',
                            icon: { class: 'material-icons', icon: 'visibility' }
                        },
                        {
                            type: 'button',
                            routerLink: 'edit/' + customer.id,
                            colorClass: 'dt-btn-edit',
                            icon: { class: 'material-icons', icon: 'edit' }
                        }
                    ]
                }
            ];
            this.tableElementsValues.push(curr_row);
        });
    }
}
