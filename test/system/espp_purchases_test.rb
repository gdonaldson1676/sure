require "application_system_test_case"

class EsppPurchasesTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @account = accounts(:investment)

    # The offline ticker field, as on the trade form's tests.
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])

    @account.balances.delete_all
    @account.balances.create!(
      date: Date.new(2025, 3, 31), currency: @account.currency, balance: 500, cash_balance: 500,
      start_cash_balance: 500, start_non_cash_balance: 0, cash_inflows: 0, cash_outflows: 0,
      non_cash_inflows: 0, non_cash_outflows: 0, net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0
    )
  end

  test "an ESPP purchase shows its total, discount, qualifying date and cash after as typed, and saves" do
    visit account_path(@account, tab: "holdings")
    click_on "New activity"
    select I18n.t("trades.form.type_espp"), from: I18n.t("trades.form.type")

    assert_text I18n.t("espp_purchases.form.offering_date")

    fill_in I18n.t("espp_purchases.form.ticker"), with: "PL"
    fill_in I18n.t("espp_purchases.form.date"), with: Date.new(2025, 3, 31)
    fill_in I18n.t("espp_purchases.form.qty"), with: 100
    fill_in "espp_purchase[price]", with: "1.87"
    fill_in I18n.t("espp_purchases.form.offering_date"), with: Date.new(2024, 10, 1)
    fill_in "espp_purchase[offering_price]", with: "1.95"
    fill_in "espp_purchase[market_price]", with: "2.20"
    find_field("espp_purchase[market_price]").send_keys(:tab)

    assert_summary total_paid: "$187.00", discount_per_share: "$0.33", discount_total: "$33.00", cash_after: "$313.00"
    assert_selector "[data-espp-form-target='firstQualifyingSaleOn']", exact_text: I18n.l(Date.new(2026, 10, 2))

    click_button I18n.t("espp_purchases.form.create")

    assert_text I18n.t("espp_purchases.create.success")
    purchase = @account.entries.where(entryable_type: "Trade").order(:created_at).last
    assert purchase.trade.espp?
    assert_equal 100, purchase.trade.qty
  end

  test "an ESPP purchase's market price is the purchase-day close, and follows the date until typed" do
    security = Security.create!(ticker: "ECLOSE", name: "ESPP close")
    Security::Price.create!(security: security, date: Date.new(2025, 3, 31), price: BigDecimal("2.2"), currency: "USD")
    Security::Price.create!(security: security, date: Date.new(2025, 3, 28), price: BigDecimal("2.1"), currency: "USD")
    visit new_espp_purchase_path(account_id: @account.id)

    fill_in I18n.t("espp_purchases.form.ticker"), with: "ECLOSE"
    fill_in I18n.t("espp_purchases.form.date"), with: Date.new(2025, 3, 31)
    find_field(I18n.t("espp_purchases.form.date")).send_keys(:tab)
    assert_field "espp_purchase[market_price]", with: "2.2"
    assert_text I18n.t("espp_purchases.form.market_price_found")

    fill_in I18n.t("espp_purchases.form.date"), with: Date.new(2025, 3, 28)
    find_field(I18n.t("espp_purchases.form.date")).send_keys(:tab)
    assert_field "espp_purchase[market_price]", with: "2.1"

    fill_in "espp_purchase[market_price]", with: "2.25"
    fill_in I18n.t("espp_purchases.form.date"), with: Date.new(2025, 3, 31)
    find_field(I18n.t("espp_purchases.form.date")).send_keys(:tab)
    assert_field "espp_purchase[market_price]", with: "2.25"
  end

  test "a cash lookup that fails late doesn't clear the later date's cash" do
    visit new_espp_purchase_path(account_id: @account.id)
    assert_selector "[data-espp-form-target='cashAfter']", exact_text: "$500.00"

    # The first date's lookup stays out until the test fails it.
    execute_script <<~JS
      const realFetch = window.fetch;
      window.fetch = (url, options) =>
        String(url).includes("date=2025-04-01")
          ? new Promise((_, reject) => { window.failLookup = () => reject(new TypeError("offline")); })
          : realFetch(url, options);
    JS
    date = find_field(I18n.t("espp_purchases.form.date"))
    date.fill_in with: Date.new(2025, 4, 1)
    date.send_keys(:tab)
    assert_selector "[data-espp-form-target='cashAfter']", text: /\A\z/, visible: :all
    date.fill_in with: Date.new(2025, 3, 31)
    date.send_keys(:tab)
    assert_selector "[data-espp-form-target='cashAfter']", exact_text: "$500.00"

    evaluate_async_script "const done = arguments[0]; window.failLookup(); setTimeout(done, 100);"
    fill_in I18n.t("espp_purchases.form.qty"), with: 100
    fill_in "espp_purchase[price]", with: "1.87"

    assert_selector "[data-espp-form-target='cashAfter']", exact_text: "$313.00"
    # No market price yet, so no discount to show.
    assert_selector "[data-espp-form-target='discountPerShare']", text: /\A\z/, visible: :all
  end

  test "an ESPP purchase can't be relabelled from the activity list" do
    purchase = create_purchase

    visit account_path(@account, tab: "activity")

    within "turbo-frame##{ActionView::RecordIdentifier.dom_id(purchase)}" do
      assert_text I18n.t("transactions.activity_labels.espp")
      assert_no_selector "button[data-activity-label-quick-edit-target='badge']"
    end
  end

  test "opening an ESPP purchase from the activity list opens its form" do
    purchase = create_purchase

    visit account_path(@account, tab: "activity")
    click_on purchase.name

    assert_field "espp_purchase[qty]", with: "100"
    assert_equal BigDecimal("2.2"), find_field("espp_purchase[market_price]").value.to_d
  end

  private
    def create_purchase
      form = Trade::EsppForm.new(account: @account, manual_ticker: "PL", date: Date.new(2025, 3, 31), qty: "100", price: "1.87",
                                 offering_date: Date.new(2024, 10, 1), offering_price: "1.95", market_price: "2.20")
      assert form.save, form.errors.full_messages.to_sentence
      form.entry
    end

    def assert_summary(**figures)
      figures.each do |key, text|
        assert_selector "[data-espp-form-target='#{key.to_s.camelize(:lower)}']", exact_text: text
      end
    end
end
