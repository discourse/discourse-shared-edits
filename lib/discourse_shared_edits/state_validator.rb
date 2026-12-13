# frozen_string_literal: true

module DiscourseSharedEdits
  module StateValidator
    SNAPSHOT_THRESHOLD_BYTES = 100.kilobytes
    RECOVERY_RATE_LIMIT_SECONDS = 30
    MAX_RECOVERY_ATTEMPTS_PER_HOUR = 10
    MAX_UPDATE_BYTES = 1.megabyte
    MAX_STATE_VECTOR_BYTES = 64.kilobytes
    MAX_CLIENT_ID_LENGTH = 255
    MAX_CURSOR_POSITION_BYTES = 2.kilobytes
    CURSOR_DIRECTIONS = %w[forward backward none].freeze

    StateCorruptionError = Class.new(StandardError)
    UnexpectedBlankStateError = Class.new(StandardError)
    InvalidUpdateError = Class.new(StandardError)
    BlockedWordsError = Class.new(StandardError)
    SharedEditsNotInitializedError = Class.new(StandardError)

    class PostLengthExceededError < StandardError
      attr_reader :current_length, :max_length

      def initialize(current_length:, max_length:)
        @current_length = current_length
        @max_length = max_length
        super("Post length #{current_length} exceeds maximum allowed #{max_length}")
      end
    end

    class DocumentReplacedError < StandardError
      attr_reader :document_version

      def initialize(document_version:)
        @document_version = document_version
        super("Collaborative document was replaced")
      end
    end

    class StateDivergedError < StandardError
      attr_reader :missing_update

      def initialize(message, missing_update:)
        @missing_update = missing_update
        super(message)
      end
    end

    class << self
      def validate_state(state_b64)
        return { valid: false, text: nil, error: "State is nil" } if state_b64.nil?
        return { valid: false, text: nil, error: "State is empty" } if state_b64.empty?

        begin
          decoded = Base64.strict_decode64(state_b64)
          return { valid: false, text: nil, error: "Decoded state is empty" } if decoded.empty?
        rescue ArgumentError => e
          return { valid: false, text: nil, error: "Invalid base64: #{e.message}" }
        end

        begin
          text = DiscourseSharedEdits::Yjs.text_from_state(state_b64)
          { valid: true, text: text, error: nil }
        rescue MiniRacer::RuntimeError, MiniRacer::ParseError => e
          { valid: false, text: nil, error: "Yjs extraction failed: #{e.message}" }
        rescue StandardError => e
          { valid: false, text: nil, error: "Unexpected error: #{e.message}" }
        end
      end

      def validate_update(update_b64)
        validate_payload(update_b64, "Update", MAX_UPDATE_BYTES)
      end

      def should_snapshot?(state_b64)
        return false if state_b64.blank?

        state_bytes = Base64.strict_decode64(state_b64).bytesize
        return false if state_bytes <= SNAPSHOT_THRESHOLD_BYTES

        text_bytes = DiscourseSharedEdits::Yjs.text_from_state(state_b64).to_s.bytesize
        state_bytes > [SNAPSHOT_THRESHOLD_BYTES, text_bytes * 2].max
      rescue ArgumentError, MiniRacer::RuntimeError, MiniRacer::ParseError
        false
      end

      def validate_awareness(awareness_b64)
        validate_payload(awareness_b64, "Awareness", SharedEditRevision::MAX_AWARENESS_BYTES)
      end

      def validate_cursor(cursor)
        return { valid: false, error: "Cursor must be an object" } if !cursor.is_a?(Hash)
        if cursor["start"].blank? && cursor["end"].blank?
          return { valid: false, error: "Cursor position is missing" }
        end

        %w[start end].each do |key|
          value = cursor[key]
          next if value.nil?
          return { valid: false, error: "Cursor #{key} must be a string" } if !value.is_a?(String)
          if value.bytesize > MAX_CURSOR_POSITION_BYTES
            return { valid: false, error: "Cursor #{key} is too large" }
          end
        end

        direction = cursor["direction"]
        if direction.present? && !CURSOR_DIRECTIONS.include?(direction)
          return { valid: false, error: "Cursor direction is invalid" }
        end

        { valid: true, error: nil }
      end

      def validate_state_vector(state_vector_b64)
        validate_payload(state_vector_b64, "State vector", MAX_STATE_VECTOR_BYTES)
      end

      def validate_client_id(client_id)
        return { valid: false, error: "Client ID is nil" } if client_id.nil?
        return { valid: false, error: "Client ID must be a string" } if !client_id.is_a?(String)
        return { valid: false, error: "Client ID is empty" } if client_id.empty?
        if client_id.bytesize > MAX_CLIENT_ID_LENGTH
          return { valid: false, error: "Client ID is too long" }
        end

        { valid: true, error: nil }
      end

      def validate_client_state_vector(server_state_b64, client_sv_b64)
        sv_validation = validate_state_vector(client_sv_b64)
        return sv_validation unless sv_validation[:valid]

        begin
          server_sv = DiscourseSharedEdits::Yjs.get_state_vector(server_state_b64)
          client_sv = Base64.strict_decode64(client_sv_b64).bytes

          result = DiscourseSharedEdits::Yjs.compare_state_vectors(client_sv, server_sv)

          if result[:valid]
            { valid: true }
          else
            missing_update =
              DiscourseSharedEdits::Yjs.get_missing_update(server_state_b64, client_sv)
            { valid: false, missing_update: missing_update }
          end
        rescue MiniRacer::RuntimeError, MiniRacer::ParseError => e
          { valid: false, error: "Yjs state vector comparison failed: #{e.message}" }
        rescue StandardError => e
          { valid: false, error: "Unexpected error: #{e.message}" }
        end
      end

      def health_check(post_id)
        report = { post_id: post_id, healthy: true, errors: [], warnings: [], state: nil }

        revisions = SharedEditRevision.where(post_id: post_id).order(:version).to_a

        if revisions.empty?
          report[:state] = :not_initialized
          return report
        end

        report[:state] = :initialized
        report[:revision_count] = revisions.length
        report[:version_range] = [revisions.first.version, revisions.last.version]

        expected_version = revisions.first.version
        version_gaps = []
        revisions.each do |rev|
          if rev.version != expected_version
            version_gaps << { expected: expected_version, got: rev.version }
          end
          expected_version = rev.version + 1
        end
        report[:version_gaps] = version_gaps if version_gaps.any?

        latest = revisions.last
        if latest.raw.present?
          validation = validate_state(latest.raw)
          if validation[:valid]
            report[:current_text] = validation[:text]
            report[:text_length] = validation[:text]&.length

            state_bytes = Base64.decode64(latest.raw).bytesize
            text_bytes = [validation[:text].to_s.bytesize, 1].max

            report[:state_size_bytes] = state_bytes
            report[:text_size_bytes] = text_bytes
            report[:bloat_ratio] = (state_bytes.to_f / text_bytes).round(2)

            if should_snapshot?(latest.raw)
              report[
                :warnings
              ] << "State is bloated (#{state_bytes} bytes) - snapshot will occur on next commit"
            end
          else
            report[:healthy] = false
            report[
              :errors
            ] << "Latest state (v#{latest.version}) is corrupted: #{validation[:error]}"
          end
        else
          report[:healthy] = false
          report[:errors] << "Latest revision has nil state"
        end

        report
      end

      def recover_from_post_raw(post_id, force: false, skip_rate_limit: false)
        post = Post.find_by(id: post_id)
        return { success: false, message: "Post not found" } if post.nil?

        if !skip_rate_limit && (rate_limited = rate_limit_recovery(post_id))
          return rate_limited
        end

        if !force && health_check(post_id)[:healthy]
          return { success: false, message: "State is healthy, use force: true to override" }
        end

        create_recovery_revision(
          post_id,
          post.raw,
          source: "post.raw",
          post_revision_id: SharedEditRevision.last_revision_id_for_post(post),
        )
      end

      def recover_from_text(post_id, text)
        return { success: false, message: "Post not found" } if !Post.exists?(post_id)

        ensure_allowed_text!(text)

        if (rate_limited = rate_limit_recovery(post_id))
          return rate_limited
        end

        create_recovery_revision(post_id, text, source: "client text")
      end

      def safe_apply_update(post_id, current_state, update, allow_blank_state: false)
        update_validation = validate_update(update)
        if !update_validation[:valid]
          Rails.logger.warn(
            "[SharedEdits] Invalid update for post #{post_id}: #{update_validation[:error]}",
          )
          raise InvalidUpdateError, "Invalid update: #{update_validation[:error]}"
        end

        previous_text =
          begin
            DiscourseSharedEdits::Yjs.text_from_state(current_state)
          rescue StandardError
            nil
          end

        result = DiscourseSharedEdits::Yjs.apply_update(current_state, update)

        state_validation = validate_state(result[:state])
        if !state_validation[:valid]
          Rails.logger.error(
            "[SharedEdits] State corruption after update for post #{post_id}: #{state_validation[:error]}",
          )
          raise StateCorruptionError, "State corrupted after update: #{state_validation[:error]}"
        end

        ensure_allowed_text!(
          result[:text],
          previous_text: previous_text,
          rich_text: result[:rich_text],
        )

        if result[:text].blank? && previous_text.present? && !allow_blank_state
          raise UnexpectedBlankStateError,
                "Blank update rejected because allow_blank_state flag not provided"
        end

        result
      end

      private

      def validate_payload(payload_b64, label, max_bytes)
        return { valid: false, error: "#{label} is nil" } if payload_b64.nil?
        return { valid: false, error: "#{label} is empty" } if payload_b64.empty?

        decoded = Base64.strict_decode64(payload_b64)
        return { valid: false, error: "Decoded #{label.downcase} is empty" } if decoded.empty?
        if decoded.bytesize > max_bytes
          return { valid: false, error: "#{label} payload too large (#{decoded.bytesize} bytes)" }
        end

        { valid: true, error: nil }
      rescue ArgumentError => e
        { valid: false, error: "Invalid base64: #{e.message}" }
      end

      def ensure_allowed_text!(text, previous_text: nil, rich_text: nil)
        length = text.to_s.length
        max_length = SiteSetting.max_post_length
        if length > max_length && length > previous_text.to_s.length
          raise PostLengthExceededError.new(current_length: length, max_length: max_length)
        end

        words =
          WordWatcher.new(TextCleaner.normalize_whitespaces("#{text}\n#{rich_text}")).should_block?
        return if words.blank?

        raise BlockedWordsError,
              I18n.t(
                "shared_edits.errors.blocked_words",
                count: words.size,
                words: words.join(", "),
              )
      end

      def rate_limit_recovery(post_id)
        result = check_recovery_rate_limit(post_id)
        return if result[:allowed]

        Rails.logger.warn(
          "[SharedEdits] Recovery rate limited for post #{post_id}: #{result[:message]}",
        )
        { success: false, message: result[:message] }
      end

      def create_recovery_revision(post_id, text, source:, post_revision_id: nil)
        SharedEditRevision.with_commit_lock(post_id) do
          SharedEditRevision.transaction do
            Post.where(id: post_id).lock.pick(:id)
            next_version = (SharedEditRevision.where(post_id: post_id).maximum(:version) || 0) + 1

            revision =
              SharedEditRevision.create!(
                post_id: post_id,
                client_id: "recovery",
                user_id: Discourse.system_user.id,
                version: next_version,
                revision: "",
                raw: DiscourseSharedEdits::Yjs.state_from_text(text)[:state],
                document_id: SecureRandom.uuid,
                post_revision_id: post_revision_id,
              )

            if !validate_state(revision.raw)[:valid]
              raise StateCorruptionError, "Recovery failed: new state is invalid"
            end

            Rails.logger.info("[SharedEdits] Recovered state for post #{post_id} from #{source}")
            {
              success: true,
              message: "State recovered from #{source}",
              new_version: revision.version,
            }
          end
        end
      rescue ActiveRecord::RecordInvalid, StateCorruptionError => e
        { success: false, message: e.message }
      end

      def check_recovery_rate_limit(post_id)
        cooldown_key = "shared_edits_recovery_cooldown_#{post_id}"
        counter_key = "shared_edits_recovery_count_#{post_id}"

        count = Discourse.redis.get(counter_key).to_i
        if count >= MAX_RECOVERY_ATTEMPTS_PER_HOUR
          ttl = Discourse.redis.ttl(counter_key)
          return(
            {
              allowed: false,
              message:
                "Too many recovery attempts (#{MAX_RECOVERY_ATTEMPTS_PER_HOUR}/hour). " \
                  "Please wait #{ttl} seconds.",
            }
          )
        end

        cooldown_acquired =
          Discourse.redis.set(cooldown_key, "1", ex: RECOVERY_RATE_LIMIT_SECONDS, nx: true)
        unless cooldown_acquired
          ttl = Discourse.redis.ttl(cooldown_key)
          return(
            {
              allowed: false,
              message: "Recovery rate limited. Please wait #{ttl} seconds before trying again.",
            }
          )
        end

        Discourse.redis.multi do |multi|
          multi.incr(counter_key)
          multi.expire(counter_key, 1.hour.to_i)
        end

        { allowed: true }
      end
    end
  end
end
