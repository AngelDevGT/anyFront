import { Status } from "../auxiliary/status.model";
import { User } from "./user.model";

export class Customer {
    id?: string;
    name?: string;
    phone?: string;
    email?: string;
    nit?: string;
    /**
     * Marca al cliente como operador: lo hace aparecer en el catálogo del modal
     * de operadores del tablero de pedidos. No afecta nada más del cliente.
     */
    isOperator?: boolean;
    /**
     * Marca al cliente como productor: lo hace aparecer en el selector de
     * productor del registro de producto terminado. No afecta nada más del cliente.
     */
    isProducer?: boolean;
    /**
     * Interruptor "Descuento": con false, el formulario de venta deshabilita los descuentos por
     * producto para este cliente. true para todos por defecto. Solo lo valida el front (EMB-ANY-020).
     */
    discountEnabled?: boolean;
    /** Tiendas activas a las que está asignado el cliente (establishment_customer). */
    establishments?: { id: string; name: string }[];
    status?: Status;
    creatorUser?: User;
    creationDate?: string;
    updatedDate?: string;
}
