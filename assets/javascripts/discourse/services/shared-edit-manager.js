/* eslint-disable ember/no-observers */
/**
 * SharedEditManager - Orchestrator service for collaborative editing.
 *
 * This service coordinates the helper modules for shared editing:
 * - YjsDocument: Y.Doc lifecycle management
 * - NetworkManager: API calls and MessageBus
 * - MarkdownSync: Textarea synchronization
 * - RichModeSync: ProseMirror integration
 *
 * Public API:
 * - subscribe(postId, opts): Start editing a post
 * - finalizeSubscription(): Complete setup after composer opens
 * - commit(): Flush updates and close editing session
 * - syncFromComposerValue(value): Sync composer changes to Yjs
 */
import { tracked } from "@glimmer/tracking";
import Service, { service } from "@ember/service";
import { popupAjaxError } from "discourse/lib/ajax-error";
import { i18n } from "discourse-i18n";
import { debugError, debugLog } from "../lib/shared-edits/debug";
import {
  applyDiff,
  base64ToUint8Array,
} from "../lib/shared-edits/encoding-utils";
import MarkdownSync from "../lib/shared-edits/markdown-sync";
import NetworkManager from "../lib/shared-edits/network-manager";
import {
  SHARED_EDITS_ERRORS,
  SHARED_EDITS_MESSAGE_ACTIONS,
} from "../lib/shared-edits/protocol";
import RichModeSync from "../lib/shared-edits/rich-mode-sync";
import YjsDocument, {
  capturePM,
  clearPM,
  clearRichModeSerializers,
  ensureYjsProsemirrorLoaded,
  getMarkdownFromView,
  getPM,
  setCapturedMarkdown,
  setConvertToMarkdown,
  setProsemirrorViewGetter,
  triggerYjsLoad,
} from "../lib/shared-edits/yjs-document";

export {
  capturePM,
  clearPM,
  clearRichModeSerializers,
  ensureYjsProsemirrorLoaded,
  getMarkdownFromView,
  getPM,
  setConvertToMarkdown,
  setCapturedMarkdown,
  setProsemirrorViewGetter,
  triggerYjsLoad,
};

const TEXTAREA_SELECTOR = "#reply-control textarea.d-editor-input";
const SHARED_EDIT_ACTION = "sharedEdit";
// Exposed through `sessionState` for lifecycle observability in tests/debugging.
const SESSION_STATE = Object.freeze({
  IDLE: "idle",
  SUBSCRIBING: "subscribing",
  ACTIVE: "active",
  RESYNCING: "resyncing",
  COMMITTING: "committing",
});
const INVALID_UPDATE_ALERT_COOLDOWN_MS = 3000;

export default class SharedEditManager extends Service {
  @service a11y;
  @service composer;
  @service dialog;
  @service messageBus;
  @service siteSettings;

  @tracked blockedWordsMessage = null;

  currentPostId = null;
  suppressComposerChange = false;
  pendingComposerReply = null;

  #yjsDocument = null;
  #networkManager = null;
  #markdownSync = null;
  #richModeSync = null;
  #composerReady = false;
  #composerObserverAttached = false;
  #richModeFailed = false;
  #sessionState = SESSION_STATE.IDLE;
  #commitPromise = null;
  #discardingReplacedDocument = false;
  #lastInvalidUpdateAlertAt = 0;

  #handleDocUpdate = (update, origin) => {
    if (this.#sessionState === SESSION_STATE.RESYNCING) {
      return;
    }

    if (origin === "remote" || origin === SHARED_EDITS_MESSAGE_ACTIONS.RESYNC) {
      return;
    }

    // In markdown mode, only queue updates from the service or undo manager
    // In rich mode, queue all local updates (from ProseMirror y-sync plugin
    // and xmlSync for Y.Text sync from xmlFragment)
    if (!this.isRichMode) {
      if (origin !== this && origin !== this.#yjsDocument?.undoManager) {
        return;
      }
    }

    this.#networkManager?.queueUpdate(update);
  };

  #handleTextChange = (event, transaction) => {
    if (this.isRichMode) {
      return;
    }

    if (!this.#markdownSync) {
      return;
    }

    if (transaction?.origin?.type === "remote") {
      this.#markdownSync.temporarilyDisableSpellcheck();
    }

    // For local changes, capture relative selection before applying changes
    // For remote changes, we use transformSelection with the delta instead
    const isRemote = transaction?.origin?.type === "remote";
    if (
      !isRemote &&
      transaction?.origin !== this.#yjsDocument?.undoManager &&
      !this.#markdownSync.isSelecting
    ) {
      this.#markdownSync.setPendingRelativeSelection(
        this.#markdownSync.captureRelativeSelection(this.#yjsDocument?.text)
      );
    }

    this.#markdownSync.handleTextChange(
      event,
      transaction,
      this.#yjsDocument?.text,
      this.#yjsDocument?.doc,
      this.#withComposerChangeSuppressed
    );
  };

  #handleAwarenessUpdate = (changes, origin) => {
    // Wrap in try-catch to prevent errors during teardown from propagating
    // as global errors. During cleanup, the awareness may emit events with
    // malformed data which we should silently ignore.
    try {
      if (
        this.#isCommitting() ||
        origin === "sync" ||
        !this.#richModeSync ||
        !this.#yjsDocument?.awareness
      ) {
        return;
      }

      if (!changes || typeof changes !== "object") {
        return;
      }

      const { added, updated, removed } = changes;
      const clientIds = [
        ...(added || []),
        ...(updated || []),
        ...(removed || []),
      ];
      if (clientIds.length > 0) {
        const update = this.#richModeSync.encodeAwarenessUpdate(
          this.#yjsDocument.awareness,
          clientIds
        );
        if (update) {
          this.#networkManager?.queueAwarenessUpdate(update);
        }
      }
    } catch {}
  };

  #handleRemoteMessage = (message) => {
    if (this.#isCommitting() || !this.#yjsDocument?.doc) {
      return;
    }

    if (this.isRichMode && message.awarenessBinary && this.#richModeSync) {
      this.#richModeSync.applyAwarenessUpdate(
        this.#yjsDocument.awareness,
        message.awarenessBinary
      );
    }

    if (
      !this.isRichMode &&
      !message.updateBinary &&
      message.cursor &&
      this.#markdownSync
    ) {
      const cursor = this.#markdownSync.deserializeCursorPayload(
        message.cursor
      );
      this.#markdownSync.handleRemoteCursor(
        cursor,
        {
          client_id: message.client_id,
          user_id: message.user_id,
          username: message.username,
        },
        this.#yjsDocument.doc
      );
    }

    if (message.updateBinary) {
      if (this.isRichMode) {
        this.#yjsDocument.applyRemoteUpdate(message.updateBinary);
      } else {
        const cursor = this.#markdownSync?.deserializeCursorPayload(
          message.cursor
        );
        this.#yjsDocument.applyRemoteUpdateWithOrigin(message.updateBinary, {
          type: "remote",
          client_id: message.client_id,
          user_id: message.user_id,
          username: message.username,
          cursor,
        });
      }

      this.#networkManager?.notifyRemoteUpdateApplied();
    }
  };

  #handleResync = async (resyncMessage = {}) => {
    if (this.#isCommitting()) {
      return;
    }

    if (this.#sessionState === SESSION_STATE.RESYNCING) {
      return;
    }
    this.#sessionState = SESSION_STATE.RESYNCING;

    const postId = this.#activePostId;
    if (!postId) {
      this.#sessionState = SESSION_STATE.IDLE;
      return;
    }

    if (resyncMessage.replace) {
      this.dialog.alert(i18n("shared_edits.errors.document_replaced"));
    }

    if (this.isRichMode && resyncMessage.replace) {
      this.#discardingReplacedDocument = true;
      this.#networkManager?.discardPendingUpdates();
      this.#richModeSync?.cancelPendingEditorBinding();
      try {
        await this.composer.close();
        if (this.#discardingReplacedDocument) {
          await new Promise((resolve) => requestAnimationFrame(resolve));
        }
      } catch (error) {
        popupAjaxError(error);
      } finally {
        if (this.#discardingReplacedDocument) {
          this.#cleanup();
        }
      }
      return;
    }

    this.#networkManager?.discardPendingUpdates();

    try {
      const data = await this.#networkManager?.fetchState(postId);
      if (!this.composer.model || this.isDestroying || this.isDestroyed) {
        return;
      }

      // In rich mode with an existing Y.Doc, apply the server state as an update
      // rather than creating a new Y.Doc. This preserves the ProseMirror binding.
      if (this.isRichMode && this.#yjsDocument?.doc) {
        try {
          const Y = window.SharedEditsYjs?.Y || window.Y;
          if (Y && data.state) {
            const serverUpdate = base64ToUint8Array(data.state);
            Y.applyUpdate(
              this.#yjsDocument.doc,
              serverUpdate,
              SHARED_EDITS_MESSAGE_ACTIONS.RESYNC
            );

            debugLog("Resync: applied server update to existing doc");
          }

          // Skip state vector validation for the next update after resync
          // because the client's doc now has merged state that the server doesn't know about
          if (this.#networkManager) {
            this.#networkManager.skipNextStateVector = true;
          }

          this.#syncYTextFromXmlFragment({ consumeMarkdown: true });

          this.pendingComposerReply =
            this.#yjsDocument?.getText() ?? data.raw ?? "";
          this.#composerReady = true;

          this.#queueMissingUpdatesFromServerState(data.state);

          this.#networkManager?.subscribe(
            postId,
            this.#networkManager.messageBusLastId ?? -1
          );
        } catch (updateError) {
          debugError(
            "Resync: failed to apply update, falling back:",
            updateError
          );
          await this.#setupDoc(data.state, data.raw);
          this.pendingComposerReply =
            this.#yjsDocument?.getText() ?? data.raw ?? "";
          this.#composerReady = false;
          await this.finalizeSubscription();
        }
      } else {
        await this.#setupDoc(data.state, data.raw);

        let pendingText = this.#yjsDocument?.getText() ?? data.raw ?? "";
        const localText = this.composer?.model?.reply;
        if (
          !resyncMessage.replace &&
          typeof localText === "string" &&
          localText !== pendingText
        ) {
          this.#yjsDocument?.doc?.transact(
            () => applyDiff(this.#yjsDocument.text, pendingText, localText),
            this
          );
          pendingText = localText;
        }
        this.pendingComposerReply = pendingText;
        this.#composerReady = false;
        if (!resyncMessage.replace) {
          this.#queueMissingUpdatesFromServerState(data.state);
        }
        await this.finalizeSubscription();
      }
    } catch (e) {
      this.#popupError(e);
    } finally {
      if (this.#sessionState === SESSION_STATE.RESYNCING) {
        this.#sessionState = this.currentPostId
          ? SESSION_STATE.ACTIVE
          : SESSION_STATE.IDLE;
      }
    }
  };

  #handleRichModeError = () => {
    if (this.#richModeSync && this.#yjsDocument) {
      try {
        this.#richModeSync.flushXmlSync();
        this.#syncYTextFromXmlFragment({ consumeMarkdown: true });
      } catch (e) {
        debugError("Final sync failed during rich mode error:", e);
      }
    }

    this.#richModeFailed = true;

    if (this.composer?.model?.action === SHARED_EDIT_ACTION) {
      this.composer.close();
    } else {
      this.commit();
    }
  };

  #withComposerChangeSuppressed = (fn) => {
    this.suppressComposerChange = true;
    try {
      fn();
    } finally {
      this.suppressComposerChange = false;
    }
  };

  willDestroy() {
    this.#cleanup();
    super.willDestroy(...arguments);
  }

  get doc() {
    return this.#yjsDocument?.doc ?? null;
  }

  get text() {
    return this.#yjsDocument?.text ?? null;
  }

  get awareness() {
    return this.#yjsDocument?.awareness ?? null;
  }

  get xmlFragment() {
    return this.#yjsDocument?.xmlFragment ?? null;
  }

  get undoManager() {
    return this.#yjsDocument?.undoManager ?? null;
  }

  get cursorOverlay() {
    return this.#markdownSync?.cursorOverlay ?? null;
  }

  get ajaxInProgress() {
    return this.#networkManager?.ajaxInProgress ?? false;
  }

  get inFlightRequest() {
    return this.#networkManager?.inFlightRequest;
  }

  get messageBusLastId() {
    return this.#networkManager?.messageBusLastId;
  }

  get pendingUpdates() {
    return this.#networkManager?.pendingUpdates ?? [];
  }

  get isRichMode() {
    if (this.#richModeFailed) {
      return false;
    }
    return this.siteSettings.shared_edits_editor_mode === "rich";
  }

  get sessionState() {
    return this.#sessionState;
  }

  async subscribe(postId, { preOpen = false } = {}) {
    let data;
    try {
      postId = postId || this.#postId;

      if (!postId) {
        return;
      }

      if (
        this.#networkManager?.ajaxInProgress &&
        this.currentPostId !== postId
      ) {
        return;
      }

      if (this.currentPostId === postId && this.#yjsDocument?.doc) {
        if (!preOpen) {
          await this.finalizeSubscription();
        }
        return {
          reply: this.pendingComposerReply ?? this.#yjsDocument?.getText(),
        };
      }

      this.#initializeHelpers();
      this.#sessionState = SESSION_STATE.SUBSCRIBING;
      data = await this.#networkManager.fetchState(postId);
    } catch (e) {
      popupAjaxError(e);
      return;
    }

    try {
      if (
        this.isDestroying ||
        this.isDestroyed ||
        (this.#postId && this.#postId !== postId)
      ) {
        return;
      }

      this.currentPostId = postId;
      await this.#setupDoc(data.state, data.raw);
      this.pendingComposerReply =
        this.#yjsDocument?.getText() ?? data.raw ?? "";
      this.#composerReady = false;

      if (!preOpen) {
        await this.finalizeSubscription();
      }

      return { reply: this.pendingComposerReply };
    } catch (e) {
      popupAjaxError(e);
      return;
    }
  }

  async finalizeSubscription() {
    const postId = this.#activePostId;
    if (
      !postId ||
      !this.#yjsDocument?.doc ||
      this.isDestroying ||
      this.isDestroyed
    ) {
      return;
    }

    if (!this.isRichMode) {
      await this.#waitForTextarea();
    }

    if (this.#syncComposerFromDoc()) {
      this.pendingComposerReply = null;
      this.#composerReady = true;
    }

    if (!this.isRichMode && this.#markdownSync) {
      this.#markdownSync.attach(
        this.#yjsDocument.doc,
        this.#yjsDocument.text,
        this.#yjsDocument.undoManager
      );
      this.#markdownSync.onSelectionChange = () => {
        const cursor = this.#markdownSync?.buildCursorPayload(
          this.#yjsDocument?.text
        );
        if (cursor) {
          this.#networkManager?.queueCursorUpdate(cursor);
        }
      };
      this.#markdownSync.onSelectionEnd = () => {
        this.#markdownSync.syncTextareaAfterSelection(
          this.#yjsDocument.text,
          this.#withComposerChangeSuppressed
        );
      };
    }

    this.#attachComposerObserver();
    this.#networkManager?.subscribe(
      postId,
      this.#networkManager.messageBusLastId ?? -1
    );
    this.#sessionState = SESSION_STATE.ACTIVE;
  }

  async commit() {
    if (this.#discardingReplacedDocument) {
      await new Promise((resolve) => requestAnimationFrame(resolve));
      this.#cleanup();
      return true;
    }

    if (this.#commitPromise) {
      return this.#commitPromise;
    }

    const postId = this.#activePostId;
    if (!postId) {
      return true;
    }

    this.#sessionState = SESSION_STATE.COMMITTING;

    this.#commitPromise = this.#doCommit(postId);
    try {
      return await this.#commitPromise;
    } finally {
      this.#commitPromise = null;
    }
  }

  async #doCommit(postId) {
    try {
      this.#richModeSync?.flushXmlSync();

      const didSync = this.#syncYTextFromXmlFragment({
        consumeMarkdown: true,
      });
      if (didSync && this.#networkManager?.pendingUpdates.length === 0) {
        await new Promise((resolve) => setTimeout(resolve, 10));
      }

      const flushResult = await this.#networkManager?.flushPendingUpdates(
        postId,
        {
          isRichMode: this.isRichMode,
          cursorPayload: this.#markdownSync?.buildCursorPayload(
            this.#yjsDocument?.text
          ),
          getClientId: () => this.messageBus.clientId,
          allowBlankState: this.#shouldAllowBlankState(),
          getDoc: () => this.#yjsDocument?.doc,
        }
      );

      if (flushResult?.resynced) {
        this.#sessionState = SESSION_STATE.ACTIVE;
        return false;
      }

      await this.#networkManager?.commitEdits(postId);
      this.#cleanup();
      return true;
    } catch (e) {
      this.#sessionState = SESSION_STATE.ACTIVE;
      this.#popupError(e);
      return false;
    }
  }

  syncFromComposerValue(nextValue) {
    if (
      this.isRichMode ||
      !this.#composerReady ||
      !this.#yjsDocument?.text ||
      !this.#yjsDocument?.doc ||
      this.suppressComposerChange
    ) {
      return;
    }

    const next = nextValue ?? "";
    const current = this.#yjsDocument.text.toString();

    if (current === next) {
      return;
    }

    this.#yjsDocument.doc.transact(
      () => applyDiff(this.#yjsDocument.text, current, next),
      this
    );
  }

  #initializeHelpers() {
    this.#cleanup();

    this.#yjsDocument = new YjsDocument(this);

    this.#networkManager = new NetworkManager(this, {
      onRemoteMessage: this.#handleRemoteMessage,
      onResync: this.#handleResync,
      getRecoveryText: () => {
        if (this.isRichMode) {
          const markdown = getMarkdownFromView({ consumeCapture: true });
          if (markdown !== null) {
            return markdown;
          }

          this.#syncYTextFromXmlFragment({ consumeMarkdown: true });
          return this.#yjsDocument?.text?.toString() ?? null;
        }

        if (this.composer.model?.action !== SHARED_EDIT_ACTION) {
          return null;
        }

        return this.composer.model.reply ?? null;
      },
    });
    this.#networkManager.onSendUpdates = () => this.#sendUpdates();

    if (this.isRichMode) {
      this.#richModeSync = new RichModeSync(this, {
        onError: this.#handleRichModeError,
        onSyncAnomaly: () => this.#handleResync(),
      });
    } else {
      this.#markdownSync = new MarkdownSync(this);
    }
  }

  async #setupDoc(state, raw) {
    const callbacks = {
      onDocUpdate: this.#handleDocUpdate,
      onTextObserve: this.#handleTextChange,
      onRichModeFailed: () => {
        this.#richModeFailed = true;
        if (this.#richModeSync) {
          this.#richModeSync.teardown(null, null);
          this.#richModeSync = null;
        }
        if (!this.#markdownSync) {
          this.#markdownSync = new MarkdownSync(this);
        }
      },
      undoOrigin: this,
    };

    await this.#yjsDocument.setup(state, raw, callbacks);

    if (
      this.isRichMode &&
      this.#richModeSync &&
      this.#yjsDocument.xmlFragment
    ) {
      const hasXmlContent = this.#yjsDocument.xmlFragment.length > 0;

      this.#richModeSync.setupYjsState(
        this.#yjsDocument.xmlFragment,
        this.#yjsDocument.awareness,
        !hasXmlContent
      );

      this.#richModeSync.setupXmlFragmentObserver(
        this.#yjsDocument.xmlFragment,
        () => this.#syncYTextFromXmlFragment()
      );

      this.#richModeSync.setupAwarenessHandler(
        this.#yjsDocument.awareness,
        this.#handleAwarenessUpdate
      );
    }
  }

  #syncYTextFromXmlFragment(options) {
    if (
      !this.isRichMode ||
      !this.#richModeSync ||
      !this.#yjsDocument?.xmlFragment ||
      this.isDestroying ||
      this.isDestroyed
    ) {
      return false;
    }

    return this.#richModeSync.syncYTextFromXmlFragment(
      this.#yjsDocument.xmlFragment,
      this.#yjsDocument.text,
      this.#yjsDocument.doc,
      options
    );
  }

  #queueMissingUpdatesFromServerState(serverState) {
    if (!serverState || !this.#yjsDocument?.doc || !this.#networkManager) {
      return;
    }

    const Y = window.SharedEditsYjs?.Y || window.Y;
    if (
      !Y?.Doc ||
      !Y?.applyUpdate ||
      !Y?.encodeStateVector ||
      !Y?.encodeStateAsUpdate
    ) {
      return;
    }

    let serverDoc;
    try {
      serverDoc = new Y.Doc();
      const serverUpdate = base64ToUint8Array(serverState);
      if (serverUpdate?.length) {
        Y.applyUpdate(serverDoc, serverUpdate, "remote");
      }

      const serverVector = Y.encodeStateVector(serverDoc);
      const missingUpdate = Y.encodeStateAsUpdate(
        this.#yjsDocument.doc,
        serverVector
      );

      if (missingUpdate?.length) {
        this.#networkManager.queueUpdate(missingUpdate);
      }
    } catch (e) {
      debugError("Failed to queue missing updates:", e);
    } finally {
      serverDoc?.destroy?.();
    }
  }

  #cleanup() {
    this.#markdownSync?.detach();
    this.#richModeSync?.teardown(
      this.#yjsDocument?.xmlFragment,
      this.#yjsDocument?.awareness
    );
    this.#yjsDocument?.teardown();
    this.#networkManager?.teardown();

    this.#detachComposerObserver();

    this.#yjsDocument = null;
    this.#networkManager = null;
    this.#markdownSync = null;
    this.#richModeSync = null;
    this.currentPostId = null;
    this.pendingComposerReply = null;
    this.#composerReady = false;
    this.#richModeFailed = false;
    this.#sessionState = SESSION_STATE.IDLE;
    this.#commitPromise = null;
    this.#discardingReplacedDocument = false;
    this.#lastInvalidUpdateAlertAt = 0;
    this.blockedWordsMessage = null;
    this.suppressComposerChange = false;
  }

  discard() {
    this.#cleanup();
  }

  async #sendUpdates() {
    if (this.#isCommitting() || this.isDestroying || this.isDestroyed) {
      return;
    }

    const postId = this.#activePostId;
    if (!postId || !this.#yjsDocument?.doc) {
      return;
    }

    this.#syncYTextFromXmlFragment();

    try {
      const result = await this.#networkManager?.sendUpdates(postId, {
        isRichMode: this.isRichMode,
        cursorPayload: this.#markdownSync?.buildCursorPayload(
          this.#yjsDocument?.text
        ),
        getClientId: () => this.messageBus.clientId,
        allowBlankState: this.#shouldAllowBlankState(),
        getDoc: () => this.#yjsDocument?.doc,
      });

      if (result?.accepted) {
        this.blockedWordsMessage = null;
      }
    } catch (e) {
      const { error, message } = e?.jqXHR?.responseJSON ?? {};
      if (error === SHARED_EDITS_ERRORS.INVALID_UPDATE) {
        this.#showInvalidUpdateAlert();
      } else if (error === SHARED_EDITS_ERRORS.BLOCKED_WORDS) {
        this.#showBlockedWordsMessage(message);
      }

      debugError("Failed to send updates:", e);
    }
  }

  #syncComposerFromDoc() {
    if (!this.composer.model || !this.#yjsDocument?.text) {
      return false;
    }

    const next = this.pendingComposerReply ?? this.#yjsDocument.text.toString();
    if (this.composer.model.reply === next) {
      return true;
    }

    this.#withComposerChangeSuppressed(() =>
      this.composer.model.set("reply", next)
    );
    return true;
  }

  #attachComposerObserver() {
    if (this.#composerObserverAttached) {
      return;
    }

    this.addObserver("composer.model.reply", this, this.#onComposerChange);
    this.#composerObserverAttached = true;
  }

  #detachComposerObserver() {
    if (!this.#composerObserverAttached) {
      return;
    }

    this.removeObserver("composer.model.reply", this, this.#onComposerChange);
    this.#composerObserverAttached = false;
  }

  #onComposerChange() {
    if (this.composer.model?.action !== SHARED_EDIT_ACTION) {
      return;
    }

    this.syncFromComposerValue(this.composer.model.reply || "");
  }

  #isCommitting() {
    return this.#sessionState === SESSION_STATE.COMMITTING;
  }

  #showInvalidUpdateAlert() {
    const now = Date.now();
    if (
      now - this.#lastInvalidUpdateAlertAt <
      INVALID_UPDATE_ALERT_COOLDOWN_MS
    ) {
      return;
    }

    this.#lastInvalidUpdateAlertAt = now;
    this.dialog.alert(i18n("shared_edits.errors.invalid_update"));
  }

  #showBlockedWordsMessage(message) {
    if (this.blockedWordsMessage === message) {
      return;
    }

    this.blockedWordsMessage = message;
    this.a11y.announce(message, "assertive");
  }

  #popupError(error) {
    const { error: code, message } = error?.jqXHR?.responseJSON ?? {};
    if (code === SHARED_EDITS_ERRORS.BLOCKED_WORDS) {
      this.#showBlockedWordsMessage(message);
      return;
    }

    popupAjaxError(error);
  }

  #shouldAllowBlankState() {
    return this.#yjsDocument?.text?.length === 0;
  }

  async #waitForTextarea(maxWait = 2000) {
    const startTime = Date.now();
    while (Date.now() - startTime < maxWait) {
      if (this.isDestroying || this.isDestroyed) {
        return;
      }
      const textarea = document.querySelector(TEXTAREA_SELECTOR);
      if (textarea) {
        return;
      }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  }

  get #postId() {
    return this.composer.model?.post?.id;
  }

  get #activePostId() {
    return this.currentPostId || this.#postId;
  }
}
