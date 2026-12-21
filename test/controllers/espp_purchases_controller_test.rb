require "test_helper"

class EsppPurchasesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
  end

  test "picking ESPP in the trade type list opens the ESPP form" do
    get new_trade_url(account_id: @account.id)
    assert_select "option[value=espp]"

    get new_trade_url(account_id: @account.id, type: "espp")
    assert_redirected_to new_espp_purchase_url(account_id: @account.id)

    get new_trade_url(account_id: accounts(:crypto).id)
    assert_select "option[value=espp]", count: 0
  end

  test "new, create, show, update and destroy an ESPP purchase" do
    get new_espp_purchase_url(account_id: @account.id)
    assert_response :success
    %w[date qty price offering_date offering_price market_price].each { |field| assert_select "[name='espp_purchase[#{field}]']" }

    assert_difference -> { @account.entries.count }, 1 do
      post espp_purchases_url(account_id: @account.id), params: { espp_purchase: espp_params }
    end
    assert_redirected_to account_url(@account)
    purchase = @account.entries.order(:created_at).last
    assert purchase.trade.espp?

    get trade_url(purchase)
    assert_redirected_to espp_purchase_url(purchase)

    get espp_purchase_url(purchase)
    assert_response :success
    assert_select "[name='espp_purchase[qty]'][value='100']"

    patch espp_purchase_url(purchase), params: { espp_purchase: espp_params.merge(qty: "120") }
    assert_redirected_to account_url(@account)
    assert_equal 120, purchase.reload.trade.qty

    assert_difference -> { @account.entries.count }, -1 do
      delete espp_purchase_url(purchase)
    end
  end

  test "a purchase with its market price below the price paid comes back with its errors" do
    assert_no_difference -> { @account.entries.count } do
      post espp_purchases_url(account_id: @account.id), params: { espp_purchase: espp_params.merge(market_price: "1.50") }
    end
    assert_response :unprocessable_entity
  end

  test "a purchase imported without its offering date and prices opens, to be filled in" do
    purchase = create_purchase
    purchase.trade.update_columns(espp_offering_date: nil, espp_offering_price: nil, espp_market_price: nil)

    get espp_purchase_url(purchase)

    assert_response :success
    assert_select "[data-espp-form-target='firstQualifyingSaleOn']", text: ""
    assert_select "[data-espp-form-target='discountPerShare']", text: ""
    assert_select "[data-espp-form-target='totalPaid']", text: "$187.00"
  end

  test "a user who can only read the account sees the purchase read-only, with no Save or Delete" do
    purchase = create_purchase
    AccountShare.create!(account: @account, user: users(:family_member), permission: "read_only", include_in_finances: true)
    sign_in users(:family_member)

    get espp_purchase_url(purchase)

    assert_response :success
    assert_select "form[action='#{espp_purchase_path(purchase)}'] fieldset[disabled]"
    assert_select "form[action='#{espp_purchase_path(purchase)}'] fieldset button[type=submit]", count: 0
    assert_select "form[action='#{espp_purchase_path(purchase)}'] input[name=_method][value=delete]", count: 0

    patch espp_purchase_url(purchase), params: { espp_purchase: espp_params.merge(qty: "120") }
    assert_equal 100, purchase.reload.trade.qty
  end

  test "the cash lookup reads the account's cash on the purchase date, before the purchase" do
    @account.balances.delete_all
    @account.balances.create!(
      date: Date.new(2025, 3, 31), currency: @account.currency, balance: 500, cash_balance: 500,
      start_cash_balance: 500, start_non_cash_balance: 0, cash_inflows: 0, cash_outflows: 0,
      non_cash_inflows: 0, non_cash_outflows: 0, net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0
    )

    get cash_espp_purchases_url(account_id: @account.id, date: "2025-03-31")
    assert_equal "500.0", response.parsed_body["cash_before"]

    get cash_espp_purchases_url(account_id: @account.id, date: "2025-03-30")
    assert_nil response.parsed_body["cash_before"]
  end

  test "the cash lookup only reads the user's own accounts" do
    foreign = families(:empty).accounts.create!(name: "Foreign", currency: "USD", balance: 0, accountable: Investment.new, owner: users(:empty))

    get cash_espp_purchases_url(account_id: foreign.id, date: Date.current)
    assert_response :not_found
  end

  test "the trade screen can't move a purchase's date" do
    purchase = create_purchase

    patch trade_url(purchase), params: { entry: { date: "2025-04-01" } }
    assert_equal Date.new(2025, 3, 31), purchase.reload.date
  end

  test "a trade that is not an ESPP purchase has no ESPP screen" do
    get espp_purchase_url(entries(:trade))

    assert_response :not_found
  end

  private
    def espp_params
      { manual_ticker: "PL", date: "2025-03-31", qty: "100", price: "1.87",
        offering_date: "2024-10-01", offering_price: "1.95", market_price: "2.20" }
    end

    def create_purchase
      form = Trade::EsppForm.new(account: @account, **espp_params)
      assert form.save, form.errors.full_messages.to_sentence
      form.entry
    end
end
