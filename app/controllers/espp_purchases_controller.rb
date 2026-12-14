# One screen for an ESPP purchase (Trade::EsppForm). Opening the purchase's
# trade lands here.
class EsppPurchasesController < ApplicationController
  before_action :set_purchase, only: %i[show update destroy]

  helper_method :can_edit_purchase?

  def new
    @account = accessible_accounts.find(params[:account_id])
    @form = Trade::EsppForm.new(account: @account, date: Date.current)
  end

  def create
    @account = accessible_accounts.find(params[:account_id])
    return unless require_account_permission!(@account)

    @form = Trade::EsppForm.new(account: @account, **purchase_params.to_h.symbolize_keys)

    if @form.save
      flash[:notice] = t(".success")
      respond_to do |format|
        format.html { redirect_back_or_to account_path(@account) }
        format.turbo_stream { stream_redirect_back_or_to account_path(@account) }
      end
    else
      render :new, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def show
    @form = Trade::EsppForm.from_entry(@entry)
  end

  # The account's cash on the purchase date, before the purchase, which the
  # form shows as the cash left after it.
  def cash
    account = accessible_accounts.find(params[:account_id])
    entry = account.entries.find_by(id: params[:entry_id]) if params[:entry_id].present?
    form = Trade::EsppForm.new(account: account, entry: entry, date: params[:date])

    render json: { cash_before: form.cash_before&.to_s("F") }
  end

  def update
    return unless require_account_permission!(@entry.account)

    @form = Trade::EsppForm.from_entry(@entry)
    @form.assign_attributes(**purchase_params.except(:ticker, :manual_ticker).to_h.symbolize_keys)

    if @form.save
      respond_to do |format|
        format.html { redirect_back_or_to account_path(@entry.account), notice: t(".success") }
        format.turbo_stream { stream_redirect_back_or_to account_path(@entry.account), notice: t(".success") }
      end
    else
      render :show, status: :unprocessable_entity, formats: [ :html ]
    end
  end

  def destroy
    return unless require_account_permission!(@entry.account)

    @entry.destroy!
    @entry.sync_account_later

    redirect_back_or_to account_path(@entry.account), notice: t(".success")
  end

  private
    def set_purchase
      @entry = Current.family.entries
                 .joins(:account)
                 .merge(Account.accessible_by(Current.user))
                 .find(params[:id])
      raise ActiveRecord::RecordNotFound unless @entry.trade? && @entry.trade.espp?
    end

    def can_edit_purchase?
      @entry.account.permission_for(Current.user).in?([ :owner, :full_control ])
    end

    def purchase_params
      params.require(:espp_purchase).permit(:date, :ticker, :manual_ticker, :qty, :price, :offering_date, :offering_price, :market_price, :price_looked_up)
    end
end
