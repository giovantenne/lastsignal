# frozen_string_literal: true

class RecipientsController < ApplicationController
  include SecurityNotices

  # How long the author waits before sending a recipient another invite or
  # key update link. Each new link replaces the previous one, which the
  # recipient may be about to use, and every request is an email to them.
  SEND_COOLDOWN = 10.minutes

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
    # Other errors first: the limit is shown only for a recipient that would
    # otherwise be saved and invited.
    refuse_invite_over_daily_limit if @recipient.valid?

    if @recipient.errors.empty? && @recipient.save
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
    @recipient.assign_attributes(recipient_params)
    # Compared as the model will store it (Recipient#normalize_email).
    new_address = @recipient.email&.downcase&.strip != @recipient.email_in_database
    refuse_invite_over_daily_limit if @recipient.invited? && new_address && @recipient.valid?

    if @recipient.errors.empty? && @recipient.save
      flash[:notice] = "Recipient updated."

      if @recipient.saved_change_to_email?
        AuditLog.log(
          action: "recipient_email_changed",
          user: current_user,
          metadata: { recipient_id: @recipient.id },
          request: request
        )
        # Named as the author knew the recipient, before this edit.
        send_security_notice([ { kind: "recipient_email_changed", recipient_name: @recipient.name_before_last_save.presence } ])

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
    recipient_id = @recipient.id
    @recipient.destroy!

    AuditLog.log(
      action: "recipient_removed",
      user: current_user,
      actor_type: "user",
      metadata: { recipient_id: recipient_id },
      request: request
    )
    send_security_notice([ { kind: "recipient_removed", recipient_name: @recipient.name.presence } ])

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

    # The daily limit first: waiting a few minutes would not help.
    if recipient_emails_over_daily_limit?
      flash[:alert] = recipient_emails_limit_message
      redirect_to recipients_path
      return
    end

    if sent_recently?(@recipient.invite_sent_at)
      flash[:alert] = "An invite was sent to #{@recipient.email} #{time_since(@recipient.invite_sent_at)} ago. " \
                      "You can send another in a few minutes."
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
  # link replaces the previous one, so not within SEND_COOLDOWN of it.
  def request_key_update
    unless @recipient.needs_key_update?
      flash[:alert] = "#{@recipient.display_name} does not need to update their key."
      redirect_back_or_to recipients_path
      return
    end

    # The daily limit first: waiting a few minutes would not help.
    if recipient_emails_over_daily_limit?
      flash[:alert] = recipient_emails_limit_message
      redirect_back_or_to recipients_path
      return
    end

    if sent_recently?(@recipient.key_update_sent_at)
      flash[:alert] = "A key update link was sent to #{@recipient.email} #{time_since(@recipient.key_update_sent_at)} ago. " \
                      "You can ask again in a few minutes."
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

  # Every email to a recipient is logged as it is sent: invites (create,
  # send_invite) and key update requests. An account that has sent as many
  # as it may in 24 hours sends no more until the oldest of them is a day
  # old: deleting and adding recipients again, changing an address back and
  # forth, or asking again and again, would otherwise email any number of
  # addresses.
  RECIPIENT_EMAIL_ACTIONS = %w[recipient_invite_sent recipient_key_update_requested].freeze

  def recipient_emails_over_daily_limit?
    AuditLog.where(user: current_user, action: RECIPIENT_EMAIL_ACTIONS, created_at: 24.hours.ago..).count >=
      AppConfig.recipient_emails_per_user_per_day
  end

  def recipient_emails_limit_message
    "This account has emailed recipients #{AppConfig.recipient_emails_per_user_per_day} times in the last 24 hours " \
      "(invites and key update requests), the most it may. Try again tomorrow."
  end

  def refuse_invite_over_daily_limit
    @recipient.errors.add(:base, recipient_emails_limit_message) if recipient_emails_over_daily_limit?
  end

  def sent_recently?(sent_at)
    sent_at.present? && sent_at > SEND_COOLDOWN.ago
  end

  def time_since(sent_at)
    helpers.time_ago_in_words(sent_at)
  end

  def set_recipient
    @recipient = current_user.recipients.find(params[:id])
  end

  def recipient_params
    params.require(:recipient).permit(:email, :name, :locale)
  end
end
