import { Controller } from "@hotwired/stimulus";
import evaluateAmountExpression, {
  precisionFromStep,
} from "utils/evaluate_amount_expression";

// The ESPP form's total paid, discount, first qualifying sale date, and the
// account's cash after the purchase, worked out as Trade::EsppForm does so
// the user sees them before saving. The cash before the purchase comes from
// the server, as of the purchase date.
export default class extends Controller {
  static targets = [
    "totalPaid",
    "discountPerShare",
    "discountTotal",
    "firstQualifyingSaleOn",
    "cashAfter",
  ];
  static values = {
    currency: String,
    cashUrl: String,
    accountId: String,
    entryId: String,
  };

  connect() {
    this.refreshCash();
  }

  refresh() {
    const qty = this.#number("qty");
    const price = this.#amount("price");
    const market = this.#amount("market_price");
    const total = qty * price;

    this.totalPaidTarget.textContent = this.#money(total);
    // No discount to show until there is a market price.
    this.discountPerShareTarget.textContent =
      market > 0 ? this.#money(market - price) : "";
    this.discountTotalTarget.textContent =
      market > 0 ? this.#money(qty * (market - price)) : "";
    this.firstQualifyingSaleOnTarget.textContent = this.#qualifyingDate();
    this.cashAfterTarget.textContent =
      this.cashBefore == null ? "" : this.#money(this.cashBefore - total);
  }

  async refreshCash(event) {
    if (event && event.target.name !== "espp_purchase[date]") return;

    const date = this.#field("date")?.value;
    this.cashBefore = null;
    this.lookup = (this.lookup ?? 0) + 1;
    const lookup = this.lookup;
    if (date) {
      const params = new URLSearchParams({
        account_id: this.accountIdValue,
        date,
      });
      if (this.entryIdValue) params.set("entry_id", this.entryIdValue);
      let cash = null;
      try {
        const response = await fetch(`${this.cashUrlValue}?${params}`, {
          headers: { Accept: "application/json" },
        });
        if (response.ok) cash = (await response.json()).cash_before;
      } catch {
        cash = null;
      }
      // A later date, or a cleared one, wins, whether this lookup worked or not.
      if (lookup !== this.lookup) return;
      this.cashBefore = cash == null ? null : Number.parseFloat(cash);
    }
    this.refresh();
  }

  // The day after the later of two years from the offering and one year from
  // the purchase, as Trade.espp_first_qualifying_sale_on: Feb 29 plus whole
  // years lands on Feb 28.
  #qualifyingDate() {
    const offering = this.#date("offering_date");
    const purchase = this.#date("date");
    if (!offering || !purchase) return "";

    const later = [
      this.#addYears(offering, 2),
      this.#addYears(purchase, 1),
    ].reduce((a, b) => (a > b ? a : b));
    later.setUTCDate(later.getUTCDate() + 1);
    return later.toISOString().slice(0, 10);
  }

  #addYears(date, years) {
    const year = date.getUTCFullYear() + years;
    const month = date.getUTCMonth();
    const lastDay = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
    return new Date(
      Date.UTC(year, month, Math.min(date.getUTCDate(), lastDay)),
    );
  }

  #date(name) {
    const value = this.#field(name)?.value;
    if (!/^\d{4}-\d{2}-\d{2}$/.test(value ?? "")) return null;
    return new Date(`${value}T00:00:00Z`);
  }

  #number(name) {
    const value = Number.parseFloat(this.#field(name)?.value);
    return Number.isFinite(value) ? value : 0;
  }

  // A money field can hold a comma decimal or an expression ("200+20").
  #amount(name) {
    const input = this.#field(name);
    if (!input) return 0;
    const value = evaluateAmountExpression(input.value, {
      precision: precisionFromStep(input.step),
    });
    return Number.isFinite(value) ? value : 0;
  }

  #field(name) {
    return this.element.querySelector(`[name='espp_purchase[${name}]']`);
  }

  #money(value) {
    try {
      return new Intl.NumberFormat(undefined, {
        style: "currency",
        currency: this.currencyValue,
      }).format(value);
    } catch {
      return value.toFixed(2);
    }
  }
}
