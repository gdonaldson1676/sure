require "test_helper"

class Trade::EsppFormTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @account.balances.delete_all
  end

  test "a purchase is one trade at the price paid, labelled ESPP, with cash out equal to what was paid" do
    form = espp_form

    assert_difference -> { @account.entries.count }, 1 do
      assert form.save, form.errors.full_messages.to_sentence
    end

    entry = form.entry
    trade = entry.trade
    assert_equal Trade::ESPP_LABEL, trade.investment_activity_label
    assert_equal 100, trade.qty
    assert_equal BigDecimal("1.87"), trade.price
    assert_equal 0, trade.fee
    assert_equal 187, entry.amount, "the cash out is what the plan charged"
    assert_equal Date.new(2025, 3, 31), entry.date
    assert_equal Date.new(2024, 10, 1), trade.espp_offering_date
    assert_equal BigDecimal("1.95"), trade.espp_offering_price
    assert_equal BigDecimal("2.2"), trade.espp_market_price
  end

  test "the summary shows total paid, the discount, and the first qualifying sale date" do
    form = espp_form

    assert_equal 187, form.total_paid
    assert_equal BigDecimal("0.33"), form.discount_per_share
    assert_equal 33, form.discount_total
    assert_equal Date.new(2026, 10, 2), form.first_qualifying_sale_on
  end

  test "a purchase at the market price saves; one above it, a later offering, or a missing price is refused" do
    assert espp_form(market_price: "1.87").save

    above = espp_form(market_price: "1.80")
    assert_not above.save
    assert above.errors.key?(:market_price)

    later = espp_form(offering_date: Date.new(2025, 4, 1))
    assert_not later.save
    assert later.errors.key?(:offering_date)

    missing = espp_form(price: nil)
    assert_not missing.save
    assert missing.errors.key?(:price)
  end

  test "cash after is the account's cash on the purchase date less what was paid, and an edit doesn't count itself twice" do
    balance = cash_on(Date.new(2025, 3, 31), 500)
    assert_equal 313, espp_form.cash_after

    form = espp_form
    assert form.save
    # A sync after the save books the purchase into that day's cash.
    balance.update!(start_cash_balance: 313)

    assert_equal 313, Trade::EsppForm.from_entry(form.entry).cash_after
  end

  test "cash after is unknown before the account has any balance on or before the purchase date" do
    cash_on(Date.new(2025, 4, 1), 500)

    assert_nil espp_form.cash_after
  end

  test "editing a purchase updates its one trade" do
    form = espp_form
    assert form.save

    edit = Trade::EsppForm.from_entry(form.entry)
    edit.qty = "120"

    assert_no_difference -> { @account.entries.count } do
      assert edit.save, edit.errors.full_messages.to_sentence
    end
    assert_equal 120, form.entry.reload.trade.qty
    assert_equal BigDecimal("224.4"), form.entry.amount
  end

  test "the currency is always the account's" do
    form = espp_form
    assert form.save

    assert_equal @account.currency, form.entry.currency
    assert_equal @account.currency, form.entry.trade.currency
  end

  test "a purchase's date and amount change only through its form" do
    form = espp_form
    assert form.save
    entry = form.entry.reload

    assert_not entry.update(date: Date.new(2025, 4, 1))
    assert_includes entry.errors[:base], I18n.t("activerecord.errors.models.entry.attributes.base.espp_edited_on_its_screen")
    assert_not entry.reload.update(amount: 200)

    Entry.where(id: entry.id).bulk_update!({ date: Date.new(2025, 4, 1) })
    assert_equal Date.new(2025, 3, 31), entry.reload.date
  end

  private
    def espp_form(**attrs)
      Trade::EsppForm.new(**{
        account: @account, manual_ticker: "PL", date: Date.new(2025, 3, 31), qty: "100", price: "1.87",
        offering_date: Date.new(2024, 10, 1), offering_price: "1.95", market_price: "2.20"
      }.merge(attrs))
    end

    def cash_on(date, cash)
      @account.balances.create!(
        date: date, currency: @account.currency, balance: cash, cash_balance: cash,
        start_cash_balance: cash, start_non_cash_balance: 0, cash_inflows: 0, cash_outflows: 0,
        non_cash_inflows: 0, non_cash_outflows: 0, net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0
      )
    end
end
