# Records an employee stock purchase plan purchase, entered on one form, as one
# trade: the shares bought at the price the plan charged, paid from the
# account's cash, which holds the payroll contributions saved for it. The lot
# costs that price; the discount is a gain on the shares until they are sold,
# when it is taxed (IRS Publication 525), so no income is recorded here.
#
# The trade keeps the offering (grant) date and the market prices on that date
# and on the purchase date, which decide how a later sale is taxed, and is
# labelled ESPP, so it changes only on this form.
class Trade::EsppForm
  include ActiveModel::Model

  attr_accessor :account, :entry, :date, :ticker, :manual_ticker, :qty, :price,
                :offering_date, :offering_price, :market_price
  # Set when the market price is the close the form looked up, so the form
  # shown again after an error keeps following the date and ticker.
  attr_accessor :price_looked_up

  validates :date, :offering_date, presence: true
  validates :qty, :price, :offering_price, :market_price, numericality: { greater_than: 0 }
  validate :account_holds_investments
  validate :security_named, unless: :entry
  validate :market_price_at_least_price
  validate :offering_not_after_purchase
  validate :values_fit_columns

  # The form for a purchase already recorded, filled in from its trade.
  def self.from_entry(entry)
    trade = entry.trade
    new(entry: entry, account: entry.account, date: entry.date, qty: trade.qty, price: trade.price,
        offering_date: trade.espp_offering_date, offering_price: trade.espp_offering_price,
        market_price: trade.espp_market_price)
  end

  def persisted?
    entry&.persisted? || false
  end

  # A saved purchase keeps the currency it was recorded in, as a vest does. A
  # new one is in the account's.
  def currency
    entry&.currency || account&.currency
  end

  def purchase_date = cast_date(date)
  def offering_start = cast_date(offering_date)

  def total_paid
    stored(number(qty) * number(price))
  end

  # Nil without a market price, which an imported purchase can lack.
  def discount_per_share
    number(market_price) - number(price) if number(market_price).positive?
  end

  def discount_total
    stored(number(qty) * discount_per_share) if discount_per_share
  end

  def first_qualifying_sale_on
    return unless purchase_date && offering_start

    Trade.espp_first_qualifying_sale_on(offering_date: offering_start, purchase_date: purchase_date)
  end

  # The account's cash on the purchase date before this purchase, from its
  # synced balances: the payroll contributions saved for it. A saved purchase
  # is added back when the balance read is from its date or later, as it is
  # already in that cash. Nil before the account has a balance on or before
  # that date, and for a purchase in a currency the account no longer uses.
  def cash_before
    return unless account && purchase_date && currency == account.currency

    balance_date, cash = account.balances.where(currency: currency).where(date: ..purchase_date)
                                .order(date: :desc).pick(:date, :end_cash_balance)
    return if cash.nil?

    own = entry&.persisted? && entry.date_in_database <= balance_date ? entry.amount_in_database : 0
    cash + own
  end

  def cash_after
    cash_before&.-(total_paid)
  end

  def save
    return false unless valid?

    # The security is resolved in here, so a save that fails takes one it added
    # with it, as Trade::CreateForm does.
    Entry.transaction(requires_new: true) do
      entry&.lock!
      purchase = entry || new_purchase
      raise ActiveRecord::Rollback unless purchase

      purchase.assign_attributes(name: Trade.build_name("espp", number(qty), purchase.trade.security.ticker),
                                 date: purchase_date, amount: total_paid, currency: currency)
      purchase.trade.assign_attributes(
        qty: number(qty), price: number(price), fee: 0, currency: currency, investment_activity_label: Trade::ESPP_LABEL,
        espp_offering_date: offering_start, espp_offering_price: number(offering_price), espp_market_price: number(market_price)
      )
      purchase.vest_write = true
      purchase.save!
      purchase.lock_saved_attributes!
      purchase.mark_user_modified!
      @entry = purchase
    end
    return false if errors.any?

    account.sync_later
    EntryScheduledSyncJob.schedule_for(@entry)
    true
  rescue ActiveRecord::RecordInvalid => e
    errors.add(:base, e.record.errors.full_messages.to_sentence)
    false
  end

  private
    # Nil, with an error, when the ticker can't be read.
    def new_purchase
      security = Security::Resolver.from_form(ticker: ticker, manual_ticker: manual_ticker)
      return account.entries.new(entryable: Trade.new(security: security)) if security

      add_security_required
      nil
    end

    # BigDecimal, so "1.87oops" isn't read as 1.87; blank or unreadable is 0,
    # which the numericality checks refuse.
    def number(value)
      return value.to_d if value.is_a?(Numeric)

      BigDecimal(value.to_s.strip, exception: false) || 0.to_d
    end

    def cast_date(value)
      ActiveModel::Type::Date.new.cast(value)
    end

    def stored(amount)
      amount.round(Entry.columns_hash["amount"].scale)
    end

    def account_holds_investments
      errors.add(:base, I18n.t("espp_purchases.form.investment_account_required")) unless account&.investment?
    end

    def security_named
      add_security_required if ticker.blank? && manual_ticker.blank?
    end

    def add_security_required
      errors.add(:base, I18n.t("espp_purchases.form.security_required"))
    end

    def market_price_at_least_price
      return unless number(market_price).positive? && number(price).positive?

      errors.add(:market_price, I18n.t("espp_purchases.form.market_below_price")) if number(market_price) < number(price)
    end

    def offering_not_after_purchase
      return unless offering_start && purchase_date

      errors.add(:offering_date, I18n.t("espp_purchases.form.offering_after_purchase")) if offering_start > purchase_date
    end

    def values_fit_columns
      trade_values = { qty: qty, price: price, espp_offering_price: offering_price, espp_market_price: market_price }
      fits = trade_values.all? { |column, value| fits?(Trade, column, number(value)) } && fits?(Entry, :amount, total_paid)
      errors.add(:base, I18n.t("espp_purchases.form.too_large")) unless fits
    end

    def fits?(model, column, value)
      column = model.columns_hash[column.to_s]
      value.abs < BigDecimal(10)**(column.precision - column.scale)
    end
end
