# frozen_string_literal: true

class RecipientsController < ApplicationController
  before_action :require_authentication
  before_action :prevent_delivered_actions,
                only: [ :new, :create, :edit, :update, :destroy, :resend_invite, :request_key_update ]
  before_action :set_recipient, only: [ :show, :edit, :update, :destroy, :resend_invite, :request_key_update ]

  # GET /recipients
  def index
    @recipients = current_user.recipients.includes(:recipient_key).order(created_at: :desc)
  end

  # GET /recipients/new
  def new
    @recipient = current_user.recipients.build
  end

  # POST /recipients
  def create
    @recipient = current_user.recipients.build(recipient_params)

    if @recipient.save
      # Generate invite token and send email
      raw_token = @recipient.generate_invite_token!
      RecipientMailer.invite(@recipient, raw_token).deliver_later

      AuditLog.log(
        action: "recipient_invited",
        user: current_user,
        metadata: { recipient_id: @recipient.id },
        request: request
      )

      AuditLog.log(
        action: "recipient_invite_sent",
        user: current_user,
        actor_type: "system",
        metadata: { recipient_id: @recipient.id },
        request: request
      )

      flash[:notice] = "Invite sent to #{@recipient.email}."
      redirect_to recipients_path
    else
      flash.now[:alert] = "Please correct the errors below."
      render :new, status: :unprocessable_entity
    end
  end

  # GET /recipients/:id
  def show
  end

  # GET /recipients/:id/edit
  def edit
  end

  # PATCH/PUT /recipients/:id
  # A change of address forgets the links sent to the old one
  # (Recipient#forget_sent_links). A recipient who has not accepted yet gets
  # a new invite at the new address; one who was asked to update their key
  # is asked again by the author, when they expect it.
  def update
    if @recipient.update(recipient_params)
      flash[:notice] = "Recipient updated."

      if @recipient.saved_change_to_email?
        AuditLog.log(
          action: "recipient_email_changed",
          user: current_user,
          metadata: { recipient_id: @recipient.id },
          request: request
        )

        if @recipient.invited?
          send_invite
          flash[:notice] += " A new invite was sent to #{@recipient.email}; " \
                            "the link sent to the previous address no longer works."
        elsif @recipient.saved_change_to_key_update_token_digest?
          flash[:notice] += " The key update link sent to the previous address no longer works."
        end
      end

      redirect_to recipients_path
    else
      flash.now[:alert] = "Please correct the errors below."
      render :edit, status: :unprocessable_entity
    end
  end

  # DELETE /recipients/:id
  def destroy
    email = @recipient.email
    @recipient.destroy!

    flash[:notice] = "Recipient #{email} has been removed."
    redirect_to recipients_path
  end

  # POST /recipients/:id/resend_invite
  def resend_invite
    unless @recipient.invited?
      flash[:alert] = "This recipient has already accepted their invite."
      redirect_to recipients_path
      return
    end

    send_invite

    flash[:notice] = "Invite resent to #{@recipient.email}."
    redirect_to recipients_path
  end

  # POST /recipients/:id/request_key_update
  # Emails a recipient with an older key a one-time link to move to the
  # current one. Only on the author's request: an email that asks for a
  # passphrase looks like phishing unless the recipient expects it. A new
  # link replaces the previous one.
  def request_key_update
    unless @recipient.needs_key_update?
      flash[:alert] = "#{@recipient.display_name} does not need to update their key."
      redirect_back_or_to recipients_path
      return
    end

    raw_token = @recipient.generate_key_update_token!
    RecipientMailer.key_update_request(@recipient, raw_token).deliver_later

    AuditLog.log(
      action: "recipient_key_update_requested",
      user: current_user,
      metadata: { recipient_id: @recipient.id },
      request: request
    )

    flash[:notice] = "We emailed #{@recipient.email} a link to update their key. " \
                     "It expires in #{AppConfig.key_update_token_ttl_days} days."
    redirect_back_or_to recipients_path
  end

  private

  # A new invite link, which replaces the previous one, emailed to the
  # recipient's current address.
  def send_invite
    raw_token = @recipient.generate_invite_token!
    RecipientMailer.invite(@recipient, raw_token).deliver_later

    AuditLog.log(
      action: "recipient_invite_sent",
      user: current_user,
      actor_type: "system",
      metadata: { recipient_id: @recipient.id },
      request: request
    )
  end

  def set_recipient
    @recipient = current_user.recipients.find(params[:id])
  end

  def recipient_params
    params.require(:recipient).permit(:email, :name)
  end
end
