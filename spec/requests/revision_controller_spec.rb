# frozen_string_literal: true

RSpec.describe DiscourseSharedEdits::RevisionController do
  fab!(:user)
  fab!(:tl4_user) { Fabricate(:user, trust_level: TrustLevel[4], refresh_auto_groups: true) }
  fab!(:post1) { Fabricate(:post, user: user, raw: "Hello World, testing shared edits") }
  fab!(:admin)
  fab!(:group)
  fab!(:private_category) { Fabricate(:private_category, group: group) }
  fab!(:private_post) { Fabricate(:post, topic: Fabricate(:topic, category: private_category)) }

  def put_revision(post, params:)
    put "/shared_edits/p/#{post.id}",
        params: { document_version: SharedEditRevision.current_document_version(post.id) }.merge(
          params,
        )
  end

  def latest_state_for(post)
    SharedEditRevision.where(post_id: post.id).order("version desc").limit(1).pluck(:raw).first
  end

  def revise_as(user, post, text)
    SharedEditRevision.revise!(
      post_id: post.id,
      user_id: user.id,
      client_id: "test",
      update: DiscourseSharedEdits::Yjs.update_from_state(latest_state_for(post), text),
      document_version: SharedEditRevision.current_document_version(post.id),
    )
  end

  def corrupt_state!(post)
    SharedEditRevision
      .where(post_id: post.id)
      .order(version: :desc)
      .first
      .update_column(:raw, Base64.strict_encode64("corrupted data"))
  end

  describe "#enable" do
    context "when admin" do
      before { sign_in admin }

      it "returns 404 when plugin is disabled" do
        SiteSetting.shared_edits_enabled = false
        put "/shared_edits/p/#{post1.id}/enable"
        expect(response.status).to eq(404)
      end

      it "enables shared edits on a post" do
        put "/shared_edits/p/#{post1.id}/enable"
        expect(response.status).to eq(200)

        post1.reload
        expect(post1.custom_fields[DiscourseSharedEdits::SHARED_EDITS_ENABLED]).to eq(true)
      end
    end

    context "when regular user" do
      before { sign_in user }

      it "returns 403" do
        put "/shared_edits/p/#{post1.id}/enable"
        expect(response.status).to eq(403)
      end
    end

    context "when anonymous" do
      it "returns 403" do
        put "/shared_edits/p/#{post1.id}/enable"
        expect(response.status).to eq(403)
      end
    end
  end

  describe "restricted category authorization" do
    before { sign_in tl4_user }

    it "returns 403 for enable on a post in a restricted category" do
      put "/shared_edits/p/#{private_post.id}/enable"
      expect(response.status).to eq(403)
    end

    it "returns 403 for disable on a post in a restricted category" do
      put "/shared_edits/p/#{private_post.id}/disable"
      expect(response.status).to eq(403)
    end

    it "returns 403 for health on a post in a restricted category" do
      get "/shared_edits/p/#{private_post.id}/health"
      expect(response.status).to eq(403)
    end

    it "returns 403 for recover on a post in a restricted category" do
      post "/shared_edits/p/#{private_post.id}/recover"
      expect(response.status).to eq(403)
    end

    it "returns 403 for reset on a post in a restricted category" do
      post "/shared_edits/p/#{private_post.id}/reset"
      expect(response.status).to eq(403)
    end
  end

  describe "#disable" do
    context "when admin" do
      before { sign_in admin }

      it "disables shared edits on a post" do
        SharedEditRevision.toggle_shared_edits!(post1.id, true)

        put "/shared_edits/p/#{post1.id}/disable"
        expect(response.status).to eq(200)

        post1.reload
        expect(post1.custom_fields[DiscourseSharedEdits::SHARED_EDITS_ENABLED]).to be_nil
      end

      it "does not disable shared edits when pending changes cannot be committed" do
        SharedEditRevision.toggle_shared_edits!(post1.id, true)
        revise_as(user, post1, "pending change")

        revision_count = SharedEditRevision.where(post_id: post1.id).count
        post1.topic.update!(closed: true)

        put "/shared_edits/p/#{post1.id}/disable"

        expect(response.status).to eq(422)
        expect(response.parsed_body["error"]).to eq(
          DiscourseSharedEdits::Protocol::Errors::DISABLE_FAILED,
        )

        post1.reload
        expect(post1.custom_fields[DiscourseSharedEdits::SHARED_EDITS_ENABLED]).to eq(true)
        expect(SharedEditRevision.where(post_id: post1.id).count).to eq(revision_count)
      end
    end

    context "when regular user" do
      before { sign_in user }

      it "returns 403" do
        put "/shared_edits/p/#{post1.id}/disable"
        expect(response.status).to eq(403)
      end
    end
  end

  describe "#latest" do
    before do
      sign_in admin
      SharedEditRevision.toggle_shared_edits!(post1.id, true)
    end

    it "returns the latest version" do
      new_text = "1234" + post1.raw[4..]
      latest_state = latest_state_for(post1)

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update: DiscourseSharedEdits::Yjs.update_from_state(latest_state, new_text),
                   }

      get "/shared_edits/p/#{post1.id}"
      expect(response.status).to eq(200)

      expect(response.parsed_body).to include(
        "version" => 2,
        "state" => latest_state_for(post1),
        "document_version" => SharedEditRevision.current_document_version(post1.id),
        "message_bus_last_id" => MessageBus.last_id("/shared_edits/#{post1.id}"),
      )
      expect(response.parsed_body["raw"]).to start_with("1234")
    end

    it "returns 403 when the user cannot edit the post" do
      sign_in(Fabricate(:user))

      get "/shared_edits/p/#{post1.id}"
      expect(response.status).to eq(403)
    end

    it "reports corrupted state without changing revision history" do
      revision = SharedEditRevision.where(post_id: post1.id).order(version: :desc).first
      corrupted_state = Base64.strict_encode64("corrupted state")
      revision.update_column(:raw, corrupted_state)

      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") { get "/shared_edits/p/#{post1.id}" }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::NEEDS_RECOVERY_TEXT,
      )
      expect(revision.reload.raw).to eq(corrupted_state)
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(1)
      expect(messages).to be_empty
    end

    it "returns 404 when no revisions exist" do
      SharedEditRevision.where(post_id: post1.id).delete_all

      get "/shared_edits/p/#{post1.id}"
      expect(response.status).to eq(404)
    end

    it "returns 404 for non-existent post" do
      get "/shared_edits/p/999999"
      expect(response.status).to eq(404)
    end

    it "allows client to subscribe without missing messages using message_bus_last_id" do
      get "/shared_edits/p/#{post1.id}"
      last_id_at_fetch = response.parsed_body["message_bus_last_id"]

      new_text = "Edit made after fetch but before subscribe"
      latest_state = latest_state_for(post1)

      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") do
          put_revision post1,
                       params: {
                         client_id: "other_client",
                         update:
                           DiscourseSharedEdits::Yjs.update_from_state(latest_state, new_text),
                       }
        end

      expect(messages.length).to eq(1)

      backlog = MessageBus.backlog("/shared_edits/#{post1.id}", last_id_at_fetch)

      expect(backlog.length).to eq(1)
      expect(backlog.first.data["version"]).to eq(2)
    end
  end

  describe "#commit" do
    before { sign_in admin }

    it "commits pending changes to the post" do
      SharedEditRevision.toggle_shared_edits!(post1.id, true)
      new_text = "committed content " + post1.raw
      revise_as(user, post1, new_text)

      put "/shared_edits/p/#{post1.id}/commit"
      expect(response.status).to eq(200)

      post1.reload
      expect(post1.raw).to eq(new_text)
    end

    it "returns 403 when the user cannot edit the post" do
      SharedEditRevision.toggle_shared_edits!(post1.id, true)
      sign_in(Fabricate(:user))

      put "/shared_edits/p/#{post1.id}/commit"
      expect(response.status).to eq(403)
    end

    it "returns 404 when shared edits are not enabled on the post" do
      put "/shared_edits/p/#{post1.id}/commit"
      expect(response.status).to eq(404)
    end

    it "returns an error when commit cannot be applied to a closed topic" do
      SharedEditRevision.toggle_shared_edits!(post1.id, true)
      original_raw = post1.raw
      revise_as(user, post1, "pending shared edit on closed topic")

      post1.topic.update!(closed: true)

      put "/shared_edits/p/#{post1.id}/commit"

      expect(response.status).to eq(422)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::COMMIT_FAILED,
      )
      post1.reload
      expect(post1.raw).to eq(original_raw)
    end
  end

  describe "#revise" do
    before do
      sign_in admin
      SharedEditRevision.toggle_shared_edits!(post1.id, true)
    end

    it "applies an update and returns its version, update and state hash" do
      latest_state = latest_state_for(post1)
      update = DiscourseSharedEdits::Yjs.update_from_state(latest_state, "Updated content")
      state_vector =
        Base64.strict_encode64(DiscourseSharedEdits::Yjs.get_state_vector(latest_state).pack("C*"))

      put_revision post1, params: { client_id: "abc", update: update, state_vector: state_vector }

      expect(response.status).to eq(200)
      expect(response.parsed_body).to eq(
        "version" => 2,
        "update" => update,
        "state_hash" => DiscourseSharedEdits::Yjs.compute_state_hash(latest_state_for(post1)),
      )
    end

    it "rejects updates that would exceed the maximum post length" do
      SiteSetting.max_post_length = post1.raw.length + 5

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update:
                       DiscourseSharedEdits::Yjs.update_from_state(
                         latest_state_for(post1),
                         "#{post1.raw} way too long",
                       ),
                   }

      expect(response.status).to eq(422)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::POST_LENGTH_EXCEEDED,
      )
    end

    it "rejects updates that contain a blocked word" do
      Fabricate(:watched_word, word: "forbidden")
      latest_state = latest_state_for(post1)

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update:
                       DiscourseSharedEdits::Yjs.update_from_state(
                         latest_state,
                         "#{post1.raw} forbidden",
                       ),
                   }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::BLOCKED_WORDS,
      )
      expect(response.parsed_body["message"]).to include("forbidden")
      expect(latest_state_for(post1)).to eq(latest_state)
    end

    it "rejects blocked phrases written with non-breaking spaces" do
      Fabricate(:watched_word, word: "free money")

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update:
                       DiscourseSharedEdits::Yjs.update_from_state(
                         latest_state_for(post1),
                         "#{post1.raw} free\u00A0money",
                       ),
                   }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::BLOCKED_WORDS,
      )
    end

    it "rejects blocked words added only to the rich editor document" do
      Fabricate(:watched_word, word: "forbidden")

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update:
                       SharedEditsSpecHelpers.rich_update_from_state(
                         latest_state_for(post1),
                         "forbidden",
                       ),
                   }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::BLOCKED_WORDS,
      )
    end

    it "allows blanking a post when allow flag is provided" do
      latest_state = latest_state_for(post1)
      blank_update = DiscourseSharedEdits::Yjs.update_from_state(latest_state, "")

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update: blank_update,
                     allow_blank_state: true,
                   }

      expect(response.status).to eq(200)
      expect(response.parsed_body["version"]).to eq(2)
    end

    it "ignores allow_blank_state from non-privileged users" do
      post_author = Fabricate(:user, refresh_auto_groups: true)
      author_post = Fabricate(:post, user: post_author, raw: "Hello World, testing shared edits")
      SharedEditRevision.toggle_shared_edits!(author_post.id, true)
      sign_in(post_author)

      latest_state =
        SharedEditRevision
          .where(post_id: author_post.id)
          .order("version desc")
          .limit(1)
          .pluck(:raw)
          .first
      blank_update = DiscourseSharedEdits::Yjs.update_from_state(latest_state, "")

      put_revision author_post,
                   params: {
                     client_id: "abc",
                     update: blank_update,
                     allow_blank_state: true,
                   }

      expect(response.status).to eq(422)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::BLANK_STATE_REJECTED,
      )
    end

    it "requires client_id parameter" do
      put_revision post1, params: { update: "test" }
      expect(response.status).to eq(400)
    end

    it "rejects oversized client_id values" do
      latest_state = latest_state_for(post1)
      oversized_client_id = "a" * 256

      put_revision post1,
                   params: {
                     client_id: oversized_client_id,
                     update:
                       DiscourseSharedEdits::Yjs.update_from_state(latest_state, "Updated content"),
                   }

      expect(response.status).to eq(400)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::INVALID_UPDATE,
      )
    end

    it "rejects oversized client_id for awareness-only updates" do
      oversized_client_id = "a" * 256

      put_revision post1,
                   params: {
                     client_id: oversized_client_id,
                     awareness: Base64.strict_encode64("awareness_data"),
                   }

      expect(response.status).to eq(400)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::INVALID_UPDATE,
      )
    end

    it "accepts a legacy client while repairing a missing server document version" do
      SharedEditRevision.where(post_id: post1.id).update_all(document_id: nil)
      update = DiscourseSharedEdits::Yjs.update_from_state(latest_state_for(post1), "legacy edit")

      put_revision post1, params: { client_id: "legacy-client", update: update }

      expect(response.status).to eq(200)
      expect(SharedEditRevision.current_document_version(post1.id)).to be_present
    end

    it "rejects updates without a document version" do
      update =
        DiscourseSharedEdits::Yjs.update_from_state(latest_state_for(post1), "unversioned edit")
      revision_count = SharedEditRevision.where(post_id: post1.id).count

      put_revision post1,
                   params: {
                     client_id: "unversioned-client",
                     document_version: nil,
                     update: update,
                   }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::STATE_RECOVERED,
      )
      expect(response.parsed_body["document_version"]).to eq(
        SharedEditRevision.current_document_version(post1.id),
      )
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(revision_count)
    end

    it "requires an update, awareness, or cursor parameter" do
      put_revision post1, params: { client_id: "abc" }
      expect(response.status).to eq(400)
    end

    it "rejects oversized cursor positions" do
      put_revision post1,
                   params: {
                     client_id: "cursor-client",
                     cursor: {
                       start:
                         "x" *
                           (DiscourseSharedEdits::StateValidator::MAX_CURSOR_POSITION_BYTES + 1),
                     },
                   }

      expect(response.status).to eq(400)
    end

    it "rejects invalid cursor direction" do
      put_revision post1,
                   params: {
                     client_id: "cursor-client",
                     cursor: {
                       start: "encoded-start",
                       direction: "sideways",
                     },
                   }

      expect(response.status).to eq(400)
    end

    it "refreshes an active session without creating a revision" do
      initial_count = SharedEditRevision.where(post_id: post1.id).count
      SharedEditRevision.clear_commit_schedule(post1.id)
      Discourse.redis.del(SharedEditRevision.active_session_key(post1.id))

      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") do
          put_revision post1, params: { client_id: "heartbeat-client", heartbeat: true }
        end

      expect(response.status).to eq(200)
      expect(Discourse.redis.exists?(SharedEditRevision.active_session_key(post1.id))).to eq(true)
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(initial_count)
      expect(messages).to be_empty
    end

    it "accepts cursor-only updates without creating a revision" do
      initial_count = SharedEditRevision.where(post_id: post1.id).count
      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") do
          put_revision post1,
                       params: {
                         client_id: "cursor-client",
                         cursor: {
                           start: "encoded-start",
                           end: "encoded-end",
                           direction: "backward",
                         },
                       }
        end

      expect(response.status).to eq(200)
      expect(messages.map(&:data)).to contain_exactly(
        include(
          client_id: "cursor-client",
          cursor: {
            "start" => "encoded-start",
            "end" => "encoded-end",
            "direction" => "backward",
          },
        ),
      )
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(initial_count)
    end

    it "accepts awareness-only updates without document update" do
      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") do
          put_revision post1,
                       params: {
                         client_id: "abc",
                         awareness: Base64.strict_encode64("awareness_data"),
                       }
        end

      expect(response.status).to eq(200)
      expect(messages.map(&:data)).to contain_exactly(
        include(client_id: "abc", awareness: Base64.strict_encode64("awareness_data")),
      )
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(1)
    end

    it "rejects invalid awareness payloads" do
      put_revision post1, params: { client_id: "abc", awareness: "not-base64" }

      expect(response.status).to eq(400)
    end

    it "handles corrupted state by requesting recovery text from client" do
      corrupt_state!(post1)

      put_revision post1,
                   params: {
                     client_id: "abc",
                     update: Base64.strict_encode64("some binary data"),
                   }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::NEEDS_RECOVERY_TEXT,
      )
    end

    it "returns 409 with missing_update when client is behind server" do
      latest_state = latest_state_for(post1)
      client_sv = DiscourseSharedEdits::Yjs.get_state_vector(latest_state)
      client_sv_b64 = Base64.strict_encode64(client_sv.pack("C*"))

      revise_as(admin, post1, "Server edit")

      new_text = "Client edit based on stale state"
      put_revision post1,
                   params: {
                     client_id: "abc",
                     update: DiscourseSharedEdits::Yjs.update_from_state(latest_state, new_text),
                     state_vector: client_sv_b64,
                   }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::STATE_DIVERGED,
      )
      expect(response.parsed_body["missing_update"]).to be_present

      applied =
        DiscourseSharedEdits::Yjs.apply_update(latest_state, response.parsed_body["missing_update"])
      expect(applied[:text]).to eq("Server edit")
    end

    it "rejects recovery text when state is healthy" do
      initial_count = SharedEditRevision.where(post_id: post1.id).count
      initial_state = latest_state_for(post1)

      put_revision post1,
                   params: {
                     client_id: "abc",
                     recovery_text: "attempted overwrite from healthy state",
                   }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::RECOVERY_NOT_NEEDED,
      )
      expect(SharedEditRevision.where(post_id: post1.id).count).to eq(initial_count)
      expect(latest_state_for(post1)).to eq(initial_state)
    end

    it "recovers state when client provides recovery text" do
      corrupt_state!(post1)

      messages =
        MessageBus.track_publish("/shared_edits/#{post1.id}") do
          put_revision post1,
                       params: {
                         client_id: "abc",
                         recovery_text: "recovered content from client",
                       }
        end

      expect(response.status).to eq(200)
      expect(response.parsed_body).to eq(
        "error" => DiscourseSharedEdits::Protocol::Errors::STATE_RECOVERED_FROM_CLIENT,
        "version" => 2,
      )
      expect(messages.map(&:data)).to contain_exactly(
        include(
          action: "resync",
          replace: true,
          document_version: SharedEditRevision.current_document_version(post1.id),
        ),
      )
    end

    it "rejects recovery text that contains a blocked word" do
      Fabricate(:watched_word, word: "forbidden")
      corrupt_state!(post1)

      put_revision post1, params: { client_id: "abc", recovery_text: "forbidden content" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::BLOCKED_WORDS,
      )
      expect(response.parsed_body["message"]).to include("forbidden")
    end

    it "returns 404 when shared edits not enabled on post" do
      post1.custom_fields.delete(DiscourseSharedEdits::SHARED_EDITS_ENABLED)
      post1.save_custom_fields

      put_revision post1, params: { client_id: "abc", update: "test" }

      expect(response.status).to eq(404)
    end

    it "returns 409 when shared edits are disabled mid-session" do
      SharedEditRevision.where(post_id: post1.id).delete_all

      latest_state = DiscourseSharedEdits::Yjs.state_from_text("test")[:state]
      put_revision post1,
                   params: {
                     client_id: "abc",
                     update: DiscourseSharedEdits::Yjs.update_from_state(latest_state, "new text"),
                   }

      expect(response.status).to eq(409)
      expect(response.parsed_body["error"]).to eq(
        DiscourseSharedEdits::Protocol::Errors::NOT_INITIALIZED,
      )
    end

    it "returns 403 when the user cannot edit the post" do
      other_user = Fabricate(:user)
      sign_in(other_user)

      latest_state = latest_state_for(post1)
      new_text = "Collaborative edit from another user"

      put_revision post1,
                   params: {
                     client_id: "other-client",
                     update: DiscourseSharedEdits::Yjs.update_from_state(latest_state, new_text),
                   }

      expect(response.status).to eq(403)
    end

    context "with rate limiting enabled" do
      before do
        RateLimiter.enable
        sign_in tl4_user
      end

      it "returns 429 when rate limit is exceeded" do
        121.times { put_revision post1, params: { client_id: "abc", update: "invalid" } }

        expect(response.status).to eq(429)
        expect(response.parsed_body["extras"]["wait_seconds"]).to be_present
      end

      it "applies recovery rate limits even when recovery is not needed" do
        21.times do
          put_revision post1,
                       params: {
                         client_id: "abc",
                         recovery_text: "redundant recovery request",
                       }
        end

        expect(response.status).to eq(429)
      end
    end
  end

  describe "#health" do
    context "when admin" do
      before do
        sign_in admin
        SharedEditRevision.toggle_shared_edits!(post1.id, true)
      end

      it "returns health status for a post" do
        get "/shared_edits/p/#{post1.id}/health"

        expect(response.status).to eq(200)
        body = response.parsed_body
        expect(body["healthy"]).to eq(true)
        expect(body["state"]).to eq("initialized")
        expect(body["current_text"]).to eq(post1.raw)
      end
    end

    context "when regular user" do
      before { sign_in user }

      it "returns 403" do
        get "/shared_edits/p/#{post1.id}/health"
        expect(response.status).to eq(403)
      end
    end
  end

  describe "#recover" do
    context "when admin" do
      before do
        sign_in admin
        SharedEditRevision.toggle_shared_edits!(post1.id, true)
      end

      it "recovers corrupted state" do
        corrupt_state!(post1)

        messages =
          MessageBus.track_publish("/shared_edits/#{post1.id}") do
            post "/shared_edits/p/#{post1.id}/recover"
          end

        expect(response.status).to eq(200)
        expect(response.parsed_body["success"]).to eq(true)
        expect(messages.map(&:data)).to contain_exactly(
          include(
            action: "resync",
            replace: true,
            document_version: SharedEditRevision.current_document_version(post1.id),
          ),
        )
      end

      it "refuses to recover healthy state without force" do
        post "/shared_edits/p/#{post1.id}/recover"

        expect(response.status).to eq(422)
        body = response.parsed_body
        expect(body["success"]).to eq(false)
        expect(body["message"]).to include("healthy")
      end

      it "recovers healthy state with force parameter" do
        post "/shared_edits/p/#{post1.id}/recover", params: { force: "true" }

        expect(response.status).to eq(200)
        expect(response.parsed_body["success"]).to eq(true)
      end
    end

    context "when regular user" do
      before { sign_in user }

      it "returns 403" do
        post "/shared_edits/p/#{post1.id}/recover"
        expect(response.status).to eq(403)
      end
    end
  end

  describe "#reset" do
    context "when admin" do
      before do
        sign_in admin
        SharedEditRevision.toggle_shared_edits!(post1.id, true)
      end

      it "commits pending changes, resets history and notifies clients" do
        revise_as(admin, post1, "New content from edit")

        messages =
          MessageBus.track_publish("/shared_edits/#{post1.id}") do
            post "/shared_edits/p/#{post1.id}/reset"
          end

        expect(response.status).to eq(200)
        expect(response.parsed_body).to eq("success" => true, "version" => 1)
        expect(post1.reload.raw).to eq("New content from edit")
        expect(SharedEditRevision.where(post_id: post1.id).count).to eq(1)
        expect(messages.map(&:data)).to contain_exactly(
          include(
            action: "resync",
            replace: true,
            document_version: SharedEditRevision.current_document_version(post1.id),
          ),
        )
      end

      it "does not reset history when pending changes cannot be committed" do
        revise_as(admin, post1, "pending change before reset")

        revision_count = SharedEditRevision.where(post_id: post1.id).count
        post1.topic.update!(closed: true)

        post "/shared_edits/p/#{post1.id}/reset"

        expect(response.status).to eq(422)
        expect(response.parsed_body["error"]).to eq(
          DiscourseSharedEdits::Protocol::Errors::RESET_FAILED,
        )
        expect(SharedEditRevision.where(post_id: post1.id).count).to eq(revision_count)
      end
    end

    context "when regular user" do
      before { sign_in user }

      it "returns 403" do
        post "/shared_edits/p/#{post1.id}/reset"
        expect(response.status).to eq(403)
      end
    end
  end
end
