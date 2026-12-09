import { Component, OnInit } from '@angular/core';
import { DatePipe } from '@angular/common';
import { forkJoin } from 'rxjs';
import { first } from 'rxjs/operators';
import { ActivatedRoute, Router } from '@angular/router';

import { AlertService, DataService, DateRangeState, DateRangeStateService } from '@app/services';
import { SALE_TYPE_COLORS, DEFAULT_SALE_TYPE_COLOR, parseUtcTimestamp } from '@app/helpers';
import { EstablishmentCustomer } from '@app/models/system/establishment-customer.model';
import { Establishment } from '@app/models/establishment.model';
import { CustomerSaleHistory, CustomerSaleHistoryPayment } from '@app/models/store/customer-sale-history.model';

/** Estado de shop_sale con el que la venta sigue vigente; el resto es cancelada o eliminada. */
const ACTIVE_SALE_STATUS_ID = 52;

/** Nombre del payment_type de crédito, tal como está en la tabla. */
const CREDIT_PAYMENT_TYPE = 'Crédito';

/** Días hacia atrás del rango por defecto: hoy y los 29 anteriores = 30 días. */
const DEFAULT_RANGE_DAYS = 29;

/**
 * Historial de ventas de un cliente en una tienda: Tienda > Listado de tiendas >
 * Clientes > Historial de ventas.
 *
 * /store/customers/payments?store=<tienda>&customer=<cliente>
 *
 * La ruta conserva el nombre "payments" de cuando la pantalla listaba solo
 * abonos: cambiarla obligaría a actualizar los role.paths de producción y no
 * aporta nada. Hoy la unidad de la tabla es LA VENTA, no el abono, e incluye
 * las ventas en efectivo, cheque y depósito. El detalle abono por abono está
 * en "Ver venta" (el número de venta es un enlace a ella).
 *
 * EMB-ANY-021:
 *   - Período: calendario como el de ventas, 30 días por defecto. El rango se guarda por ruta
 *     (DateRangeStateService), que no incluye al cliente: es el mismo para todos los clientes
 *     durante la sesión.
 *   - Totales (vendido, abonado, número de ventas) del PERÍODO; el saldo pendiente es GLOBAL porque
 *     sale de otra consulta.
 *   - "Mostrar pagos": bajo cada venta, una línea por cada pago que no es en efectivo.
 *
 * La tienda y el cliente viajan como query params, no por estado del router,
 * para que la vista se pueda recargar y compartir por URL.
 */
@Component({
    templateUrl: 'list-customer-payments.component.html',
    styleUrls: ['list-customer-payments.component.scss'],
    providers: [DatePipe]
})
export class ListCustomerPaymentsComponent implements OnInit {

    establishmentId!: string;
    customerId!: string;
    establishment?: Establishment;
    customer?: EstablishmentCustomer;
    sales?: CustomerSaleHistory[];
    allSales?: CustomerSaleHistory[];
    searchTerm?: string;
    pageSize = this.dataService.defaultPageSize;
    tableElementsValues?: any;

    // ── Período ────────────────────────────────────────────────
    readonly defaultRangeDays = DEFAULT_RANGE_DAYS;
    maxDate = new Date();
    appliedStartDate?: Date;
    appliedEndDate?: Date;
    private dateRange!: DateRangeState;

    /** Apagado por defecto: muestra bajo cada venta sus pagos que no son en efectivo. */
    showPayments = false;

    constructor(
        private dataService: DataService,
        private alertService: AlertService,
        private route: ActivatedRoute,
        private router: Router,
        private datePipe: DatePipe,
        private dateRangeState: DateRangeStateService
    ) {}

    ngOnInit() {
        this.establishmentId = this.route.snapshot.queryParams['store'];
        this.customerId = this.route.snapshot.queryParams['customer'];

        // Sin tienda o sin cliente no hay historial que pedir, y tampoco se sabe
        // a qué pantalla de saldos volver: se regresa al listado de tiendas.
        if (!this.establishmentId || !this.customerId) {
            this.alertService.error('No se recibió la tienda o el cliente del historial de ventas');
            this.router.navigateByUrl('/store');
            return;
        }

        // Rango guardado en la pestaña (el mismo para todos los clientes) o, si no hay, 30 días
        this.dateRange = this.dateRangeState.createRange(DEFAULT_RANGE_DAYS);
        this.appliedStartDate = this.dateRange.start;
        this.appliedEndDate = this.dateRange.end;

        forkJoin([
            this.dataService.getEstablishmentById(this.establishmentId),
            // El saldo pendiente sale de la misma consulta que alimenta "Saldos de
            // clientes", para que ambas pantallas nunca muestren cifras distintas.
            this.dataService.getEstablishmentCustomers(this.establishmentId),
            this.dataService.getCustomerSalesHistory(this.establishmentId, this.customerId, ...this.periodParams())
        ]).subscribe({
            next: (result: any) => {
                this.establishment = this.dataService.findJsonValue(result[0], 'json_result') || {};
                const customers: EstablishmentCustomer[] = this.dataService.findJsonValue(result[1], 'json_result') || [];
                this.customer = customers.find(customer => customer.id === this.customerId);
                this.allSales = this.dataService.findJsonValue(result[2], 'json_result') || [];
            },
            error: error => {
                this.allSales = [];
                this.sales = [];
                this.setTableElements([]);
                this.alertService.error(this.dataService.getErrorMessageResponse(error, 'Error al cargar el historial de ventas del cliente'));
            },
            complete: () => this.search()
        });
    }

    goBack() {
        this.router.navigateByUrl('/store/customers/' + this.establishmentId);
    }

    // ── Período ────────────────────────────────────────────────

    /** [desde, hasta] como 'yyyy-MM-dd HH:mm:ss' en UTC, del primer instante del primer día al último del último. */
    private periodParams(): [string | undefined, string | undefined] {
        if (!this.appliedStartDate || !this.appliedEndDate) return [undefined, undefined];
        const start = new Date(this.appliedStartDate);
        start.setHours(0, 0, 0, 0);
        const end = new Date(this.appliedEndDate);
        end.setHours(23, 59, 59, 999);
        return [
            this.datePipe.transform(start, 'yyyy-MM-dd HH:mm:ss', 'UTC') ?? undefined,
            this.datePipe.transform(end, 'yyyy-MM-dd HH:mm:ss', 'UTC') ?? undefined
        ];
    }

    /** El usuario aplicó otro rango: se vuelven a pedir solo las ventas (el saldo es global). */
    onRangeApply(range: { start: Date, end: Date }) {
        this.appliedStartDate = range.start;
        this.appliedEndDate = range.end;
        this.dateRange.apply(range.start, range.end);
        this.loadSales();
    }

    private loadSales() {
        this.allSales = undefined;
        this.sales = undefined;
        this.dataService.getCustomerSalesHistory(this.establishmentId, this.customerId, ...this.periodParams())
            .pipe(first())
            .subscribe({
                next: (result: any) => {
                    this.allSales = this.dataService.findJsonValue(result, 'json_result') || [];
                    this.search();
                },
                error: error => {
                    this.allSales = [];
                    this.sales = [];
                    this.setTableElements([]);
                    this.alertService.error(this.dataService.getErrorMessageResponse(error, 'Error al cargar el historial de ventas del cliente'));
                }
            });
    }

    togglePayments() {
        this.showPayments = !this.showPayments;
        this.setTableElements(this.sales ?? []);
    }

    formatPrice(value?: number | string): string {
        return this.dataService.getFormatedPriceWithSeparators(Number(value ?? 0));
    }

    /** Las fechas de json_agg a veces llegan entrecomilladas; se limpian antes de convertir. */
    formatDateTime(value?: string): string {
        return value ? this.dataService.getLocalDateTimeFromUTCTime(value.replaceAll('"', '')) : '--';
    }

    /** Solo el día, 'DD/MM/YYYY' en hora de Guatemala (para las líneas de pagos). */
    private formatDay(value?: string): string {
        const date = parseUtcTimestamp(value);
        if (!date) return '--';
        return new Intl.DateTimeFormat('es-GT', {
            timeZone: 'America/Guatemala', day: '2-digit', month: '2-digit', year: 'numeric'
        }).format(date);
    }

    /** Saldo del cliente en esta tienda: pedido + envío de TODAS sus ventas activas (no del período). */
    get pendingBalance(): number {
        return Number(this.customer?.pendingBalance ?? 0);
    }

    get hasPendingBalance(): boolean {
        return this.pendingBalance > 0;
    }

    /** Solo las ventas vigentes: una venta cancelada se sigue listando pero no se vendió. */
    private get activeSales(): CustomerSaleHistory[] {
        return (this.allSales ?? []).filter(sale => sale.status?.id === ACTIVE_SALE_STATUS_ID);
    }

    /** Del período seleccionado. */
    get totalSold(): number {
        return this.activeSales.reduce((sum, sale) => sum + Number(sale.total ?? 0), 0);
    }

    /** Suma de los abonos de las ventas del período, sin el filtro de búsqueda. */
    get totalPaid(): number {
        return (this.allSales ?? []).reduce((sum, sale) => sum + this.getCreditPaid(sale), 0);
    }

    /** Ventas del período, sin el filtro de búsqueda. */
    get salesCount(): number {
        return (this.allSales ?? []).length;
    }

    search(): void {
        const term = this.searchTerm?.trim().toLowerCase();
        this.sales = (this.allSales ?? []).filter(sale => {
            if (!term) return true;
            return String(sale.saleNumber ?? '').includes(term)
                || this.getSaleTypeLabel(sale).toLowerCase().includes(term)
                || String(sale.total ?? '').includes(term)
                || sale.nota?.toLowerCase().includes(term)
                || sale.status?.identifier?.toLowerCase().includes(term)
                || sale.creatorUser?.name?.toLowerCase().includes(term);
        });
        this.setTableElements(this.sales);
    }

    /**
     * El pedido y el envío se cobran por separado y pueden llevar tipos de pago
     * distintos. Basta con que uno de los dos sea crédito para que la venta deje
     * saldo por cobrar, así que ese caso manda sobre el otro.
     */
    private isCreditSale(sale: CustomerSaleHistory): boolean {
        return sale.paymentType?.identifier === CREDIT_PAYMENT_TYPE
            || (sale.deliveryPaymentType?.identifier === CREDIT_PAYMENT_TYPE && Number(sale.delivery ?? 0) > 0);
    }

    /** Efectivo | Cheque | Depósito | Al crédito, o "pedido / envío" si difieren. */
    getSaleTypeLabel(sale: CustomerSaleHistory): string {
        const orderType = sale.paymentType?.identifier;
        const deliveryType = sale.deliveryPaymentType?.identifier;
        if (orderType && deliveryType && deliveryType !== orderType && Number(sale.delivery ?? 0) > 0) {
            return orderType + ' / ' + deliveryType;
        }
        return orderType || deliveryType || '--';
    }

    /** Abonos acumulados de la venta; el depósito de la venta no cuenta (lo excluye la query). */
    private getCreditPaid(sale: CustomerSaleHistory): number {
        return Number(sale.creditPaidAmount ?? 0);
    }

    /** Lo que falta cobrar de la venta: pedido + envío. */
    private getPendingAmount(sale: CustomerSaleHistory): number {
        return Number(sale.pendingAmount ?? 0) + Number(sale.deliveryPendingAmount ?? 0);
    }

    /**
     * Una línea por pago que no es en efectivo (la query ya excluye el efectivo):
     * "Depósito · 05/11/2026 · Q250.00 · Ref. 123456 · Banrural". El pago del envío lo dice al final.
     */
    private paymentLines(sale: CustomerSaleHistory): string[] {
        return (sale.payments ?? []).map((payment: CustomerSaleHistoryPayment) => {
            const parts = [
                payment.paymentType?.identifier ?? '--',
                this.formatDay(payment.paymentDate),
                this.dataService.getFormatedPrice(Number(payment.amount ?? 0))
            ];
            if (payment.referenceNo) parts.push('Ref. ' + payment.referenceNo);
            if (payment.bank) parts.push(payment.bank);
            if (payment.target === 'DELIVERY') parts.push('Envío');
            return parts.join(' · ');
        });
    }

    /**
     * Si la venta ya no está activa ese es el dato relevante (cancelada). Si
     * sigue activa, el estado de pago de la parte que todavía debe; sin nada
     * pendiente, el del pedido, que es el que dice "Pagado".
     */
    private getStatusCell(sale: CustomerSaleHistory) {
        let status = sale.status;
        if (sale.status?.id === ACTIVE_SALE_STATUS_ID) {
            status = Number(sale.pendingAmount ?? 0) > 0 ? sale.paymentStatus
                : Number(sale.deliveryPendingAmount ?? 0) > 0 ? sale.deliveryPaymentStatus
                : sale.paymentStatus;
        }
        return {
            type: 'badge',
            value: (status?.text || status?.identifier) ?? '--',
            identifier: status?.identifier?.toLowerCase(),
            bg_color: status?.bg_color,
            color: status?.color,
            header_name: 'Estado'
        };
    }

    setTableElements(elements: CustomerSaleHistory[]) {
        this.tableElementsValues = [];
        elements?.forEach((sale: CustomerSaleHistory) => {
            const saleId = sale.id;
            const isCredit = this.isCreditSale(sale);
            const typeLabel = this.getSaleTypeLabel(sale);
            const typeColors = SALE_TYPE_COLORS[typeLabel] ?? DEFAULT_SALE_TYPE_COLOR;
            const lines = this.showPayments ? this.paymentLines(sale) : [];
            const curr_row: any = [
                {
                    type: 'text',
                    value: this.formatDateTime(sale.creationDate),
                    // Los pagos se despliegan debajo de la fecha de la venta
                    details: lines.length ? lines : undefined,
                    header_name: 'Fecha venta'
                },
                {
                    // Link a la venta: ahí está el historial completo de la venta
                    type: saleId ? 'link' : 'text',
                    value: sale.saleNumber != null ? '#' + sale.saleNumber : (saleId ? 'Ver venta' : '--'),
                    routerLink: saleId ? '/store/sales/history/view/' + saleId : undefined,
                    is_absolute: true,
                    // La venta regresa a este historial y, tras un pago, también
                    query_params: { returnUrl: this.router.url, from: 'customer-history' },
                    header_name: 'Venta'
                },
                {
                    type: 'badge',
                    value: typeLabel,
                    identifier: typeLabel.toLowerCase(),
                    bg_color: typeColors.bg_color,
                    color: typeColors.color,
                    header_name: 'Tipo de venta'
                },
                {
                    type: 'text',
                    value: this.dataService.getFormatedPrice(Number(sale.total ?? 0)),
                    header_name: 'Monto'
                },
                {
                    // Las que no son al crédito nacen pagadas y nunca reciben abonos:
                    // poner ahí el total las haría ver como si se hubieran abonado.
                    type: 'text',
                    value: isCredit ? this.dataService.getFormatedPrice(this.getCreditPaid(sale)) : '--',
                    header_name: 'Abonado'
                },
                {
                    type: 'text',
                    value: this.dataService.getFormatedPrice(this.getPendingAmount(sale)),
                    header_name: 'Pendiente'
                },
                {
                    type: 'text',
                    value: this.formatDateTime(sale.lastCreditPaymentDate),
                    header_name: 'Último abono'
                },
                this.getStatusCell(sale)
            ];
            // La fila NO navega: el único acceso a la venta es el link del número.
            this.tableElementsValues.push(curr_row);
        });
    }
}
