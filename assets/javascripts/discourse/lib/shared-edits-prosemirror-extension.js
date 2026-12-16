import {
  capturePM,
  clearPM,
  clearRichModeSerializers,
  ensureYjsProsemirrorLoaded,
  setCapturedMarkdown,
  setConvertToMarkdown,
  setProsemirrorViewGetter,
} from "../services/shared-edit-manager";
import { cursorColor } from "./cursor-overlay";
import { debugError } from "./shared-edits/debug";

let sharedEditYjsState = null;
let stateIdCounter = 0;

function buildSelection(user, clientId) {
  return {
    style: `background-color: color-mix(in srgb, ${cursorColor(clientId)} 25%, transparent)`,
    class: "ProseMirror-yjs-selection",
  };
}

function createCursorBuilder(editorContainer) {
  return (user, clientId) => {
    const color = cursorColor(clientId);
    const cursor = document.createElement("span");
    cursor.className = "shared-edits-cursor --inline";
    cursor.style.borderColor = color;

    const label = document.createElement("div");
    label.className = "shared-edits-cursor__label";
    label.textContent = user.name;
    label.style.backgroundColor = color;
    cursor.appendChild(label);

    requestAnimationFrame(() => {
      if (!cursor.isConnected) {
        return;
      }

      const cursorRect = cursor.getBoundingClientRect();
      const containerRect = editorContainer?.getBoundingClientRect();

      if (containerRect && cursorRect.top - containerRect.top < 20) {
        label.classList.add("--below");
      }
    });

    return cursor;
  };
}

export function setSharedEditYjsState(state) {
  stateIdCounter += 1;
  state._stateId = stateIdCounter;
  state.configured = false;
  sharedEditYjsState = state;
}

export function clearSharedEditYjsState() {
  sharedEditYjsState = null;
  clearPM();
  clearRichModeSerializers();
}

// Test support: reset module state between tests
// Note: We intentionally do NOT reset stateIdCounter. It must be ever-increasing
// to ensure isStillValid() checks work correctly when async operations from a
// previous test are still in flight when the next test starts.
export function resetProsemirrorExtensionState() {
  sharedEditYjsState = null;
}

export function getSharedEditYjsState() {
  return sharedEditYjsState;
}

const sharedEditsProsemirrorExtension = {
  // IMPORTANT: Plugin order matters - ySyncPlugin MUST be first
  plugins(params) {
    capturePM(params);

    const convertToMarkdown = params.utils?.convertToMarkdown;
    if (convertToMarkdown) {
      setConvertToMarkdown(convertToMarkdown);
    }

    if (!sharedEditYjsState) {
      return [];
    }

    const { Plugin } = params.pmState;
    const {
      xmlFragment,
      awareness,
      seedXmlFromView,
      loadProsemirror = ensureYjsProsemirrorLoaded,
      _stateId,
      onError,
    } = sharedEditYjsState;
    const capturedStateId = _stateId;
    const currentState = sharedEditYjsState;

    // Captures markdown on view destroy before commit() can serialize it
    const capturePlugin = new Plugin({
      view(view) {
        return {
          destroy() {
            if (convertToMarkdown && view.state?.doc) {
              try {
                const markdown = convertToMarkdown(view.state.doc);
                setCapturedMarkdown(markdown);
              } catch {}
            }
          },
        };
      },
    });

    const loaderPlugin = new Plugin({
      view(view) {
        let destroyed = false;
        let configurationStarted = false;
        const previousContentEditable = view.dom.contentEditable;
        view.dom.contentEditable = "false";

        const restoreEditing = () => {
          if (view.dom) {
            view.dom.contentEditable = previousContentEditable;
          }
        };

        const isStillValid = () => {
          if (destroyed) {
            return false;
          }

          const activeState = getSharedEditYjsState();
          if (!activeState || activeState._stateId !== capturedStateId) {
            return false;
          }

          if (currentState.configured) {
            return false;
          }

          // Check both parentNode and isConnected for robust detection of
          // detached views (e.g., rapid close after open)
          if (
            view.isDestroyed ||
            !view.dom?.parentNode ||
            !view.dom.isConnected
          ) {
            return false;
          }

          return true;
        };

        const reportError = (error) => {
          restoreEditing();
          if (!isStillValid()) {
            return;
          }

          onError?.(error);
        };

        if (!configurationStarted) {
          configurationStarted = true;

          loadProsemirror()
            .then(() => {
              if (!isStillValid()) {
                restoreEditing();
                return;
              }

              const SharedEditsYjs = window.SharedEditsYjs;

              if (!SharedEditsYjs?.ySyncPlugin) {
                reportError(
                  new Error("y-prosemirror plugins not available after load")
                );
                debugError("y-prosemirror plugins not available after load");
                return;
              }

              if (!isStillValid()) {
                restoreEditing();
                return;
              }

              if (
                seedXmlFromView &&
                xmlFragment.length === 0 &&
                SharedEditsYjs.prosemirrorToYXmlFragment
              ) {
                SharedEditsYjs.prosemirrorToYXmlFragment(
                  view.state.doc,
                  xmlFragment
                );
              }

              let syncPlugin, cursorPlugin, undoPlugin;
              try {
                syncPlugin = SharedEditsYjs.ySyncPlugin(xmlFragment);
                const cursorBuilder = createCursorBuilder(view.dom);
                cursorPlugin = SharedEditsYjs.yCursorPlugin(awareness, {
                  cursorBuilder,
                  selectionBuilder: buildSelection,
                });
                undoPlugin = SharedEditsYjs.yUndoPlugin();
              } catch (e) {
                debugError("Error creating y-prosemirror plugins:", e);
                reportError(e);
                return;
              }

              const remainingPlugins = view.state.plugins.filter(
                (plugin) => plugin !== loaderPlugin
              );

              try {
                view.updateState(
                  view.state.reconfigure({
                    plugins: [
                      syncPlugin,
                      cursorPlugin,
                      undoPlugin,
                      ...remainingPlugins,
                    ],
                  })
                );
                currentState.configured = true;
                setProsemirrorViewGetter(() => view);
                restoreEditing();
              } catch (e) {
                debugError("Error updating view state:", e);
                reportError(e);
              }
            })
            .catch((error) => {
              reportError(error);
              debugError("Failed to load y-prosemirror plugins:", error);
            });
        }

        return {
          destroy() {
            destroyed = true;
            restoreEditing();
          },
        };
      },
    });

    return [capturePlugin, loaderPlugin];
  },
};

export default sharedEditsProsemirrorExtension;
