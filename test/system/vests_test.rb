require "application_system_test_case"

class VestsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @account = accounts(:investment)

    # The offline ticker field, as on the trade form's tests.
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])

    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: 3.days.ago.to_date, price: BigDecimal("12.34"), currency: "USD")
    Security::Price.create!(security: security, date: 4.days.ago.to_date, price: BigDecimal("11.5"), currency: "USD")
  end

  test "a filled-in close follows the date once the field has been reformatted" do
    visit new_vest_path(account_id: @account.id)

    fill_in "Ticker symbol", with: "VCLOSE"
    fill_in "Vest date", with: 3.days.ago.to_date
    find_field("Vest date").send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    find_field("vest[price]").click
    find_field("vest[price]").send_keys(:tab)
    fill_in "Vest date", with: 4.days.ago.to_date
    find_field("Vest date").send_keys(:tab)

    assert_field "vest[price]", with: "11.5"
  end

  test "the vest form shows the vest-day close before the vest is saved, and keeps a typed price" do
    visit new_vest_path(account_id: @account.id)

    fill_in "Ticker symbol", with: "VCLOSE"
    fill_in "Vest date", with: 3.days.ago.to_date
    find_field("Vest date").send_keys(:tab)

    assert_field "vest[price]", with: "12.34"
    assert_text I18n.t("vests.form.price_found")

    fill_in "vest[price]", with: "12.75"
    fill_in "Vest date", with: 2.days.ago.to_date
    find_field("Vest date").send_keys(:tab)

    assert_field "vest[price]", with: "12.75"
  end

  test "picking another currency for the vest looks up the close in that currency" do
    euro = Security.create!(ticker: "VEURO", name: "Vest euro")
    Security::Price.create!(security: euro, date: 3.days.ago.to_date, price: BigDecimal("10.2"), currency: "EUR")
    visit new_vest_path(account_id: @account.id)

    fill_in "Ticker symbol", with: "VEURO"
    fill_in "Vest date", with: 3.days.ago.to_date
    find_field("Vest date").send_keys(:tab)
    assert_text I18n.t("vests.form.price_missing")

    find("select[name='vest[currency]']").find("option[value='EUR']").select_option

    assert_field "vest[price]", with: "10.2"
  end
end
