import { Component, ElementRef, OnInit, ViewChild } from '@angular/core';
import { first } from 'rxjs/operators';
import { forkJoin, of } from 'rxjs';
import { catchError } from 'rxjs/operators';

import { AccountService, AlertService, CAPABILITIES, CashClosingLockService, DataService, PdfService } from '@app/services';
import { FormControl, FormGroup, Validators } from '@angular/forms';
import { ActivatedRoute, Router } from '@angular/router';
import { ShopResume } from '@app/models/store/shop-resume.model';
import { DeletedShopSalePayment, ShopSalePayment } from '@app/models/store/shop-sale-payment.model';
import { PaymentType } from '@app/models';
import { ActivityLog } from '@app/models/system/activity-log';
import {
    bankOptions, formatPaymentDetail, requiresPaymentDetail, requiresPaymentDetailById,
    BANK_NAME_MAX_LENGTH, REFERENCE_NO_MAX_LENGTH
} from '@app/helpers';

/**
 * Abono listo para mandarse: monto, tipo de pago, comentario, fecha ya en UTC y —cuando el pago es
 * con Depósito o Cheque— el banco y el número de transferencia o de cheque.
 */
interface PaymentEntry {
    amount: string;
    paymentType: string;
    comment: string;
    date: string;
    bank: string;
    referenceNo: string;
}

@Component({
    selector: 'page-view-store-sales-pfs',
    templateUrl: 'view-store-sales-pfs.component.html',
    styleUrls: ['view-store-sales-pfs.component.scss']
})
export class ViewStoreSalesPFSComponent implements OnInit{

    id?: string;
    shopResume?: ShopResume;
    timeline: any[] = [];
    submitting = false;
    submittingPayment = false;
    loading = false;
    deleteOption = false;
    activityLogName = "Acciones de Producto para Venta en tienda";
    activityLog?: ActivityLog;
    /** Modo consulta: la venta solo se ve y se exporta a PDF, sin editar, cancelar ni cobrar. */
    readOnly = false;

    @ViewChild('payModalCloseBtn') payModalCloseBtnRef?: ElementRef;

    // Payment modal
    paymentForm!: FormGroup;
    paymentTypeOptions?: PaymentType[];
    orderPendingAmount = 0;
    deliveryPendingAmount = 0;
    paymentError?: string;
    /** Tope del comentario del abono — igual al varchar(200) de shop_sale_payment.comment */
    readonly commentMaxLength = 200;
    /** Topes de shop_sale_payment.bank y .reference_no */
    readonly bankMaxLength = BANK_NAME_MAX_LENGTH;
    readonly referenceMaxLength = REFERENCE_NO_MAX_LENGTH;
    /**
     * Bancos de la tienda, para el select del abono. Salen de establishment.banks; la venta no los
     * trae, así que la pantalla pide la tienda aparte. Sin bancos cargados no se puede cobrar con
     * Depósito ni con Cheque.
     */
    bankOptionsList: string[] = [];

    // Payment history
    shopSalePayments?: ShopSalePayment[];
    /** Abonos eliminados (EMB-ANY-019); salen en el Historial como eventos aparte. */
    deletedPayments: DeletedShopSalePayment[] = [];

    /**
     * Fecha de registro del ultimo cierre de caja de cada tienda (EMB-ANY-018). Con ella se decide si
     * la venta y sus pagos estan bloqueados. Vacio si la consulta fallo: la base valida igual.
     */
    lastClosingDates: Record<string, string | null> = {};

    // ── Eliminar abono (EMB-ANY-019) ──────────────────────────────────────────
    @ViewChild('deletePaymentCloseBtn') deletePaymentCloseBtnRef?: ElementRef;
    deletingPayment?: ShopSalePayment;
    deletePaymentReason = new FormControl('', [Validators.maxLength(200)]);
    readonly deleteReasonMin = 10;
    readonly deleteReasonMax = 200;
    deletingPaymentBusy = false;
    deletePaymentError?: string;

    // ── Modificar pago (EMB-ANY-015) ──────────────────────────────────────────
    @ViewChild('editPaymentCloseBtn') editPaymentCloseBtnRef?: ElementRef;
    editPaymentForm = new FormGroup({
        establishment: new FormControl(''),
        bank: new FormControl('', [Validators.maxLength(BANK_NAME_MAX_LENGTH)]),
        referenceNo: new FormControl('', [Validators.maxLength(REFERENCE_NO_MAX_LENGTH)])
    });
    editingPayment?: ShopSalePayment;
    /** Tiendas activas para el select. Se piden la primera vez que se abre el modal. */
    editEstablishmentOptions: { id: string, name: string }[] = [];
    /** Bancos de la tienda elegida en el modal. */
    editBankOptions: string[] = [];
    loadingEditBanks = false;
    savingPaymentEdit = false;
    editPaymentError?: string;

    get isOrderCredit(): boolean {
        return this.shopResume?.paymentType?.identifier === 'Crédito';
    }

    get isDeliveryCredit(): boolean {
        return this.shopResume?.deliveryPaymentType?.identifier === 'Crédito';
    }

    get isCreditSale(): boolean {
        return this.isOrderCredit || this.isDeliveryCredit;
    }

    get hasOrderPending(): boolean {
        return Number(this.shopResume?.pendingAmount) > 0;
    }

    get hasDeliveryPending(): boolean {
        return Number(this.shopResume?.deliveryPendingAmount) > 0;
    }

    get canPayOrder(): boolean {
        return this.isOrderCredit && this.hasOrderPending;
    }

    get canPayDelivery(): boolean {
        return this.isDeliveryCredit && this.hasDeliveryPending;
    }

    get showPayButton(): boolean {
        return !this.readOnly && (this.canPayOrder || this.canPayDelivery);
    }

    /**
     * Editar y cancelar solo aplican a una venta activa, fuera del modo consulta y que no haya
     * entrado en un cierre de caja (salvo para quien tiene closing.override).
     */
    get canManageSale(): boolean {
        return !this.readOnly && this.shopResume?.status?.id == 52 && !this.saleLocked;
    }

    /**
     * Registrar un abono nuevo NO depende del cierre de caja (EMB-ANY-018 solo bloquea editar,
     * cancelar y eliminar): basta con que la venta este activa y fuera del modo consulta. El abono
     * nuevo entra al siguiente cierre de su tienda.
     */
    get canRegisterPayment(): boolean {
        return !this.readOnly && this.shopResume?.status?.id == 52;
    }

    /** La venta ya entro en un cierre de caja y el usuario no puede modificarla. */
    get saleLocked(): boolean {
        return this.lockService.isLocked(this.shopResume?.creationDate, this.lastClosingDates[this.saleEstablishmentId]);
    }

    /** La venta ya entro en un cierre (aunque el usuario si pueda modificarla): para el aviso. */
    get saleClosed(): boolean {
        return !this.readOnly && this.shopResume?.status?.id == 52
            && this.lockService.isClosed(this.shopResume?.creationDate, this.lastClosingDates[this.saleEstablishmentId]);
    }

    get closedNotice(): string {
        const base = this.lockService.message(this.lastClosingDates[this.saleEstablishmentId]);
        return this.saleLocked
            ? `${base}. Ya no se puede editar ni cancelar; los abonos se siguen registrando.`
            : `${base}. Puedes modificarla por tu rol.`;
    }

    get nonCreditPaymentTypes(): PaymentType[] {
        return this.paymentTypeOptions?.filter(pt => pt.identifier !== 'Crédito') ?? [];
    }

    /** Pantalla de origen (ver readReturnTarget). Vacío si se entró directo a la venta. */
    returnUrl?: string;
    fromCustomerHistory = false;

    constructor(private dataService: DataService, private alertService: AlertService,
        private route: ActivatedRoute, private pdfService: PdfService, private router: Router,
        private accountService: AccountService, private lockService: CashClosingLockService) {
    }

    ngOnInit(): void {
        this.id = this.route.snapshot.params['id'];
        this.readOnly = !!this.route.snapshot.data['readOnly'];
        this.readReturnTarget();
        this.loading = true;
        this.paymentForm = this.createPaymentFormGroup();

        if (this.id) {
            forkJoin([
                this.dataService.getShopHistoryById({id: this.id}),
                this.dataService.getAnyComponent({}, 'getPaymentTypes'),
                this.dataService.getShopSalePayments(this.id),
                // Si la lectura nueva aun no existe (migracion pendiente) la venta se ve igual
                this.dataService.getShopSaleDeletedPayments(this.id).pipe(catchError(() => of(null))),
                this.lockService.allLastClosingDates()
            ]).subscribe({
                next: (result: any) => {
                    const shopRes = this.dataService.findJsonValue(result[0], 'json_result') || {};
                    this.shopResume = shopRes;
                    this.paymentTypeOptions = this.dataService.findJsonValue(result[1], 'json_result') || [];
                    this.shopSalePayments = this.dataService.findJsonValue(result[2], 'json_result') || [];
                    this.deletedPayments = (result[3] ? this.dataService.findJsonValue(result[3], 'json_result') : null) || [];
                    this.lastClosingDates = result[4] || {};
                },
                error: () => { this.loading = false; },
                complete: () => {
                    if (this.shopResume?.status?.id === 3) {
                        this.deleteOption = true;
                    }
                    this.buildTimeline();
                    this.activityLogName = this.activityLogName + "|||" + this.shopResume?.establecimiento?.id;
                    this.orderPendingAmount = Number(this.shopResume?.pendingAmount);
                    this.deliveryPendingAmount = Number(this.shopResume?.deliveryPendingAmount);
                    this.loadBanks();
                    this.loading = false;
                }
            });
        }
    }

    /**
     * Los bancos de la tienda para el select del abono. Va aparte del forkJoin del ngOnInit porque
     * el id de la tienda recién se conoce cuando llega la venta. No bloquea la pantalla: el modal
     * de cobro se abre por acción del usuario, mucho después de que esto resuelva.
     */
    private loadBanks() {
        const establishmentId = this.shopResume?.establecimiento?.id ?? this.shopResume?.establishment?.id;
        if (!establishmentId || this.readOnly) return;

        this.dataService.getEstablishmentById(establishmentId)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    const establishment = this.dataService.findJsonValue(response, 'json_result');
                    this.bankOptionsList = bankOptions(establishment?.banks);
                },
                // Sin bancos el formulario ya avisa que no se puede cobrar con Depósito ni Cheque;
                // no hace falta un error aparte que tape la venta que sí se está viendo
                error: () => { this.bankOptionsList = []; }
            });
    }

    /**
     * Pantalla de la que se llegó, para que la flecha regrese ahí. Viaja en la URL:
     *   returnUrl -> ruta a la que regresar (la URL completa de la pantalla de origen);
     *   from      -> 'customer-history' cuando se llegó del historial de ventas del cliente. Solo
     *                ahí, al registrar un pago, se regresa en lugar de recargar la venta.
     *
     * Solo se acepta una ruta interna de la app: debe empezar con una sola '/', para que un enlace
     * armado a mano no pueda mandar al usuario a otro sitio.
     */
    private readReturnTarget() {
        const params = this.route.snapshot.queryParams;
        const returnUrl = params['returnUrl'];
        const isInternal = typeof returnUrl === 'string' && /^\/(?![\/\\])/.test(returnUrl);
        this.returnUrl = isInternal ? returnUrl : undefined;
        this.fromCustomerHistory = !!this.returnUrl && params['from'] === 'customer-history';
    }

    goBack() {
        if (this.returnUrl) {
            this.router.navigateByUrl(this.returnUrl);
            return;
        }
        if (this.readOnly) {
            // El listado de consultas recuerda la tienda, así que no hace falta pasarla en la ruta
            this.router.navigateByUrl('/consultas/ventas');
            return;
        }
        this.router.navigateByUrl('/store/sales/history/' + (this.shopResume?.establecimiento?.id ?? this.shopResume?.establishment?.id ?? ''));
    }

    /** Builds the activity timeline from the sale creation and registered payments. */
    buildTimeline() {
        const saleUserName = this.shopResume?.creatorUser?.name ?? 'Sistema';
        const events: any[] = [];

        (this.shopSalePayments || []).forEach(p => {
            const amount = this.dataService.getFormatedPrice(Number(p.amount));
            const type = p.paymentType?.identifier ?? '--';
            events.push({
                // El depósito se registra junto con la venta; el resto son abonos
                icon: p.isSalePayment ? 'account_balance' : 'payments',
                title: p.isSalePayment
                    ? `Pago de ${amount} al registrar la venta (${type})`
                    : `Cobro de ${amount} (${type})`,
                // Solo el usuario que quedó guardado con el pago. Quien cobra no
                // siempre es quien vendió, así que no se deriva de la venta: los
                // pagos sin usuario (abonos anteriores a 2026-08-11 y el depósito
                // registrado con la venta) no muestran ninguno.
                subtitle: p.creatorUser?.name ?? '',
                tag: this.getPaymentTargetLabel(p.paymentTarget),
                // `date` del evento es la fecha del PAGO, la que el usuario reconoce. La de
                // registro va aparte, junto a la cápsula de Pedido/Envío: son dos datos
                // distintos desde 2026-09-22 y el pago se puede haber registrado días después.
                date: p.paymentDate ?? p.date,
                registeredDate: p.date,
                // Banco y referencia van en su propia línea, encima del comentario: son el dato
                // duro con el que se cuadra contra el banco. Vacío en los pagos en efectivo y en
                // los anteriores a 2026-09-01.
                detail: formatPaymentDetail(p),
                comment: p.comment,
                // Solo cuando el abono se movio a otra tienda; si no, es la de la venta
                store: p.establishmentChanged ? p.establishment?.name : undefined,
                payment: p
            });
        });

        // Abonos eliminados: se ven en el Historial con quien, cuando y por que
        this.deletedPayments.forEach(p => {
            const amount = this.dataService.getFormatedPrice(Number(p.amount));
            const type = p.paymentType?.identifier ?? '--';
            events.push({
                icon: 'delete_outline',
                deleted: true,
                title: `Abono de ${amount} (${type}) eliminado`,
                subtitle: p.deletedBy?.name ?? '',
                tag: this.getPaymentTargetLabel(p.paymentTarget),
                date: p.deletedDate,
                detail: formatPaymentDetail(p),
                comment: p.deletedReason ? `Motivo: ${p.deletedReason}` : ''
            });
        });

        if (this.shopResume?.creationDate) {
            events.push({
                icon: 'add_circle',
                title: 'Venta Registrada',
                subtitle: saleUserName,
                date: this.shopResume.creationDate
            });
        }

        this.timeline = events.sort((a, b) => this.parseDate(b.date) - this.parseDate(a.date));
    }

    /**
     * Fecha de registro del pago, para la línea del timeline. Se omite cuando cae en el mismo
     * minuto que la fecha del pago, que es el caso normal —se cobra y se registra de una— y ahí
     * repetirla solo mete ruido. Se muestra cuando difieren, que es justo cuando importa.
     */
    getRegisteredDateLabel(ev: any): string {
        if (!ev?.registeredDate || !ev?.date) return '';
        const registered = this.getPaymentDate(ev.registeredDate);
        const paid = this.getPaymentDate(ev.date);
        return registered.slice(0, 16) === paid.slice(0, 16) ? '' : registered;
    }

    private parseDate(dateStr?: string): number {
        if (!dateStr) return 0;
        let s = dateStr.replaceAll('"', '');
        s = s.includes('Z') ? s : s + 'Z';
        const t = new Date(s).getTime();
        return Number.isNaN(t) ? 0 : t;
    }

    cancelSale() {
        if (this.shopResume) {
            this.submitting = true;
            this.dataService.cancelShop(this.shopResume)
            .pipe(first())
            .subscribe({
                next: () => {
                this.alertService.success('Venta cancelada', { keepAfterRouteChange: true });
                this.router.navigateByUrl('/store/sales/history/' + this.shopResume?.establishment?.id);
                },
                error: error => {
                    let errorMessage = this.dataService.getErrorMessageResponse(error, 'Error al cancelar la venta');
                    this.alertService.error(errorMessage);
                    this.submitting = false;
                }
            });
        }
    }

    editSale() {
        this.router.navigateByUrl('/store/sales/history/edit/' + this.id);
    }

    dataPrice(value?: string | number): string {
        return this.dataService.getFormatedPrice(Number(value || 0));
    }

    getSubTotal(){
        return Number(this.shopResume?.total || 0) - Number(this.shopResume?.delivery || 0);
    }

    getSubTotalWithoutDiscount(){
        return Number(this.shopResume?.total || 0) + Number(this.shopResume?.totalDiscount) - Number(this.shopResume?.delivery || 0);
    }

    generatePDF() {
        this.pdfService.generateStoreSalePDF(this.shopResume!);
    }

    // ── Payment modal ─────────────────────────────────────────────────────────

    createPaymentFormGroup(): FormGroup {
        return new FormGroup({
            orderAmount: new FormControl('', [Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            orderPaymentType: new FormControl(''),
            // Banco y referencia: obligatorios cuando el tipo elegido es Depósito o Cheque. La
            // regla vive en canSubmitPayment y no en un Validators.required, porque depende del
            // tipo de pago que el usuario elija en el mismo formulario.
            orderBank: new FormControl('', [Validators.maxLength(this.bankMaxLength)]),
            orderReferenceNo: new FormControl('', [Validators.maxLength(this.referenceMaxLength)]),
            orderComment: new FormControl('', [Validators.maxLength(this.commentMaxLength)]),
            orderDate: new FormControl(this.dataService.getLocalDateTimeInputValue()),
            deliveryAmount: new FormControl('', [Validators.pattern(/^\d+(\.\d{1,2})?$/)]),
            deliveryPaymentType: new FormControl(''),
            deliveryBank: new FormControl('', [Validators.maxLength(this.bankMaxLength)]),
            deliveryReferenceNo: new FormControl('', [Validators.maxLength(this.referenceMaxLength)]),
            deliveryComment: new FormControl('', [Validators.maxLength(this.commentMaxLength)]),
            deliveryDate: new FormControl(this.dataService.getLocalDateTimeInputValue())
        });
    }

    /** La tienda no tiene bancos cargados: no se puede cobrar con Depósito ni con Cheque. */
    get hasNoBanks(): boolean {
        return !this.bankOptionsList.length;
    }

    /** El tipo de pago elegido para el pedido exige banco y referencia. */
    get orderNeedsDetail(): boolean {
        return requiresPaymentDetailById(this.paymentForm?.get('orderPaymentType')?.value, this.paymentTypeOptions);
    }

    get deliveryNeedsDetail(): boolean {
        return requiresPaymentDetailById(this.paymentForm?.get('deliveryPaymentType')?.value, this.paymentTypeOptions);
    }

    /**
     * Los datos bancarios del pedido ya están completos y el envío también los pide, así que se
     * pueden copiar: es normal cobrar las dos cosas con una sola transferencia.
     *
     * Exige canPayOrder porque si la venta solo debe el envío el bloque del pedido ni se muestra y
     * no hay nada de dónde copiar; y exige deliveryNeedsDetail porque con el envío en efectivo no
     * hay campos donde pegar. También exige que los dos abonos usen el mismo método: si uno va con
     * Depósito y el otro con Cheque son dos pagos distintos y copiar la referencia sería un error.
     */
    get canCopyOrderPaymentDetail(): boolean {
        if (!this.canPayOrder || !this.canPayDelivery) return false;
        if (!this.orderNeedsDetail || !this.deliveryNeedsDetail) return false;
        if (this.hasNoBanks) return false;
        const value = this.paymentForm?.value;
        if (String(value?.orderPaymentType) !== String(value?.deliveryPaymentType)) return false;
        return !!(value?.orderBank && value?.orderReferenceNo);
    }

    /** Copia banco, referencia y fecha del pago del pedido al del envío. */
    copyOrderPaymentDetailToDelivery() {
        if (!this.canCopyOrderPaymentDetail) return;
        const value = this.paymentForm.value;
        this.paymentForm.patchValue({
            deliveryBank: value.orderBank,
            deliveryReferenceNo: value.orderReferenceNo,
            deliveryDate: value.orderDate
        });
    }

    onOrderAmountInput(event: Event) {
        if (event.target instanceof HTMLInputElement) {
            const val = Number(event.target.value);
            if (val > this.orderPendingAmount) {
                this.paymentForm.get('orderAmount')?.setValue(this.orderPendingAmount.toFixed(2));
            }
        }
    }

    onDeliveryAmountInput(event: Event) {
        if (event.target instanceof HTMLInputElement) {
            const val = Number(event.target.value);
            if (val > this.deliveryPendingAmount) {
                this.paymentForm.get('deliveryAmount')?.setValue(this.deliveryPendingAmount.toFixed(2));
            }
        }
    }

    private buildPaymentEntry(amount: any, paymentType: any, comment: any, date: any,
        bank: any, referenceNo: any): PaymentEntry | null {
        const amt = Number(amount);
        if (!amount || Number.isNaN(amt) || amt <= 0 || !paymentType) return null;

        // Solo se mandan cuando el tipo los pide: si el usuario cambió de método después de
        // escribirlos, quedarían pegados a un pago en efectivo
        const needsDetail = requiresPaymentDetailById(paymentType, this.paymentTypeOptions);
        return {
            amount: String(amount),
            paymentType: String(paymentType),
            comment: (comment ?? '').toString().trim(),
            // El input entrega hora local; la BD guarda UTC. Si viene vacío se
            // manda cadena vacía y la procedure aplica su now().
            date: this.dataService.getUTCTimeFromLocalDateTime(date),
            bank: needsDetail ? (bank ?? '').toString().trim() : '',
            referenceNo: needsDetail ? (referenceNo ?? '').toString().trim() : ''
        };
    }

    /** El abono está completo: si su tipo pide banco y referencia, los dos tienen que estar. */
    private isPaymentEntryComplete(entry: PaymentEntry | null): boolean {
        if (!entry) return false;
        if (!requiresPaymentDetailById(entry.paymentType, this.paymentTypeOptions)) return true;
        return !!entry.bank && !!entry.referenceNo;
    }

    get canSubmitPayment(): boolean {
        if (this.paymentForm.invalid) return false;
        const v = this.paymentForm.value;
        const order = this.canPayOrder ? this.buildPaymentEntry(v.orderAmount, v.orderPaymentType, v.orderComment, v.orderDate, v.orderBank, v.orderReferenceNo) : null;
        const delivery = this.canPayDelivery ? this.buildPaymentEntry(v.deliveryAmount, v.deliveryPaymentType, v.deliveryComment, v.deliveryDate, v.deliveryBank, v.deliveryReferenceNo) : null;
        if (!order && !delivery) return false;
        // Un abono a medias bloquea el envío completo: mandar el otro y perder este sería peor,
        // porque el usuario ya no vería lo que le faltó
        if (order && !this.isPaymentEntryComplete(order)) return false;
        if (delivery && !this.isPaymentEntryComplete(delivery)) return false;
        return true;
    }

    submitPayment() {
        if (!this.shopResume?.id) return;

        // Capture values BEFORE closing the modal — clicking the X triggers
        // closePaymentModal() which resets the form, nullifying the values.
        const v = this.paymentForm.value;
        const calls = [];
        if (this.canPayOrder) {
            const order = this.buildPaymentEntry(v.orderAmount, v.orderPaymentType, v.orderComment, v.orderDate, v.orderBank, v.orderReferenceNo);
            if (order) calls.push(this.dataService.addShopSalePayment(this.shopResume.id, order.amount, order.paymentType, 'ORDER',
                order.comment, order.date, order.bank, order.referenceNo));
        }
        if (this.canPayDelivery) {
            const delivery = this.buildPaymentEntry(v.deliveryAmount, v.deliveryPaymentType, v.deliveryComment, v.deliveryDate, v.deliveryBank, v.deliveryReferenceNo);
            if (delivery) calls.push(this.dataService.addShopSalePayment(this.shopResume.id, delivery.amount, delivery.paymentType, 'DELIVERY',
                delivery.comment, delivery.date, delivery.bank, delivery.referenceNo));
        }
        if (calls.length === 0) {
            this.paymentError = 'Ingrese al menos un monto a pagar';
            return;
        }

        this.payModalCloseBtnRef?.nativeElement?.click();
        this.paymentError = undefined;
        this.submittingPayment = true;

        forkJoin(calls)
            .pipe(first())
            .subscribe({
                next: () => {
                    // Desde el historial de ventas del cliente se regresa a él; desde cualquier otro
                    // lado se recarga la venta como siempre
                    if (this.fromCustomerHistory && this.returnUrl) {
                        this.alertService.success('Pago registrado', { keepAfterRouteChange: true });
                        this.router.navigateByUrl(this.returnUrl);
                        return;
                    }
                    globalThis.location.reload();
                },
                error: error => {
                    this.submittingPayment = false;
                    this.paymentError = this.dataService.getErrorMessageResponse(error, 'Error al registrar el pago');
                }
            });
    }

    closePaymentModal() {
        // reset() a secas dejaría las fechas vacías; se re-siembran con "ahora"
        // para que al reabrir el modal el input ya venga con la hora actual.
        const now = this.dataService.getLocalDateTimeInputValue();
        // Banco y referencia se siembran con '' y no se dejan en el null de reset(): con null el
        // select no marca su opción vacía y queda en blanco sin placeholder.
        this.paymentForm.reset({
            orderAmount: '', orderPaymentType: '', orderComment: '', orderDate: now,
            orderBank: '', orderReferenceNo: '',
            deliveryAmount: '', deliveryPaymentType: '', deliveryComment: '', deliveryDate: now,
            deliveryBank: '', deliveryReferenceNo: ''
        });
        this.paymentError = undefined;
    }

    /**
     * Tope de los selectores de fecha del pago: no se puede cobrar en el futuro.
     * Solo lo valida el front — la procedure guarda lo que le llega, para que un front revertido o
     * un dato mal armado nunca dejen a la tienda sin poder cobrar. Mismo criterio que el banco y la
     * referencia en 2026-09-01.
     *
     * Hacia atrás no hay límite: la fecha del pago es una referencia y ya no mueve plata de
     * período, así que retrofecharla no descuadra ningún cierre.
     */
    get maxPaymentDate(): string {
        return this.dataService.getLocalDateTimeInputValue();
    }

    getPaymentDate(dateStr?: string): string {
        if (!dateStr) return '--';
        return this.dataService.getLocalDateTimeFromUTCTime(dateStr.replaceAll('"', ''));
    }

    // ── Modificar pago ────────────────────────────────────────────────────────

    /** Sistema y los roles con payments.edit (Administrador). En modo consulta nunca. */
    get canEditPayments(): boolean {
        return !this.readOnly && this.accountService.can(CAPABILITIES.paymentsEdit);
    }

    /**
     * La tienda solo se cambia en los ABONOS EN EFECTIVO (EMB-ANY-015): el pago hecho al vender es de
     * la tienda de la venta, y un abono bancario va con la cuenta de la tienda donde se cobró.
     */
    canEditPaymentStore(payment?: ShopSalePayment): boolean {
        return !!payment && !payment.isSalePayment && payment.paymentType?.identifier === 'Efectivo';
    }

    /** Banco y referencia: solo Sistema, y solo tienen sentido en Depósito y Cheque. */
    canEditPaymentDetail(payment?: ShopSalePayment): boolean {
        return this.accountService.isAdminUser() && requiresPaymentDetail(payment?.paymentType?.identifier);
    }

    /** Por que la tienda de este pago no se puede cambiar (texto del modal). */
    storeNotEditableReason(payment?: ShopSalePayment): string {
        return payment?.isSalePayment
            ? 'Es el pago registrado al vender: su tienda es la de la venta.'
            : 'La tienda solo se puede cambiar en los abonos en efectivo.';
    }

    /** Tienda a la que pertenece el pago para el cierre de caja: la suya o, si no tiene, la de la venta. */
    private paymentEstablishmentId(payment?: ShopSalePayment): string {
        return String(payment?.establishment?.id ?? this.saleEstablishmentId);
    }

    /** El pago ya entro en un cierre de caja y el usuario no puede modificarlo (EMB-ANY-018). */
    isPaymentLocked(payment?: ShopSalePayment): boolean {
        return this.lockService.isLocked(payment?.date, this.lastClosingDates[this.paymentEstablishmentId(payment)]);
    }

    /** El pago ya entro en un cierre (aunque el usuario si pueda modificarlo): candado informativo. */
    isPaymentClosed(payment?: ShopSalePayment): boolean {
        return this.lockService.isClosed(payment?.date, this.lastClosingDates[this.paymentEstablishmentId(payment)]);
    }

    paymentLockTitle(payment?: ShopSalePayment): string {
        const base = this.lockService.message(this.lastClosingDates[this.paymentEstablishmentId(payment)]);
        return this.isPaymentLocked(payment) ? base : `${base} (modificable por tu rol)`;
    }

    /** Hay algo que modificar en este pago y el pago no esta bloqueado por un cierre. */
    isPaymentEditable(payment?: ShopSalePayment): boolean {
        return this.canEditPayments && !this.isPaymentLocked(payment)
            && (this.canEditPaymentStore(payment) || this.canEditPaymentDetail(payment));
    }

    // ── Eliminar abono (EMB-ANY-019) ──────────────────────────────────────────

    /** Sistema y los roles con payments.delete, sobre una venta activa. */
    get canDeletePayments(): boolean {
        return !this.readOnly && this.shopResume?.status?.id == 52 && this.accountService.can(CAPABILITIES.paymentsDelete);
    }

    /**
     * Solo abonos (no el pago hecho al vender). Si el abono ya entro en un cierre de caja, solo
     * Sistema lo elimina: closing.override (Administrador) no alcanza. La base lo valida igual
     * en /deleteShopSalePaymentV2.
     */
    isPaymentDeletable(payment?: ShopSalePayment): boolean {
        if (!this.canDeletePayments || !payment || payment.isSalePayment) return false;
        return !this.isPaymentClosed(payment) || this.accountService.isAdminUser();
    }

    openDeletePayment(payment: ShopSalePayment) {
        this.deletingPayment = payment;
        this.deletePaymentError = undefined;
        this.deletePaymentReason.reset('');
    }

    get deleteReasonLength(): number {
        return (this.deletePaymentReason.value ?? '').trim().length;
    }

    get canConfirmDeletePayment(): boolean {
        return !this.deletingPaymentBusy
            && this.deleteReasonLength >= this.deleteReasonMin
            && this.deleteReasonLength <= this.deleteReasonMax;
    }

    confirmDeletePayment() {
        const payment = this.deletingPayment;
        if (!payment?.id || !this.canConfirmDeletePayment) return;
        this.deletingPaymentBusy = true;
        this.deletePaymentError = undefined;
        this.dataService.deleteShopSalePayment(payment.id, (this.deletePaymentReason.value ?? '').trim())
            .pipe(first())
            .subscribe({
                next: () => {
                    this.deletePaymentCloseBtnRef?.nativeElement?.click();
                    this.alertService.success('Abono eliminado', { keepAfterRouteChange: true });
                    globalThis.location.reload();
                },
                error: error => {
                    this.deletingPaymentBusy = false;
                    this.deletePaymentError = this.dataService.getErrorMessageResponse(error, 'Error al eliminar el abono');
                }
            });
    }

    closeDeletePayment() {
        this.deletingPayment = undefined;
        this.deletePaymentError = undefined;
        this.deletingPaymentBusy = false;
    }

    /** Tienda de la venta: la que queda cuando no se elige otra. */
    private get saleEstablishmentId(): string {
        return String(this.shopResume?.establecimiento?.id ?? this.shopResume?.establishment?.id ?? '');
    }

    openEditPayment(payment: ShopSalePayment) {
        this.editingPayment = payment;
        this.editPaymentError = undefined;
        const establishmentId = String(payment.establishment?.id ?? this.saleEstablishmentId);
        this.editPaymentForm.reset({
            establishment: establishmentId,
            bank: payment.bank ?? '',
            referenceNo: payment.referenceNo ?? ''
        });
        if (this.canEditPaymentStore(payment) && !this.editEstablishmentOptions.length) {
            this.dataService.getAllEstablishmentsByFilter({ status_id: 28 })
                .pipe(first())
                .subscribe({
                    next: (response: any) => {
                        const list: any[] = this.dataService.findJsonValue(response, 'json_result') || [];
                        this.editEstablishmentOptions = list.map(e => ({ id: String(e.id), name: e.name }));
                        this.ensureEditEstablishmentOption(payment);
                    },
                    error: () => { this.editEstablishmentOptions = []; this.ensureEditEstablishmentOption(payment); }
                });
        } else {
            this.ensureEditEstablishmentOption(payment);
        }
        this.loadEditBanks(establishmentId);
    }

    /** La tienda actual del pago tiene que estar en el select aunque hoy este inactiva. */
    private ensureEditEstablishmentOption(payment: ShopSalePayment) {
        const id = String(payment.establishment?.id ?? this.saleEstablishmentId);
        if (id && !this.editEstablishmentOptions.some(e => e.id === id)) {
            const name = payment.establishment?.name ?? this.shopResume?.establecimiento?.name ?? 'Tienda de la venta';
            this.editEstablishmentOptions = [{ id, name }, ...this.editEstablishmentOptions];
        }
    }

    onEditEstablishmentChange() {
        this.loadEditBanks(String(this.editPaymentForm.value.establishment ?? ''));
    }

    /** Bancos de la tienda elegida. El banco que ya tenia el pago se conserva como opcion. */
    private loadEditBanks(establishmentId: string) {
        const current = (this.editingPayment?.bank ?? '').trim();
        this.editBankOptions = current ? [current] : [];
        if (!establishmentId || !this.canEditPaymentDetail(this.editingPayment)) return;
        this.loadingEditBanks = true;
        this.dataService.getEstablishmentById(establishmentId)
            .pipe(first())
            .subscribe({
                next: (response: any) => {
                    const establishment = this.dataService.findJsonValue(response, 'json_result');
                    const banks = bankOptions(establishment?.banks);
                    this.editBankOptions = current && !banks.includes(current) ? [current, ...banks] : banks;
                    this.loadingEditBanks = false;
                },
                error: () => { this.loadingEditBanks = false; }
            });
    }

    get canSavePaymentEdit(): boolean {
        if (!this.editingPayment || this.editPaymentForm.invalid || this.savingPaymentEdit) return false;
        if (this.canEditPaymentDetail(this.editingPayment)) {
            const v = this.editPaymentForm.value;
            // Mismo criterio que al cobrar: un pago bancario lleva banco y referencia
            if (!(v.bank ?? '').toString().trim() || !(v.referenceNo ?? '').toString().trim()) return false;
        }
        return true;
    }

    savePaymentEdit() {
        const payment = this.editingPayment;
        if (!payment?.id || !this.canSavePaymentEdit) return;
        const v = this.editPaymentForm.value;
        const detail = this.canEditPaymentDetail(payment);
        // Lo que no aplica se manda tal como esta guardado para no borrarlo
        const establishmentId = this.canEditPaymentStore(payment) ? String(v.establishment ?? '') : '';
        const bank = detail ? (v.bank ?? '').toString().trim() : (payment.bank ?? '');
        const referenceNo = detail ? (v.referenceNo ?? '').toString().trim() : (payment.referenceNo ?? '');

        this.savingPaymentEdit = true;
        this.editPaymentError = undefined;
        this.dataService.updateShopSalePaymentDetail(payment.id, establishmentId, bank, referenceNo)
            .pipe(first())
            .subscribe({
                next: () => {
                    this.editPaymentCloseBtnRef?.nativeElement?.click();
                    this.alertService.success('Pago modificado', { keepAfterRouteChange: true });
                    globalThis.location.reload();
                },
                error: error => {
                    this.savingPaymentEdit = false;
                    this.editPaymentError = this.dataService.getErrorMessageResponse(error, 'Error al modificar el pago');
                }
            });
    }

    closeEditPayment() {
        this.editingPayment = undefined;
        this.editPaymentError = undefined;
        this.savingPaymentEdit = false;
    }

    getPaymentTargetLabel(target?: string): string {
        if (target === 'DELIVERY') return 'Envío';
        if (target === 'ORDER') return 'Pedido';
        return '--';
    }
}
