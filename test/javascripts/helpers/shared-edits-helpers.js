import { click, getContext, visit, waitUntil } from "@ember/test-helpers";
import { parsePostData } from "discourse/tests/helpers/create-pretender";
import { resetYjsModuleState } from "discourse/plugins/discourse-shared-edits/discourse/lib/shared-edits/yjs-document";
import { resetProsemirrorExtensionState } from "discourse/plugins/discourse-shared-edits/discourse/lib/shared-edits-prosemirror-extension";

const TEXTAREA_SELECTOR = "#reply-control textarea.d-editor-input";

function resetSharedEditsState(container) {
  resetYjsModuleState();
  resetProsemirrorExtensionState();

  // Also reset the service if we have access to the container
  if (container) {
    try {
      const manager = container.lookup("service:shared-edit-manager");
      if (manager && !manager.isDestroying && !manager.isDestroyed) {
        manager.discard();
      }
    } catch {
      // Service might not be available - that's fine
    }
  }
}

export async function openSharedEditComposer() {
  // Reset module state before each test to prevent state leakage
  // Try to get the container from test context to reset service state
  const context = getContext();
  const container = context?.owner;
  resetSharedEditsState(container);

  await visit("/t/internationalization-localization/280");
  await click(".show-more-actions");
  await click(".show-post-admin-menu");
  await click(".admin-toggle-shared-edits");
  await click(".shared-edit");
}

export async function waitForSharedEditManager(container) {
  const manager = container.lookup("service:shared-edit-manager");
  await waitUntil(() => manager.doc && manager.text);
  return manager;
}

export async function waitForYjs() {
  await waitUntil(() => window.Y);
  return window.Y;
}

export function uint8ArrayToBase64(uint8) {
  let binary = "";
  uint8.forEach((b) => (binary += String.fromCharCode(b)));
  return btoa(binary);
}

export function base64ToUint8Array(str) {
  return Uint8Array.from(atob(str), (c) => c.charCodeAt(0));
}

export function base64urlToUint8Array(str) {
  let base64 = str.replace(/-/g, "+").replace(/_/g, "/");
  while (base64.length % 4) {
    base64 += "=";
  }
  return base64ToUint8Array(base64);
}

export function getTextarea() {
  return document.querySelector(TEXTAREA_SELECTOR);
}

export function setupSharedEditsPretender(server, helper, options = {}) {
  const requestBodies = options.requestBodies || [];
  const commitCalls = options.commitCalls || [];

  server.put("/shared_edits/p/:id/enable.json", () =>
    helper.response({ success: "OK" })
  );

  server.get("/posts/:id.json", () =>
    helper.response({
      id: 398,
      raw: options.initialRaw || "initial post content",
    })
  );

  server.get("/shared_edits/p/:id", () =>
    helper.response({
      state: options.initialState || "",
      raw: options.initialRaw || "initial post content",
      version: options.initialVersion || 1,
      document_version: options.documentVersion || 1,
      message_bus_last_id: options.messageBusLastId || 0,
    })
  );

  server.put("/shared_edits/p/:id", (request) => {
    if (options.onPut) {
      const result = options.onPut(request);
      if (result) {
        return result;
      }
    }
    if (request.requestBody) {
      requestBodies.push(parsePostData(request.requestBody));
    }
    return helper.response({ success: "OK" });
  });

  server.put("/shared_edits/p/:id/commit.json", () => {
    commitCalls.push(Date.now());
    return helper.response({ success: "OK" });
  });

  return { requestBodies, commitCalls };
}
