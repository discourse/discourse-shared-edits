# frozen_string_literal: true

module ::DiscourseSharedEdits
  class RevisionController < ::ApplicationController
    requires_plugin PLUGIN_NAME

    requires_login
    before_action :load_post
    before_action :ensure_shared_edits_enabled_for_post, only: %i[latest commit revise]
    skip_before_action :preload_json, :check_xhr

    rescue_from StateValidator::UnexpectedBlankStateError do |e|
      Rails.logger.warn("[SharedEdits] Rejected blank update for post #{@post.id}: #{e.message}")
      render_error(Protocol::Errors::BLANK_STATE_REJECTED, :unprocessable_entity)
    end

    rescue_from StateValidator::InvalidUpdateError do |e|
      Rails.logger.warn("[SharedEdits] Invalid update payload for post #{@post.id}: #{e.message}")
      render_error(Protocol::Errors::INVALID_UPDATE, :bad_request)
    end

    rescue_from StateValidator::PostLengthExceededError do |e|
      render_error(
        Protocol::Errors::POST_LENGTH_EXCEEDED,
        :unprocessable_entity,
        message:
          I18n.t(
            "shared_edits.errors.post_length_exceeded",
            current: e.current_length,
            max: e.max_length,
          ),
      )
    end

    rescue_from StateValidator::BlockedWordsError do |e|
      render_error(Protocol::Errors::BLOCKED_WORDS, :unprocessable_entity, message: e.message)
    end

    rescue_from StateValidator::StateCorruptionError do |e|
      Rails.logger.warn("[SharedEdits] State corrupted for post #{@post.id}: #{e.message}")
      render_error(Protocol::Errors::NEEDS_RECOVERY_TEXT, :conflict)
    end

    rescue_from StateValidator::DocumentReplacedError do |e|
      render json: {
               error: Protocol::Errors::STATE_RECOVERED,
               document_version: e.document_version,
             },
             status: :conflict
    end

    rescue_from StateValidator::StateDivergedError do |e|
      render json: {
               error: Protocol::Errors::STATE_DIVERGED,
               missing_update: e.missing_update,
             },
             status: :conflict
    end

    rescue_from StateValidator::SharedEditsNotInitializedError do
      render_error(Protocol::Errors::NOT_INITIALIZED, :conflict)
    end

    def enable
      guardian.ensure_can_see!(@post)
      guardian.ensure_can_toggle_shared_edits!
      SharedEditRevision.toggle_shared_edits!(@post.id, true)
      render json: success_json
    end

    def disable
      guardian.ensure_can_see!(@post)
      guardian.ensure_can_toggle_shared_edits!

      if !SharedEditRevision.toggle_shared_edits!(@post.id, false)
        return render_error(Protocol::Errors::DISABLE_FAILED, :unprocessable_entity)
      end

      render json: success_json
    end

    def latest
      guardian.ensure_can_edit!(@post)

      revision = SharedEditRevision.where(post_id: @post.id).order("version desc").first
      raise Discourse::NotFound if revision.nil?
      if revision.raw.blank?
        raise StateValidator::StateCorruptionError, "Latest revision has empty state"
      end

      SharedEditRevision.mark_session_active!(@post.id)
      render json: {
               raw: DiscourseSharedEdits::Yjs.text_from_state(revision.raw),
               version: revision.version,
               document_version: revision.document_id,
               state: revision.raw,
               message_bus_last_id:
                 MessageBus.last_id(SharedEditRevision.message_bus_channel(@post.id)),
             }
    rescue MiniRacer::RuntimeError, MiniRacer::ParseError, ArgumentError => e
      raise StateValidator::StateCorruptionError, e.message
    end

    def commit
      guardian.ensure_can_edit!(@post)

      committed =
        SharedEditRevision.with_commit_lock(@post.id) { SharedEditRevision.commit!(@post.id) }
      return render_error(Protocol::Errors::COMMIT_FAILED, :unprocessable_entity) if committed.nil?

      render json: success_json
    end

    def revise
      params.require(:client_id)
      guardian.ensure_can_edit!(@post)

      client_id = params[:client_id]

      return recover_from_client_text(client_id) if params[:recovery_text].present?

      requested_document_version = params[:document_version]
      current_document_version = SharedEditRevision.current_document_version(@post.id)
      current_document_version ||= SharedEditRevision.ensure_document_version!(@post.id)
      if requested_document_version.nil? &&
           current_document_version == SharedEditRevision.legacy_document_id(@post.id)
        requested_document_version = current_document_version
      end
      if requested_document_version.to_s != current_document_version.to_s
        raise StateValidator::DocumentReplacedError.new(document_version: current_document_version)
      end

      if params[:cursor].is_a?(ActionController::Parameters)
        cursor = params[:cursor].permit(:start, :end, :direction).to_h.compact
      end
      if cursor.present? && !StateValidator.validate_cursor(cursor)[:valid]
        return render json: failed_json, status: :bad_request
      end

      awareness = params[:awareness]
      if awareness.present? && !StateValidator.validate_awareness(awareness)[:valid]
        return render json: failed_json, status: :bad_request
      end

      if params[:update].blank?
        return heartbeat(client_id) if ActiveModel::Type::Boolean.new.cast(params[:heartbeat])
        return render json: failed_json, status: :bad_request if awareness.blank? && cursor.blank?

        return publish_presence(client_id, current_document_version, cursor, awareness)
      end

      RateLimiter.new(current_user, "shared-edit-revise-#{@post.id}", 120, 1.minute).performed!

      DiscourseSharedEdits::Revise.call(
        post: @post,
        current_user: current_user,
        client_id: client_id,
        update: params[:update],
        cursor: cursor,
        awareness: awareness,
        allow_blank_state:
          guardian.can_toggle_shared_edits? &&
            ActiveModel::Type::Boolean.new.cast(params[:allow_blank_state]),
        state_vector: params[:state_vector],
        document_version: requested_document_version,
      ) do |result|
        on_success do
          response = { version: result[:version], update: result[:update] }
          response[:state_hash] = result[:state_hash] if result[:state_hash].present?
          render json: response
        end

        on_failure { render_error(Protocol::Errors::INVALID_UPDATE, :unprocessable_entity) }
      end
    end

    def health
      guardian.ensure_can_see!(@post)
      guardian.ensure_can_toggle_shared_edits!

      render json: StateValidator.health_check(@post.id)
    end

    def recover
      guardian.ensure_can_see!(@post)
      guardian.ensure_can_toggle_shared_edits!
      RateLimiter.new(
        current_user,
        "shared-edit-post-raw-recover-#{@post.id}",
        10,
        1.minute,
      ).performed!

      result =
        StateValidator.recover_from_post_raw(
          @post.id,
          force: ActiveModel::Type::Boolean.new.cast(params[:force]),
          skip_rate_limit: true,
        )
      return render json: result, status: :unprocessable_entity if !result[:success]

      publish_resync!(result[:new_version])
      render json: result
    end

    def reset
      guardian.ensure_can_see!(@post)
      guardian.ensure_can_toggle_shared_edits!
      RateLimiter.new(current_user, "shared-edit-reset-#{@post.id}", 10, 1.minute).performed!

      new_version = SharedEditRevision.reset_history!(@post.id)
      return render_error(Protocol::Errors::RESET_FAILED, :unprocessable_entity) if new_version.nil?

      publish_resync!(new_version)
      render json: { success: true, version: new_version }
    end

    private

    def load_post
      @post = Post.find(params[:post_id].to_i)
    end

    def ensure_shared_edits_enabled_for_post
      raise Discourse::NotFound if !@post.custom_fields[DiscourseSharedEdits::SHARED_EDITS_ENABLED]
    end

    def recover_from_client_text(client_id)
      ensure_valid_client_id!(client_id)
      RateLimiter.new(current_user, "shared-edit-recover-#{@post.id}", 20, 1.minute).performed!

      health = StateValidator.health_check(@post.id)
      if health[:state] == :initialized && health[:healthy]
        return render_error(Protocol::Errors::RECOVERY_NOT_NEEDED, :conflict)
      end

      recovery = StateValidator.recover_from_text(@post.id, params[:recovery_text])
      if !recovery[:success]
        return(
          render_error(
            Protocol::Errors::RECOVERY_FAILED,
            :unprocessable_entity,
            message: recovery[:message],
          )
        )
      end

      publish_resync!(recovery[:new_version])
      render json: {
               error: Protocol::Errors::STATE_RECOVERED_FROM_CLIENT,
               version: recovery[:new_version],
             }
    end

    def heartbeat(client_id)
      ensure_valid_client_id!(client_id)
      RateLimiter.new(current_user, "shared-edit-heartbeat-#{@post.id}", 10, 1.minute).performed!

      SharedEditRevision.mark_session_active!(@post.id)
      render json: success_json
    end

    def publish_presence(client_id, document_version, cursor, awareness)
      ensure_valid_client_id!(client_id)
      RateLimiter.new(current_user, "shared-edit-presence-#{@post.id}", 600, 1.minute).performed!

      message = {
        client_id: client_id,
        user_id: current_user.id,
        username: current_user.username,
        document_version: document_version,
      }
      message[:awareness] = awareness if awareness.present?
      message[:cursor] = cursor if cursor.present?

      SharedEditRevision.mark_session_active!(@post.id)
      publish!(message)
      render json: success_json
    end

    def publish_resync!(version)
      publish!(
        action: Protocol::MessageActions::RESYNC,
        replace: true,
        version: version,
        document_version: SharedEditRevision.current_document_version(@post.id),
      )
    end

    def publish!(message)
      @post.publish_message!(
        SharedEditRevision.message_bus_channel(@post.id),
        message,
        max_backlog_age: SharedEditRevision::MESSAGE_BUS_MAX_BACKLOG_AGE,
        max_backlog_size: SharedEditRevision::MESSAGE_BUS_MAX_BACKLOG_SIZE,
      )
    end

    def ensure_valid_client_id!(client_id)
      validation = StateValidator.validate_client_id(client_id)
      raise StateValidator::InvalidUpdateError, validation[:error] if !validation[:valid]
    end

    def render_error(code, status, message: I18n.t("shared_edits.errors.#{code}"))
      render json: { error: code, message: message }, status: status
    end
  end
end
