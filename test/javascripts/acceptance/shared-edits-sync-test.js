import { click, fillIn, waitUntil } from "@ember/test-helpers";
import { test } from "qunit";
import pretender, { response } from "discourse/tests/helpers/create-pretender";
import {
  acceptance,
  publishToMessageBus,
} from "discourse/tests/helpers/qunit-helpers";
import { i18n } from "discourse-i18n";
import { SHARED_EDITS_ERRORS } from "discourse/plugins/discourse-shared-edits/discourse/lib/shared-edits/protocol";
import {
  getTextarea,
  openSharedEditComposer,
  setupSharedEditsPretender,
  uint8ArrayToBase64,
  waitForSharedEditManager,
  waitForYjs,
} from "../helpers/shared-edits-helpers";

const TEXTAREA_SELECTOR = "#reply-control textarea.d-editor-input";
const NOTICE_SELECTOR = ".leave-shared-edit__notice";
const DONE_SELECTOR = ".leave-shared-edit .btn-primary";
const HTTP_BAD_REQUEST = 400;
const HTTP_UNPROCESSABLE_ENTITY = 422;
const BLOCKED_WORDS_MESSAGE =
  "Your changes aren't being saved because “forbidden” isn't allowed.";

function blockedWordsResponse() {
  return response(HTTP_UNPROCESSABLE_ENTITY, {
    error: SHARED_EDITS_ERRORS.BLOCKED_WORDS,
    message: BLOCKED_WORDS_MESSAGE,
  });
}

async function publishRemoteEdit(manager, Y, edit) {
  const remoteDoc = new Y.Doc();
  Y.applyUpdate(remoteDoc, Y.encodeStateAsUpdate(manager.doc));
  const stateVector = Y.encodeStateVector(remoteDoc);
  edit(remoteDoc.getText("post"));
  const update = Y.encodeStateAsUpdate(remoteDoc, stateVector);
  remoteDoc.destroy();

  await publishToMessageBus("/shared_edits/398", {
    client_id: "remote-client",
    user_id: 999,
    username: "remote_user",
    update: uint8ArrayToBase64(update),
  });
}

acceptance("Discourse Shared Edits | Text Synchronization", function (needs) {
  let putRequests;
  let commitCalls;
  let putResponse;

  needs.user({ can_toggle_shared_edits: true });
  needs.settings({ shared_edits_enabled: true });

  needs.pretender((server, helper) => {
    putResponse = null;
    ({ requestBodies: putRequests, commitCalls } = setupSharedEditsPretender(
      server,
      helper,
      { initialRaw: "initial content", onPut: () => putResponse }
    ));
  });

  test("shows a notice next to Done while blocked words are rejected", async function (assert) {
    putResponse = blockedWordsResponse();

    await openSharedEditComposer();
    await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "initial content forbidden");
    await waitUntil(() => document.querySelector(NOTICE_SELECTOR));

    assert
      .dom(NOTICE_SELECTOR)
      .hasText(BLOCKED_WORDS_MESSAGE, "the server message is shown");
    assert.dom(".dialog-body").doesNotExist("no modal interrupts typing");

    putResponse = null;
    await fillIn(TEXTAREA_SELECTOR, "initial content");
    await waitUntil(() => !document.querySelector(NOTICE_SELECTOR));

    assert
      .dom(NOTICE_SELECTOR)
      .doesNotExist("the notice clears once an update is accepted");
  });

  test("Done keeps the composer open when saving fails", async function (assert) {
    pretender.put("/shared_edits/p/:id/commit.json", () =>
      response(HTTP_UNPROCESSABLE_ENTITY, {
        error: SHARED_EDITS_ERRORS.COMMIT_FAILED,
      })
    );

    await openSharedEditComposer();
    await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "initial content edited");
    await click(DONE_SELECTOR);

    assert.dom(".dialog-body").exists("the failure is reported");
    assert.dom("#reply-control.open").exists("the composer stays open");
  });

  test("disables Done and confirms before discarding blocked changes", async function (assert) {
    putResponse = blockedWordsResponse();

    await openSharedEditComposer();
    await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "initial content forbidden");
    await waitUntil(() => document.querySelector(NOTICE_SELECTOR));

    assert.dom(DONE_SELECTOR).isDisabled("Done can't save rejected changes");

    await click(".toggle-save-and-close");

    assert
      .dom(".discard-draft-modal .instructions")
      .hasText(
        i18n("shared_edits.discard_blocked_changes"),
        "closing asks before discarding, like core's composer"
      );

    await click(".discard-draft-modal__discard-btn");

    assert.dom("#reply-control.open").doesNotExist("the composer closes");
    assert.strictEqual(commitCalls.length, 0, "nothing is committed");
  });

  test("shows an alert when an update is invalid", async function (assert) {
    putResponse = response(HTTP_BAD_REQUEST, {
      error: SHARED_EDITS_ERRORS.INVALID_UPDATE,
    });

    await openSharedEditComposer();
    await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "initial content changed");
    await waitUntil(() => document.querySelector(".dialog-body"));

    assert
      .dom(".dialog-body")
      .hasText(
        i18n("shared_edits.errors.invalid_update"),
        "the invalid update alert is shown"
      );
  });

  test("local edits update Y.Text and are sent to the server", async function (assert) {
    await openSharedEditComposer();
    const manager = await waitForSharedEditManager(this.container);

    assert.strictEqual(
      manager.text.toString(),
      "initial content",
      "starts from the server text"
    );

    for (const value of [
      "PREFIX initial content",
      "initient",
      "initial text",
    ]) {
      await fillIn(TEXTAREA_SELECTOR, value);
      assert.strictEqual(
        manager.text.toString(),
        value,
        `Y.Text follows the composer: ${value}`
      );
    }

    await waitUntil(() => putRequests.some((payload) => payload.update));
    const payload = putRequests.find((request) => request.update);

    assert.true(Boolean(payload.client_id), "the client id is sent");
    assert.strictEqual(
      payload.document_version,
      "1",
      "the document version is sent"
    );
  });

  test("ignores a replacement event already included in the fetched state", async function (assert) {
    await openSharedEditComposer();
    const manager = await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "current local text");

    await publishToMessageBus("/shared_edits/398", {
      action: "resync",
      replace: true,
      version: 1,
      document_version: 1,
    });

    assert.strictEqual(
      manager.text.toString(),
      "current local text",
      "an already-loaded replacement does not disrupt the editor"
    );
  });

  test("replacement resync does not restore text from the replaced document", async function (assert) {
    await openSharedEditComposer();
    const manager = await waitForSharedEditManager(this.container);
    await fillIn(TEXTAREA_SELECTOR, "text from the replaced document");

    await publishToMessageBus("/shared_edits/398", {
      action: "resync",
      replace: true,
      version: 2,
      document_version: 2,
    });
    await waitUntil(() => manager.text?.toString() === "initial content");

    assert
      .dom(".dialog-body")
      .hasText(
        i18n("shared_edits.errors.document_replaced"),
        "the replacement is explained"
      );
    await click(".dialog-footer .btn-primary");
    assert
      .dom(TEXTAREA_SELECTOR)
      .hasValue(
        "initial content",
        "the replacement state remains authoritative"
      );
  });

  test("remote updates reach the textarea and preserve the local cursor", async function (assert) {
    await openSharedEditComposer();
    const manager = await waitForSharedEditManager(this.container);
    const Y = await waitForYjs();
    const cursorPosition = "initial".length;
    const textarea = getTextarea();
    textarea.focus();
    textarea.setSelectionRange(cursorPosition, cursorPosition);

    await publishRemoteEdit(manager, Y, (text) => text.insert(0, "PREFIX "));
    await waitUntil(() => manager.text.toString().startsWith("PREFIX"));

    assert
      .dom(TEXTAREA_SELECTOR)
      .hasValue("PREFIX initial content", "the remote insertion is shown");
    assert.strictEqual(
      textarea.selectionStart,
      cursorPosition + "PREFIX ".length,
      "the cursor shifts with the remote insertion"
    );
  });
});
