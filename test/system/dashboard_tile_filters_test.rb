require "application_system_test_case"

class DashboardTileFiltersTest < ApplicationSystemTestCase
  include EntriesTestHelper

  test "unchecking a category in Outflows rescales it, and the filter can be undone" do
    user = users(:family_admin)
    taxes = user.family.categories.create!(name: "Vest taxes")
    create_transaction(account: user.family.accounts.first, name: "Withholding", amount: 90_000, category: taxes)
    create_transaction(account: user.family.accounts.first, name: "Lunch", amount: 100, category: categories(:food_and_drink))
    sign_in user

    within "#outflows-donut-section" do
      assert_selector "[data-category-id='#{taxes.id}']"
      click_button I18n.t("pages.dashboard.spending_trend.filter_categories_all")
      find("input[name='outflows_category_ids[]'][value='#{taxes.id}']").uncheck
      click_button I18n.t("pages.dashboard.spending_trend.apply")
    end

    within "#outflows-donut-section" do
      assert_no_selector "[data-category-id='#{taxes.id}']"
      assert_selector "[data-category-id='#{categories(:food_and_drink).id}']"
      click_button text: /\AFilter categories/
      find("input[name='outflows_category_ids[]'][value='#{taxes.id}']").check
      click_button I18n.t("pages.dashboard.spending_trend.apply")
      assert_selector "[data-category-id='#{taxes.id}']"
    end
  end
end
