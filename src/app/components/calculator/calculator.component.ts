import { Component, OnInit } from '@angular/core';

type Operator = '+' | '-' | '*' | '/';

/**
 * Calculadora flotante basica, al estilo de la "Estandar" de Windows sin memoria, historial,
 * fracciones, potencias ni raices.
 *
 *   <app-calculator></app-calculator>
 *
 * Evalua de inmediato (125 + 75 x 2 = 400, como Windows), sin precedencia de operadores.
 *
 * EL TECLADO SOLO SE CAPTURA CON FOCO
 * El contenedor es enfocable: al hacerle click recibe el teclado y al hacer click fuera lo pierde.
 * Asi no hay listeners globales que interfieran con el resto de la pagina.
 */
@Component({
    selector: 'app-calculator',
    templateUrl: './calculator.component.html',
    styleUrls: ['./calculator.component.scss']
})
export class CalculatorComponent implements OnInit {

    readonly divideByZeroMessage = 'No se puede dividir entre cero';
    readonly operatorSymbols: Record<Operator, string> = { '+': '+', '-': '−', '*': '×', '/': '÷' };

    minimized = false;
    display = '0';
    expression = '';
    error = false;

    private accumulator: number | null = null;
    private pendingOp: Operator | null = null;
    /** El proximo digito reemplaza el display en vez de concatenarse. */
    private resetNext = false;

    ngOnInit(): void {
        // En pantallas chicas taparia contenido: arranca minimizada.
        this.minimized = window.innerWidth < 992;
    }

    get formattedDisplay(): string {
        if (this.error) return this.display;
        const [intPart, decPart] = this.display.split('.');
        const sign = intPart.startsWith('-') ? '-' : '';
        const digits = intPart.replace('-', '').replace(/\B(?=(\d{3})+(?!\d))/g, ',');
        return sign + digits + (decPart !== undefined ? '.' + decPart : '');
    }

    inputDigit(digit: string): void {
        if (this.error) this.clearAll();
        if (this.resetNext) {
            this.display = '0';
            this.resetNext = false;
        }
        if (this.display.replace(/[-.]/g, '').length >= 16) return;
        this.display = this.display === '0' ? digit : this.display === '-0' ? '-' + digit : this.display + digit;
    }

    inputDecimal(): void {
        if (this.error) this.clearAll();
        if (this.resetNext) {
            this.display = '0';
            this.resetNext = false;
        }
        if (!this.display.includes('.')) this.display += '.';
    }

    backspace(): void {
        if (this.error) return this.clearAll();
        if (this.resetNext) return;
        this.display = this.display.slice(0, -1);
        if (this.display === '' || this.display === '-') this.display = '0';
    }

    clearEntry(): void {
        if (this.error) return this.clearAll();
        this.display = '0';
        this.resetNext = false;
    }

    clearAll(): void {
        this.display = '0';
        this.expression = '';
        this.error = false;
        this.accumulator = null;
        this.pendingOp = null;
        this.resetNext = false;
    }

    toggleSign(): void {
        if (this.error || this.display === '0') return;
        this.display = this.display.startsWith('-') ? this.display.slice(1) : '-' + this.display;
    }

    percent(): void {
        if (this.error) return;
        const value = Number(this.display);
        const result = this.accumulator !== null && (this.pendingOp === '+' || this.pendingOp === '-')
            ? this.accumulator * value / 100
            : value / 100;
        this.display = this.format(result);
    }

    setOperator(op: Operator): void {
        if (this.error) return;
        if (this.accumulator !== null && this.pendingOp && !this.resetNext) {
            const result = this.compute(this.accumulator, Number(this.display), this.pendingOp);
            if (result === null) return;
            this.display = this.format(result);
        }
        this.accumulator = Number(this.display);
        this.pendingOp = op;
        this.expression = `${this.formattedDisplay} ${this.operatorSymbols[op]}`;
        this.resetNext = true;
    }

    equals(): void {
        if (this.error || this.accumulator === null || !this.pendingOp) return;
        const operand = Number(this.display);
        const expression = `${this.expression} ${this.formattedDisplay} =`;
        const result = this.compute(this.accumulator, operand, this.pendingOp);
        if (result === null) return;
        this.display = this.format(result);
        this.expression = expression;
        this.accumulator = null;
        this.pendingOp = null;
        this.resetNext = true;
    }

    onKey(event: KeyboardEvent): void {
        const key = event.key;
        if (/^\d$/.test(key)) this.inputDigit(key);
        else if (key === '.' || key === ',') this.inputDecimal();
        else if (key === '+' || key === '-' || key === '*' || key === '/') this.setOperator(key);
        else if (key === 'Enter' || key === '=') this.equals();
        else if (key === 'Backspace') this.backspace();
        else if (key === 'Escape') this.clearAll();
        else if (key === 'Delete') this.clearEntry();
        else if (key === '%') this.percent();
        // Espacio "clickearia" el ultimo boton enfocado.
        else if (key !== ' ') return;
        event.preventDefault();
    }

    private compute(a: number, b: number, op: Operator): number | null {
        if (op === '/' && b === 0) {
            this.display = this.divideByZeroMessage;
            this.expression = '';
            this.error = true;
            this.accumulator = null;
            this.pendingOp = null;
            return null;
        }
        switch (op) {
            case '+': return a + b;
            case '-': return a - b;
            case '*': return a * b;
            case '/': return a / b;
        }
    }

    /** Recorta el ruido de punto flotante (0.1 + 0.2) y evita notacion cientifica. */
    private format(value: number): string {
        const rounded = parseFloat(value.toPrecision(12));
        if (Object.is(rounded, -0)) return '0';
        return rounded.toLocaleString('en-US', { useGrouping: false, maximumFractionDigits: 10 });
    }
}
