# An ESPP purchase keeps the numbers that decide how its later sale is taxed:
# the offering (grant) date and the market prices on that date and on the
# purchase date. The trade's own price is what the plan charged.
class AddEsppFieldsToTrades < ActiveRecord::Migration[8.1]
  def change
    add_column :trades, :espp_offering_date, :date
    add_column :trades, :espp_offering_price, :decimal, precision: 19, scale: 10
    add_column :trades, :espp_market_price, :decimal, precision: 19, scale: 10
  end
end
