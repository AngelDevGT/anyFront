import { ActionType } from '../auxiliary/action-type.model';
import { Element } from '../auxiliary/element.model';
import { Measure } from '../auxiliary/measure.model';
import { User } from '../system/user.model';

export class InventoryElementAction {
    id?: string;
    actionType?: ActionType;
    reason?: string;
    element?: Element;
    price?: string;
    measure?: Measure;
    quantity?: string;
    creatorUser?: User;
    creationDate?: string;
    /** Dia en que ocurrio el movimiento, 'YYYY-MM-DD'. NULL en los anteriores a la columna. */
    actionDate?: string;
    /** Cliente productor. En registros de producto terminado y consumos de materia prima posteriores a la columna. */
    producer?: { id?: string, name?: string } | null;
    /** Devoluciones: quien devuelve (tienda o 'En tránsito'). null en los demas movimientos. */
    returnFrom?: string | null;
    /** Devoluciones: quien recibe ('Bodega'). null en los demas movimientos. */
    returnTo?: string | null;
    /** Id del tipo de accion (8 = consumo, 16 = reingreso por venta cancelada...). Desde 2026-12-07 en producto terminado y tienda. */
    actionTypeId?: number;
    /**
     * Existencia del elemento DESPUES de la accion, en la medida de la accion (EMB-ANY-017).
     * null en las acciones anteriores a 2026-12-07.
     */
    resultingQuantity?: string | number | null;
    /**
     * Consumos de bodega (accion 8): tienda y numero del pedido que lo origino (EMB-ANY-014). null si
     * no hay coincidencia exacta o es ambigua.
     */
    consumptionStore?: { name?: string, orderNumber?: number } | null;
    /**
     * Reingreso por venta cancelada (accion 16): ultimo pedido recibido de la tienda con ese producto
     * al cancelar (EMB-ANY-009). null en las cancelaciones anteriores a 2026-12-07.
     */
    storeOrder?: { id?: string, orderNumber?: number, date?: string } | null;
}